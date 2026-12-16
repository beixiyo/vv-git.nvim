-- 左栏按键动作：stage / unstage / discard / accept
-- 文件粒度：直接对单个 relpath 操作
-- 文件夹粒度：递归收集子树所有 leaf，批量 git 命令
-- 多仓库：每个节点经 id.root 路由到所属仓库（git -C <root>）；多选时按仓库分桶

local api = vim.api
local Git = require('vv-git.git')
local Tree = require('vv-git.tree')
local Loader = require('vv-git.loader')
local Subrepo = require('vv-git.subrepo')
local State = require('vv-git.state')
local Discard = require('vv-git.left.discard')
local LeftLoading = require('vv-git.left.loading')

local M = {}

---@param state table
---@return VVGitIndexWriteOptions
local function current_write_opts(state)
  local owner_root = state.git_root
  local owner_generation = State.root_generation(state)
  return {
    is_current = function()
      return State.is_current(state)
          and not state._closing
          and state.git_root == owner_root
          and State.root_generation(state) == owner_generation
    end,
  }
end

-- 并发跑一组异步操作（每个 op 接收 done 回调），全部完成后调用 done（空组立即回调）
---@param ops fun(done:fun())[]
---@param done fun()
local function join(ops, done)
  if #ops == 0 then done(); return end
  local pending = #ops
  for _, op in ipairs(ops) do
    op(function()
      pending = pending - 1
      if pending == 0 then done() end
    end)
  end
end

-- 统一的失败提示
---@param label string  操作名（'stage' / 'unstage' / 'discard' / ...）
---@param err string?
local function notify_err(label, err)
  vim.notify('[vv-git] ' .. label .. ' failed: ' .. (err or ''), vim.log.levels.ERROR)
end

-- 把一个 git 操作包成 join() 可用的 op（接收 done）：失败只提示、仍调 done 不掐断链路
-- 注意：单键动作（toggle_stage / discard staged 分支）失败要「即返回、不刷新」，语义不同，
-- 不走本工厂、只复用 notify_err
---@param fn fun(root:string, paths:string[], cb:fun(ok:boolean, err:string?), opts?:table)
---@param root string
---@param paths string[]
---@param label string
---@return fun(done:fun())
local function git_op(fn, root, paths, label, opts)
  return function(done)
    if opts and opts.is_current and not opts.is_current() then
      done()
      return
    end

    fn(root, paths, function(ok, err)
      if opts and opts.is_current and not opts.is_current() then
        done()
        return
      end

      if not ok then notify_err(label, err) end
      done()
    end, opts)
  end
end

-- discard 确认框里的 untracked 永久删除告警（单/多选共用，保证文案一致）
---@param n integer
---@return VVConfirmMessageLine
local function untracked_warn(n)
  return {
    icon = '⚠',
    icon_hl = 'DiagnosticWarn',
    text = string.format('%d untracked file%s will be permanently deleted!', n, n == 1 and '' or 's'),
  }
end

---@param n integer
---@return string
local function file_count(n)
  return string.format('%d file%s', n, n == 1 and '' or 's')
end

---@param n integer
---@return string
local function ita_count_label(n)
  return string.format('%d intent-to-add %s', n, n == 1 and 'entry' or 'entries')
end

---@param root string
---@param relpath string
---@return string
local function abs_path(root, relpath)
  return vim.fs.normalize(root .. '/' .. relpath)
end

---@param root string
---@param abs string
---@return string
local function rel_path(root, abs)
  local norm_root = vim.fs.normalize(root)
  if abs:sub(1, #norm_root + 1) == norm_root .. '/' then
    return abs:sub(#norm_root + 2)
  end
  return abs
end

-- 根据目标分类构造确认弹窗文案与严重级别（纯 intent-to-add / 纯 discard / 混合）
---@param spec { kind:'file'|'dir'|'section'|'selection', label?:string, tracked:integer, untracked:integer, intent_to_add:integer }
---@return { title:string, message:any[], severity:'info'|'warn'|'danger', confirm_label:string, error_label:string }
local function build_discard_confirm(spec)
  local discard_count = spec.tracked + spec.untracked
  local ita_count = spec.intent_to_add
  local total = discard_count + ita_count

  if discard_count == 0 and ita_count > 0 then
    local prompt_msg
    if spec.kind == 'section' then
      prompt_msg = string.format('Remove all %s?', ita_count_label(ita_count))
    elseif spec.kind == 'dir' then
      prompt_msg = string.format('Remove %s in directory %s?', ita_count_label(ita_count), spec.label)
    elseif spec.kind == 'selection' then
      prompt_msg = string.format('Remove %s selected?', ita_count_label(ita_count))
    elseif ita_count > 1 then
      prompt_msg = string.format('Remove %s for %s?', ita_count_label(ita_count), spec.label)
    else
      prompt_msg = string.format('Remove intent-to-add entry for %s?', spec.label)
    end

    return {
      title = 'Remove intent-to-add?',
      message = {
        prompt_msg,
        { icon = 'ℹ', icon_hl = 'DiagnosticInfo', text = 'Working tree files will not be changed.' },
      },
      severity = 'info',
      confirm_label = 'Remove',
      error_label = 'remove intent-to-add',
    }
  end

  local prompt_msg
  if spec.kind == 'section' then
    prompt_msg = string.format('Are you sure you want to discard ALL %s?', file_count(total))
  elseif spec.kind == 'dir' then
    prompt_msg = string.format('Are you sure you want to discard directory %s (%d files)?', spec.label, total)
  elseif spec.kind == 'selection' then
    prompt_msg = string.format('Discard %s selected?', file_count(total))
  else
    prompt_msg = string.format('Are you sure you want to discard %s?', spec.label)
  end

  local message = { prompt_msg }
  if ita_count > 0 then
    message[#message + 1] = {
      icon = 'ℹ',
      icon_hl = 'DiagnosticInfo',
      text = string.format('%s will only be removed from the index.', ita_count_label(ita_count)),
    }
  end
  if spec.untracked > 0 then message[#message + 1] = untracked_warn(spec.untracked) end

  return {
    title = spec.kind == 'selection' and 'Discard selected changes?' or 'Discard changes?',
    message = message,
    severity = spec.untracked > 0 and 'danger' or 'warn',
    confirm_label = 'Discard',
    error_label = 'discard',
  }
end

-- 给某仓库的 staged 列表补上 rename 旧路径（就地扩展）：unstage rename 需带旧路径，
-- 否则 git restore --staged 会遗漏旧路径的 deletion 状态；stage 不能带（旧文件已不存在）
-- rename_map 的 key 为绝对路径
---@param repo table?  Subrepo.repo_of 结果（含 index.rename_map）
---@param root string
---@param staged string[]
local function append_rename_olds(repo, root, staged)
  local rmap = repo and repo.index and repo.index.rename_map
  if not rmap then return end

  local prefix_len = #root + 2
  local extras = {}

  for _, p in ipairs(staged) do
    local old_abs = rmap[root .. '/' .. p]

    if old_abs then
      extras[#extras + 1] = (old_abs:sub(1, #root + 1) == root .. '/') and old_abs:sub(prefix_len) or old_abs
    end
  end
  vim.list_extend(staged, extras)
end

---@param id table  panel id_by_line 项：{ section, base, root, node } 或 section_header
---@return 'staged'|'unstaged'|'conflicts'|nil base, string[]? paths, string? root
local function collect(state, id)
  if not id then return nil, nil, nil end

  local root = Subrepo.current_root(state, id.root)
  if not root then return nil, nil, nil end

  local repo = Subrepo.repo_of(state, root)
  local side, paths

  if id.section_header then
    side = id.base
    paths = (repo and repo.tree and repo.tree[side]) and Tree.leaf_paths(repo.tree[side]) or {}
  elseif id.node then
    side = id.base
    paths = id.node.is_dir and Tree.leaf_paths(id.node) or { id.node.relpath }
  end

  if not paths then return nil, nil, nil end

  -- staged 侧带上 rename 旧路径（复用 repo，避免再查一次 repo_of）
  if side == 'staged' then append_rename_olds(repo, root, paths) end

  return side, paths, root
end

-- 接受冲突后强制重新加载 c_buf（worktree 已被 git checkout --ours/theirs 改写）
---@param state table
local function reload_conflict_result(state)
  local c_buf = state.view and state.view.c_buf
  if not c_buf or not api.nvim_buf_is_valid(c_buf) then return end

  pcall(api.nvim_buf_call, c_buf, function()
    vim.cmd('silent! edit!')
  end)
end

---@param state table
---@param after fun()?
local function refresh(state, after)
  Loader.reload_index(state, after)
end

-- 根据 id.base 自动 stage 或 unstage（单键 toggle）
---@param state table
---@param id table
---@param after fun()?
---@param settled fun(ok:boolean)?  action 生命周期回调：恰好执行一次，且不依赖 reload
---  是否成功——reload 走 latest-wins，被新请求覆盖时 after 整个不执行，队列/飞行标记
---  若挂在 after 上就会永久残留
function M.toggle_stage(state, id, after, settled)
  local side, paths, root = collect(state, id)
  if not paths or #paths == 0 then
    if settled then settled(false) end
    return
  end

  local owner_root = state.git_root
  local owner_generation = State.root_generation(state)
  local fn = side == 'staged' and Git.unstage or Git.stage
  local label = side == 'staged' and 'unstage' or 'stage'
  local hint = state._action_hint
  -- 被操作项上的 loading：分组标题整组、目录、文件分别对应标题箭头 / 图标槽
  local written = LeftLoading.begin_write(state, {
    { root = id.root, base = side, relpath = (not id.section_header and id.node) and id.node.relpath or nil },
  })

  fn(root, paths, function(ok, err, idle)
    -- Git 回调必然执行一次（IndexQueue.complete 有 completed 去重，start 抛错也会 complete），
    -- 故 settled 放在所有早退分支之前，保证调用方的飞行标记一定被释放
    if settled then settled(ok) end

    if not State.is_current(state)
        or state._closing
        or state.git_root ~= owner_root
        or State.root_generation(state) ~= owner_generation then
      written(false)
      return
    end
    -- 成功时帧保留到写入后发起的 reload 渲染完成（文件移到另一分组），失败立即撤掉
    written(ok)

    if not ok then
      notify_err(label, err)
      if state._action_hint == hint then state._action_hint = nil end
    end

    -- 快速连按时，同仓库 writer queue 只由最后一项触发 reload；否则每完成一项
    -- 都会重画面板并让后续按键重新读取变化中的树
    if idle ~= false then
      refresh(state, function()
        if ok and after then after() end
      end)
    end
  end, current_write_opts(state))
end

-- 收集节点下所有 leaf 的 xy 状态码
---@param node table
---@return table<string, string>  { relpath = xy }
local function collect_xy(node)
  local map = {}

  if not node.is_dir then
    if node.xy then map[node.relpath] = node.xy end
  else
    for _, c in pairs(node.children or {}) do
      for p, xy in pairs(collect_xy(c)) do
        map[p] = xy
      end
    end
  end
  return map
end

-- 仅对 unstaged 的工作区 rename（xy 第二位为 R，例如 ` R`）补上被折叠的旧路径；
-- staged rename 的 `RM`/`RD` 其 rename_map 属于暂存侧，丢弃工作区修改绝不能触碰旧路径
---@param repo table?
---@param root string
---@param paths string[]
---@param xy_map table<string, string>
---@return string[]
local function expand_unstaged_renames(repo, root, paths, xy_map)
  local rmap = repo and repo.index and repo.index.rename_map
  if not rmap or not next(rmap) then return paths end

  local seen = {}
  local expanded = {}
  for _, p in ipairs(paths) do
    if not seen[p] then
      seen[p] = true
      expanded[#expanded + 1] = p
    end
  end

  for _, p in ipairs(paths) do
    local xy = xy_map[p]
    if xy and xy:sub(2, 2) == 'R' then
      local old_abs = rmap[abs_path(root, p)]
      if old_abs then
        local old_rel = rel_path(root, old_abs)
        if old_rel ~= '' and not seen[old_rel] then
          seen[old_rel] = true
          expanded[#expanded + 1] = old_rel
        end
      end
    end
  end

  return expanded
end

-- 为单个仓库的一组 unstaged 路径生成丢弃/撤销计划，并捕获执行前核验快照（单选与多选共用）
-- intent-to-add 索引核验失败且存在可能受影响的候选路径时 fail-closed，拒绝按普通 tracked 丢弃
---@param repo table?
---@param root string
---@param paths string[]
---@param xy_map table<string, string>
---@return { root:string, tracked:string[], untracked:string[], intent_to_add:string[], expected?:table<string, table> }? group, string? err
local function plan_repo_discard(repo, root, paths, xy_map)
  local index = repo and repo.index
  local ita_map = index and index.intent_to_add or nil
  local ita_err = index and index.intent_to_add_error or nil
  local expanded = expand_unstaged_renames(repo, root, paths, xy_map)
  local untracked, tracked, intent_to_add = {}, {}, {}

  for _, p in ipairs(expanded) do
    local xy = xy_map[p]
    if xy == '??' or (xy and xy:sub(2, 2) == '?') then
      untracked[#untracked + 1] = p
    else
      if ita_err or (ita_map == nil and (xy == nil or Git.is_intent_to_add_candidate(xy))) then
        return nil, ita_err or ('intent-to-add state unavailable for ' .. p)
      end
      if ita_map and ita_map[abs_path(root, p)] then
        intent_to_add[#intent_to_add + 1] = p
      else
        tracked[#tracked + 1] = p
      end
    end
  end

  local expected
  if index and index.status_map then
    expected = {}
    local rmap = index.rename_map or {}
    local is_ita_path = {}
    for _, p in ipairs(intent_to_add) do is_ita_path[p] = true end
    for _, p in ipairs(expanded) do
      local abs = abs_path(root, p)
      expected[p] = {
        xy = index.status_map[abs],
        rename_old = rmap[abs],
        intent_to_add = is_ita_path[p] == true,
        -- 仅对会覆盖或删除工作区文件的 tracked / untracked 捕获 lstat 签名；
        -- intent-to-add 只操作索引不改工作区文件，保留最新工作区内容即可
        worktree = not is_ita_path[p] and Discard.worktree_signature(abs) or nil,
      }
    end
  end

  return {
    root = root,
    tracked = tracked,
    untracked = untracked,
    intent_to_add = intent_to_add,
    expected = expected,
  }
end

---@param state table
---@param id table
function M.discard(state, id)
  local side, paths, root = collect(state, id)
  if not paths or #paths == 0 then return end

  -- 被操作项（分组标题 / 目录 / 文件）的 loading 落点
  local loading_items = {
    { root = id.root, base = side, relpath = (not id.section_header and id.node) and id.node.relpath or nil },
  }

  -- staged 区：d = unstage（与 VSCode 行为一致），不做 discard
  if side == 'staged' then
    local owner_root = state.git_root
    local owner_generation = State.root_generation(state)
    local written = LeftLoading.begin_write(state, loading_items)

    Git.unstage(root, paths, function(ok, err)
      if not State.is_current(state)
          or state._closing
          or state.git_root ~= owner_root
          or State.root_generation(state) ~= owner_generation then
        written(false)
        return
      end
      written(ok)
      if not ok then notify_err('unstage', err); return end
      refresh(state)
    end, current_write_opts(state))
    return
  end

  -- unstaged 区：d = discard（弹确认框）
  local repo = Subrepo.repo_of(state, root)
  local xy_map = {}

  if id.section_header then
    local root_node = repo and repo.tree and repo.tree[id.base]
    if root_node then xy_map = collect_xy(root_node) end
  elseif id.node then
    xy_map = collect_xy(id.node)
  end

  local group, plan_err = plan_repo_discard(repo, root, paths, xy_map)
  if not group then
    state._action_hint = nil
    notify_err('discard', plan_err)
    return
  end

  local kind = id.section_header and 'section' or (id.node.is_dir and 'dir' or 'file')
  local confirm_spec = build_discard_confirm({
    kind = kind,
    label = not id.section_header and id.node.relpath or nil,
    tracked = #group.tracked,
    untracked = #group.untracked,
    intent_to_add = #group.intent_to_add,
  })
  -- 仅撤销工作区仍存在的单文件 intent-to-add（Y 位非 D）时，文件会留在 Changes（A → ?），光标保留原位
  local stays_in_changes = kind == 'file'
      and #group.tracked == 0
      and #group.untracked == 0
      and #group.intent_to_add > 0
      and (id.node.xy or ''):sub(2, 2) ~= 'D'

  Discard.confirm(state, { group }, {
    loading_items = loading_items,
    title = confirm_spec.title,
    message = confirm_spec.message,
    severity = confirm_spec.severity,
    confirm_label = confirm_spec.confirm_label,
    error_label = confirm_spec.error_label,
    preserve_cursor = stays_in_changes,
    after = function()
      refresh(state, function()
        local view = state.view
        if view and view.b_buf and api.nvim_buf_is_valid(view.b_buf) then
          pcall(api.nvim_buf_call, view.b_buf, function() vim.cmd('silent! checktime') end)
        end
      end)
    end,
  })
end

-- 把多选 items 按所属仓库分桶，每桶再分 staged / unstaged
---@param state table
---@param items {root:string, base:string, relpath:string}[]
---@return table<string, { staged:string[], unstaged:string[], untracked?:string[], tracked?:string[], intent_to_add?:string[] }>
local function bucket_items(state, items)
  local buckets = {}

  for _, it in ipairs(items) do
    local root = Subrepo.current_root(state, it.root)
    if root then
      local b = buckets[root]
      if not b then b = { staged = {}, unstaged = {} }; buckets[root] = b end
      if it.base == 'staged' then
        b.staged[#b.staged + 1] = it.relpath
      else
        b.unstaged[#b.unstaged + 1] = it.relpath
      end
    end
  end
  return buckets
end

-- 多选批量 toggle_stage：staged → unstage，unstaged → stage；按仓库分桶并发执行
---@param state table
---@param items {root:string, base:string, relpath:string}[]
function M.toggle_stage_selection(state, items)
  local buckets = bucket_items(state, items)
  local ops = {}

  for root, b in pairs(buckets) do
    if #b.staged > 0 then
      append_rename_olds(Subrepo.repo_of(state, root), root, b.staged)
      ops[#ops + 1] = git_op(Git.unstage, root, b.staged, 'unstage', current_write_opts(state))
    end
    if #b.unstaged > 0 then
      ops[#ops + 1] = git_op(Git.stage, root, b.unstaged, 'stage', current_write_opts(state))
    end
  end

  if #ops == 0 then return end
  local written = LeftLoading.begin_write(state, vim.tbl_map(function(it)
    return { root = it.root, base = it.base, relpath = it.relpath }
  end, items))
  join(ops, function()
    -- 部分失败也按完成处理：随后的 reload 会把成功项移走、失败项留在原处，帧一并清除
    written(true)
    Loader.reload_index(state)
  end)
end

---@param staged string[]
---@param unstaged string[]
---@return boolean
local function has_path_overlap(staged, unstaged)
  if #staged == 0 or #unstaged == 0 then return false end
  local set = {}
  for _, p in ipairs(staged) do set[p] = true end
  for _, p in ipairs(unstaged) do
    if set[p] then return true end
  end
  return false
end

-- 多选批量 discard：staged → unstage；unstaged → 弹一次确认框后 discard（跨仓库统一确认）
---@param state table
---@param items {root:string, base:string, relpath:string}[]
function M.discard_selection(state, items)
  local owner_root = state.git_root
  local owner_generation = State.root_generation(state)

  local function current()
    return State.is_current(state)
        and not state._closing
        and state.git_root == owner_root
        and State.root_generation(state) == owner_generation
  end

  local buckets = bucket_items(state, items)
  local prebuilt_groups = {}
  local overlap_roots = {}
  local unstage_ops = {}

  for root, b in pairs(buckets) do
    local repo = Subrepo.repo_of(state, root)
    if #b.staged > 0 then
      append_rename_olds(repo, root, b.staged)
      unstage_ops[#unstage_ops + 1] = git_op(Git.unstage, root, b.staged, 'unstage', current_write_opts(state))
    end
    if #b.unstaged > 0 then
      local xy_map = (repo and repo.tree and repo.tree.unstaged) and collect_xy(repo.tree.unstaged) or {}
      local expanded = expand_unstaged_renames(repo, root, b.unstaged, xy_map)
      if has_path_overlap(b.staged, expanded) then
        -- 同一路径跨 Staged / Changes 同时选中时，unstage 会改变其状态（如 MM →  M、AM → ??、DA → 干净），
        -- 需在 unstage 完成后重查最新索引再生成丢弃计划，避免自触发竞态中止或分类过时
        if repo and repo.index and repo.index.intent_to_add_error then
          state._action_hint = nil
          notify_err('discard', repo.index.intent_to_add_error)
          return
        end
        overlap_roots[#overlap_roots + 1] = root
      else
        local group, plan_err = plan_repo_discard(repo, root, b.unstaged, xy_map)
        if not group then
          state._action_hint = nil
          notify_err('discard', plan_err)
          return
        end
        prebuilt_groups[#prebuilt_groups + 1] = group
      end
    end
  end

  local function open_confirm(groups)
    local total_tracked, total_untracked, total_ita = 0, 0, 0
    for _, group in ipairs(groups) do
      total_tracked = total_tracked + #group.tracked
      total_untracked = total_untracked + #group.untracked
      total_ita = total_ita + #group.intent_to_add
    end
    if total_tracked + total_untracked + total_ita == 0 then
      Loader.reload_index(state)
      return
    end

    local confirm_spec = build_discard_confirm({
      kind = 'selection',
      tracked = total_tracked,
      untracked = total_untracked,
      intent_to_add = total_ita,
    })

    Discard.confirm(state, groups, {
      loading_items = vim.tbl_map(function(it)
        return { root = it.root, base = it.base, relpath = it.relpath }
      end, vim.tbl_filter(function(it) return it.base == 'unstaged' end, items)),
      title = confirm_spec.title,
      message = confirm_spec.message,
      severity = confirm_spec.severity,
      confirm_label = confirm_spec.confirm_label,
      error_label = confirm_spec.error_label,
      owner_root = owner_root,
      owner_generation = owner_generation,
      after = function() Loader.reload_index(state) end,
      on_cancel = function() Loader.reload_index(state) end,
    })
  end

  join(unstage_ops, function()
    if not current() then
      state._action_hint = nil
      return
    end
    if #overlap_roots == 0 then
      open_confirm(prebuilt_groups)
      return
    end

    local fresh_indexes = {}
    local refresh_ops = {}
    for _, root in ipairs(overlap_roots) do
      refresh_ops[#refresh_ops + 1] = function(done)
        Git.index(root, function(idx)
          fresh_indexes[root] = idx
          done()
        end)
      end
    end

    join(refresh_ops, function()
      if not current() then
        state._action_hint = nil
        return
      end

      local groups = vim.deepcopy(prebuilt_groups)
      for _, root in ipairs(overlap_roots) do
        if not Subrepo.current_root(state, root) then
          state._action_hint = nil
          return
        end
        local fresh = fresh_indexes[root]
        if not fresh then
          state._action_hint = nil
          notify_err('discard', 'failed to refresh Git status after unstage')
          Loader.reload_index(state)
          return
        end
        local fresh_tree = Tree.build(fresh.status_map or {}, root)
        local fresh_xy = collect_xy(fresh_tree.unstaged)
        local remaining = {}
        for _, p in ipairs(buckets[root].unstaged) do
          if fresh_xy[p] then remaining[#remaining + 1] = p end
        end
        if #remaining > 0 then
          local group, plan_err = plan_repo_discard({ index = fresh, tree = fresh_tree }, root, remaining, fresh_xy)
          if not group then
            state._action_hint = nil
            notify_err('discard', plan_err)
            Loader.reload_index(state)
            return
          end
          groups[#groups + 1] = group
        end
      end
      open_confirm(groups)
    end)
  end)
end

---@param state table
---@param id table
---@param side_name 'ours'|'theirs'
local function accept_conflict_side(state, id, side_name)
  local section, paths, root = collect(state, id)
  -- 非冲突节点上按 < / >，或这次 accept 失败：都不会触发渲染，需主动清掉
  -- M._action 预设的 hint，否则它会在下次无关渲染（R / gitsigns / 保存）时错位光标
  if section ~= 'conflicts' or not paths or #paths == 0 then
    state._action_hint = nil
    return
  end

  local write_opts = current_write_opts(state)
  Git['accept_' .. side_name](root, paths, function(ok, err)
    if not write_opts.is_current() then return end
    if not ok then
      notify_err('accept ' .. side_name, err)
      state._action_hint = nil
      return
    end
    reload_conflict_result(state)
    refresh(state)
  end, write_opts)
end

---@param state table
---@param id table
function M.accept_ours(state, id) accept_conflict_side(state, id, 'ours') end

---@param state table
---@param id table
function M.accept_theirs(state, id) accept_conflict_side(state, id, 'theirs') end

-- 多选批量 accept_ours/accept_theirs：仅对 conflicts 区的选中项生效，按仓库分桶
---@param state table
---@param items {root:string, base:string, relpath:string}[]
---@param side_name 'ours'|'theirs'
local function accept_selection(state, items, side_name)
  local buckets = {}

  for _, it in ipairs(items) do
    if it.base == 'conflicts' then
      local root = Subrepo.current_root(state, it.root)
      if root then
        buckets[root] = buckets[root] or {}
        buckets[root][#buckets[root] + 1] = it.relpath
      end
    end
  end

  local ops = {}
  for root, paths in pairs(buckets) do
    ops[#ops + 1] = git_op(
      Git['accept_' .. side_name], root, paths, 'accept ' .. side_name, current_write_opts(state)
    )
  end

  -- 无 conflicts 选中项 / accept 失败：都不会触发渲染，需主动清掉 M._action 预设的
  -- hint，否则它会在下次无关渲染（R / gitsigns / 保存）时错位光标（与单选 accept 一致）
  if #ops == 0 then
    state._action_hint = nil
    return
  end
  join(ops, function()
    reload_conflict_result(state)
    refresh(state)
  end)
end

---@param state table
---@param items {root:string, base:string, relpath:string}[]
function M.accept_ours_selection(state, items) accept_selection(state, items, 'ours') end

---@param state table
---@param items {root:string, base:string, relpath:string}[]
function M.accept_theirs_selection(state, items) accept_selection(state, items, 'theirs') end

return M
