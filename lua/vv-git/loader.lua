local Path = require('vv-utils.path')
-- 索引加载：调 git 拿 status → 构建 tree → 渲染左栏
-- 抽出此层避免 init.lua ↔ actions.lua 经 M._reload_index 绕回来的循环依赖

local Git = require('vv-git.git')
local State = require('vv-git.state')
local Tree = require('vv-git.tree')
local LeftRender = require('vv-git.left.render')
local Subrepo = require('vv-git.subrepo')
local UGit = require('vv-utils.git')
local Async = require('vv-utils.async')

local M = {}

local function reload_scope(state)
  if not state._reload_scope then
    state._reload_scope = Async.scope({ cancel_previous = true })
  end
  return state._reload_scope
end

local function new_cancel_bag()
  local cancelled = false
  local cancels = {}

  local function add(cancel)
    if type(cancel) ~= 'function' then return end
    if cancelled then
      pcall(cancel)
      return
    end
    cancels[#cancels + 1] = cancel
  end

  local function cancel_all()
    if cancelled then return end
    cancelled = true
    for _, cancel in ipairs(cancels) do pcall(cancel) end
    cancels = {}
  end

  return add, cancel_all
end

---@param state table
function M.cancel_reload(state)
  if state and state._reload_scope then state._reload_scope:cancel() end
end

-- ── 「这次 git 结果和上次渲染时一样吗」──────────────────────────────────
--
-- auto_refresh 会被很多与 git 无关的事件带起（切 buffer、切回 nvim、退出终端）
-- 绝大多数这类刷新的结果与上次逐条相同，却照样要重建两棵 trie、重排几千行、
-- 重设上万个 extmark。这里用「精确逐条比较」而不是哈希：hash 要遍历每个路径的
-- 每个字节，本身就比它想省下的重建还贵，而 map 比较只做 O(条目数) 次哈希表查找
--
---@param a table<string,string>?
---@param b table<string,string>?
---@return boolean
local function same_map(a, b)
  if a == b then return true end
  local count = 0
  for key, value in pairs(a or {}) do
    if (b or {})[key] ~= value then return false end
    count = count + 1
  end
  for _ in pairs(b or {}) do
    count = count - 1
    if count < 0 then return false end
  end
  return count == 0
end

---@param a VVGitRepoInfo?
---@param b VVGitRepoInfo?
---@return boolean
local function same_repo_info(a, b)
  if a == b then return true end
  if not a or not b then return false end
  if a.branch ~= b.branch or a.upstream ~= b.upstream or a.head ~= b.head
      or a.ahead ~= b.ahead or a.behind ~= b.behind
      or a.detached ~= b.detached or a.unborn ~= b.unborn then
    return false
  end
  local ra, rb = a.remotes or {}, b.remotes or {}
  if #ra ~= #rb then return false end
  for i = 1, #ra do
    if ra[i] ~= rb[i] then return false end
  end
  return true
end

-- 快照存的是「上一次真正渲染时」的原始 index（strip_subroots 之前），与 roots 顺序绑定
---@param state table
---@param roots string[]
---@param indexes table<string, table>
---@param infos table<string, VVGitRepoInfo>
---@return boolean
local function matches_rendered_snapshot(state, roots, indexes, infos)
  local snapshot = state._index_snapshot
  if not snapshot or #snapshot.roots ~= #roots then return false end
  for i = 1, #roots do
    local root = roots[i]
    if snapshot.roots[i] ~= root then return false end
    if not same_map(snapshot.status[root], indexes[root] and indexes[root].status_map) then
      return false
    end
    if not same_map(snapshot.rename[root], indexes[root] and indexes[root].rename_map) then
      return false
    end
    if not same_map(snapshot.intent_to_add[root], indexes[root] and indexes[root].intent_to_add) then
      return false
    end
    if snapshot.intent_to_add_error[root] ~= (indexes[root] and indexes[root].intent_to_add_error or nil) then
      return false
    end
    if not same_repo_info(snapshot.info[root], infos[root]) then return false end
  end
  return true
end

---@param state table
---@param roots string[]
---@param indexes table<string, table>
---@param infos table<string, VVGitRepoInfo>
local function store_snapshot(state, roots, indexes, infos)
  local status, rename, intent_to_add, intent_to_add_error, info = {}, {}, {}, {}, {}
  for _, root in ipairs(roots) do
    local idx = indexes[root]
    status[root] = idx and idx.status_map or {}
    rename[root] = idx and idx.rename_map or {}
    intent_to_add[root] = idx and idx.intent_to_add or nil
    intent_to_add_error[root] = idx and idx.intent_to_add_error or nil
    info[root] = infos[root]
  end
  state._index_snapshot = {
    roots = vim.deepcopy(roots),
    status = status,
    rename = rename,
    intent_to_add = intent_to_add,
    intent_to_add_error = intent_to_add_error,
    info = info,
  }
end

-- 由 config.subrepo.prune（数组）构造跳过的目录名集合（.git 始终跳过）
---@param cfg VVGitSubrepoConfig
---@return table<string, boolean>
local function build_pruneset(cfg)
  local p = { ['.git'] = true }
  for _, name in ipairs(cfg.prune) do p[name] = true end
  return p
end

-- 剔除「指向子仓库根」的折叠条目（父仓库的 `?? sub/`、子仓库里的 ` M deeper` 等都靠它过滤）
---@param status_map table<string, string>?
---@param is_subroot table<string, boolean>
---@return table<string, string>
local function strip_subroots(status_map, is_subroot)
  local m = {}
  for abs, xy in pairs(status_map or {}) do
    if not is_subroot[abs] then m[abs] = xy end
  end
  return m
end

-- 统一父/子仓库 index 表形状：{ status_map, rename_map, intent_to_add, intent_to_add_error }
-- 注意：intent_to_add 为 nil 表示核验失败/未提供，不得静默改写成空表 {}
---@param status_map table<string, string>
---@param rename_map table?
---@param intent_to_add table<string, boolean>?
---@param intent_to_add_error string?
---@return table
local function make_repo_index(status_map, rename_map, intent_to_add, intent_to_add_error)
  return {
    status_map = status_map,
    rename_map = rename_map or {},
    intent_to_add = intent_to_add,
    intent_to_add_error = intent_to_add_error,
  }
end

-- 父仓库：用自身 status（剔除子仓库根折叠条目）建 index + tree，就地写入 state
---@param state table
---@param pidx table?  父仓库 Git.index 结果
---@param is_subroot table<string, boolean>
---@param info VVGitRepoInfo?  当前仓库分支 / remote 状态
---@param root string
local function build_parent_repo(state, pidx, is_subroot, info, root)
  local pmap = strip_subroots(pidx and pidx.status_map, is_subroot)
  local pita = pidx and pidx.intent_to_add and strip_subroots(pidx.intent_to_add, is_subroot) or nil
  state.index = make_repo_index(pmap, pidx and pidx.rename_map, pita, pidx and pidx.intent_to_add_error)
  state.tree = Tree.build(pmap, root)
  state.repo_info = info
  state.branch = info and info.branch or nil
end

-- 子仓库块：各建一棵独立树（路径相对其自身根，故 git 操作直接 `git -C <root>`），
-- 同样剔除指向更深层子仓库的折叠条目
---@param state table
---@param subroots string[]
---@param indexes table<string, table>
---@param is_subroot table<string, boolean>
---@param infos table<string, VVGitRepoInfo>  root → 分支 / remote 状态
---@param parent_root string
local function build_subrepos(state, subroots, indexes, is_subroot, infos, parent_root)
  state.subrepos = {}
  for _, sr in ipairs(subroots) do
    local idx = indexes[sr]
    local smap = strip_subroots(idx and idx.status_map, is_subroot)
    local sita = idx and idx.intent_to_add and strip_subroots(idx.intent_to_add, is_subroot) or nil
    state.subrepos[#state.subrepos + 1] = {
      root = sr,
      label = Path.relative(parent_root, sr) or sr,
      branch = infos[sr] and infos[sr].branch or nil,
      repo_info = infos[sr],
      tree = Tree.build(smap, sr),
      index = make_repo_index(smap, idx and idx.rename_map, sita, idx and idx.intent_to_add_error),
    }
  end
end

-- 清理过期的多选键：选择键（section_id\0relpath）跨渲染持久化，但树重建后某些路径可能已
-- 变更分区或消失（如外部 git add 把 ?? 文件移入 staged）。若不剪枝，
-- discard_selection/toggle_stage_selection 会按「当前树」重新分类一个已不在该分区的路径，
-- 导致 untracked 文件被误路由到 git restore（no-op）、确认框漏掉删除警告
-- 按 key 里的仓库前缀定位到对应仓库的树，丢弃已不是 leaf 文件的选择键
---@param state table
local function prune_selection(state)
  if not (state.selection and next(state.selection)) then return end
  for key in pairs(state.selection) do
    local root, section, relpath = Subrepo.parse_sel_key(key)
    local repo = section and Subrepo.repo_of(state, root)
    local side_root = repo and repo.tree and repo.tree[section]
    if not (side_root and Tree.leaf_at(side_root, relpath)) then
      state.selection[key] = nil
    end
  end
end

---@param state table
---@param after fun()?
---@param passive boolean?  被动刷新（auto_refresh / 保存 / gitsigns / R / commit-push）：
---  render 保持光标停在当前文件、不按可能滞后的 cur_path 拉走（防 j/k 导航期光标拉扯）
---@return vv-utils.async.Request request 本次 reload；finish / 被顶替 / cancel 都会调用其 disposer，
---  调用方可用 set_disposer 挂接与请求同生命周期的资源（after 在被顶替时不会调用）
function M.reload_index(state, after, passive)
  local root = state.git_root
  local request = reload_scope(state):begin({ key = 'reload' })
  -- 发起序号：stage loading 据此判断一次 reload 是否在写入完成之后发起（见 left/loading.lua）
  state._reload_seq = (state._reload_seq or 0) + 1
  local seq = state._reload_seq
  local add_cancel, cancel_all = new_cancel_bag()
  request:set_cancel(cancel_all)
  local done_index = false
  local skip_render = false

  local function active()
    if not State.is_current(state) or state.git_root ~= root then
      request:cancel()
      return false
    end
    return request:is_current()
  end

  local function finalize()
    if not active() or not done_index then return end
    local ok, err = xpcall(function()
      -- 结果与已渲染内容一致：不重画、也不广播状态变更（广播会让 vv-explorer /
      -- vv-statuscol 各自再跑一轮 git，等于把这次空转扩散给下游）。after 仍要调用，
      -- 否则 on_ready 之类的一次性回调会永远等不到
      if skip_render then
        require('vv-git.left.loading').reload_settled(state, seq)
        if after then after() end
        request:finish()
        return
      end

      LeftRender.render(state, passive)
      require('vv-git.left.loading').reload_settled(state, seq)
      if not active() then return end
      -- 广播 git 状态变更：stage/unstage/discard/commit/push/conflict 等所有变更操作
      -- 都汇聚到 reload_index（actions → refresh、commit/push → M.refresh），故这里发一个
      -- User 事件，让 vv-explorer / vv-statuscol 等外部消费者即时刷新自己的 git 索引，
      -- 无需各自轮询或等 FocusGained。消费者监听 `User VVGitStatusChanged`
      vim.api.nvim_exec_autocmds('User', {
        pattern = 'VVGitStatusChanged',
        modeline = false,
        data = { root = root },
      })
      if not active() then return end
      if after then after() end
      request:finish()
    end, debug.traceback)

    if not ok then
      request:dispose()
      error(err, 0)
    end
  end

  -- 多仓库：父仓库 + 发现的子仓库各跑一次 index 与 repo info，counter join 后各建一棵独立树
  -- 父仓库剔除「指向子仓库根」的折叠条目（?? sub/ 或 M sub），改由子仓库自己的块呈现
  ---@param subroots string[]
  local function proceed(subroots)
    table.sort(subroots) -- 字典序：子仓库与其更深嵌套相邻，块顺序稳定

    local roots_to_index = { root }
    for _, r in ipairs(subroots) do roots_to_index[#roots_to_index + 1] = r end

    local is_subroot = {}
    for _, r in ipairs(subroots) do is_subroot[r] = true end

    if not active() then return end

    -- 每个仓库各取一次文件 index 与分支/remote 状态，全部到齐后统一建树（counter join）
    local indexes, infos = {}, {}
    local pending = #roots_to_index * 2

    local function on_part_done()
      if not active() then return end
      pending = pending - 1
      if pending > 0 then return end

      -- 被动刷新（auto_refresh / 保存 / gitsigns / R）且结果逐条相同 → 整段跳过
      -- 带 hint 的渲染不进此分支：它们要靠重画把光标落到动作后的目标行
      if passive and state.tree
          and not (state._action_hint or state._section_hint or state._block_hint)
          and matches_rendered_snapshot(state, roots_to_index, indexes, infos) then
        skip_render = true
        done_index = true
        finalize()
        return
      end

      build_parent_repo(state, indexes[root], is_subroot, infos[root], root)
      build_subrepos(state, subroots, indexes, is_subroot, infos, root)
      prune_selection(state)
      store_snapshot(state, roots_to_index, indexes, infos)

      done_index = true
      finalize()
    end

    for _, r in ipairs(roots_to_index) do
      add_cancel(Git.index(r, function(idx)
        if not active() then return end
        indexes[r] = idx
        on_part_done()
      end))
      add_cancel(Git.repo_info(r, function(info, err)
        if not active() then return end
        if not info and err then
          vim.notify('[vv-git] failed to inspect repository: ' .. r .. '\n' .. err, vim.log.levels.ERROR)
        end
        infos[r] = info
        on_part_done()
      end))
    end
  end

  -- 子仓库扫描深度/配置由 lifecycle 在 open 时以闭包注入 state._subrepo（见该处注释），
  -- 数据层不反向 require 顶层 init，依赖方向保持自顶向下
  -- 未经 lifecycle open 注入的 state（如直接构造 state 的调用方）不扫描子仓库；
  -- 这是运行时注入缺省，不是配置默认值
  local sub = state._subrepo
  local depth = sub and sub.depth() or 0
  if depth <= 0 then
    proceed({})
    return request
  end

  local cfg = sub.config()
  local prune = build_pruneset(cfg)

  if cfg.respect_gitignore then
    -- 可选：跳过被父仓库 gitignore 的目录。先拿忽略目录集合（快路径
    -- ls-files --others --ignored --directory）再据此过滤发现
    -- 默认关闭——HOME-as-repo 场景 ~ 几乎忽略一切，开了会把所有子仓库都屏蔽掉
    add_cancel(UGit.ignored_entries(root, function(_, ignored_dirs)
      if not active() then return end
      proceed(Subrepo.discover(root, depth, prune, ignored_dirs or {}, cfg.scan_worktrees))
    end))
  else
    proceed(Subrepo.discover(root, depth, prune, nil, cfg.scan_worktrees))
  end
  return request
end

return M
