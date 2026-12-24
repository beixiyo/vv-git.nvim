-- 右栏 diff 视图：双栏（a | b）或单栏（只 b）
--
-- 窗口布局模型：
--   [panel] [a_win] [b_win]   ← 正常双栏
--   [panel] [b_win]           ← 新增/删除文件降级单栏
--
-- 复用规则：
--   - 切换文件时优先复用已有 a/b 窗口，只 set_buf（更顺滑）
--   - 双栏 → 单栏切换：关闭 a_win，保留 b_win
--   - 单栏 → 双栏切换：在 b_win 左侧新建 a_win

local api = vim.api
local Path = require('vv-utils.path')
local Git = require('vv-git.git')
local InlineDiff = require('vv-git.inline_diff')
local FilePolicy = require('vv-git.file_policy')
local FileHighlight = require('vv-utils.fs.file_info_highlight')
local FileFormat = require('vv-utils.fs.file_format')
local RightKeymaps = require('vv-git.right.keymaps')
local RightOptions = require('vv-git.right.options')
local Buffers = require('vv-git.right.buffers')
local Conflict = require('vv-git.right.conflict')
local DirSummary = require('vv-git.right.dir_summary')
local RightImage = require('vv-git.right.image')
local Layout = require('vv-git.right.layout')
local Plan = require('vv-git.right.plan')
local Timer = require('vv-utils.timer')
local Async = require('vv-utils.async')

local M = {}

-- 依赖注入：由 init.setup 调 M.configure 填入，避免 view → init 的加载期反向 require
---@class VVGitViewHandlers
---@field get_config fun():VVGitConfig
---@field on_close fun()
---@field on_goto_file fun()
---@field on_toggle_stage fun()
---@field on_next_file fun(count?:integer)
---@field on_prev_file fun(count?:integer)
---@class VVGitViewHandlerOverrides
---@field get_config? fun():VVGitConfig
---@field on_close? fun()
---@field on_goto_file? fun()
---@field on_toggle_stage? fun()
---@field on_next_file? fun(count?:integer)
---@field on_prev_file? fun(count?:integer)
---@field on_help? fun()
---@field on_toggle_panel? fun()
---@field on_toggle_image? fun()
local handlers = {
  -- 未注入时（只直接使用本模块的调用方）在调用期读取 init 已规格化的配置；
  -- 不在加载期读取，因为 init 加载时会 require 本模块
  get_config       = function() return require('vv-git').get_config() end,
  on_close         = function() end,
  on_goto_file     = function() end,
  on_toggle_stage  = function() end,
  on_next_file     = function() end,
  on_prev_file     = function() end,
  on_help          = function() end,
  on_toggle_panel  = function() end,
  on_toggle_image  = function() end,
}

local right_keymaps
local right_options
local right_layout

local function configure_runtime()
  local config = handlers.get_config()
  right_keymaps = RightKeymaps.new({
    callbacks = {
      close = function() handlers.on_close() end,
      goto_file = function() handlers.on_goto_file() end,
      toggle_stage = function() handlers.on_toggle_stage() end,
      next_file = function(count) handlers.on_next_file(count) end,
      prev_file = function(count) handlers.on_prev_file(count) end,
      help = function() handlers.on_help() end,
      toggle_panel = function() handlers.on_toggle_panel() end,
      toggle_image = function() handlers.on_toggle_image() end,
    },
    toggle_panel_key = config.keymap_toggle_panel,
    next_file_key = config.keymap_next_file,
    prev_file_key = config.keymap_prev_file,
    revision_mappings = config.revision_mappings,
  })
  right_options = RightOptions.new({
    fold_unchanged = config.fold_unchanged,
    diff_nowrap = config.diff_nowrap,
  })
  right_layout = Layout.new({
    conflict_result_ratio = math.min(0.9, math.max(0.1, config.conflict_result_ratio)),
    on_remove_result_buffer = function(buf)
      right_keymaps.remove(buf)
      Conflict.remove_keymaps(buf)
    end,
  })
end

-- 运行时对象延迟到首次使用时构建：模块加载期不读取配置（见 handlers.get_config）
local function ensure_runtime()
  if not right_keymaps then configure_runtime() end
end

---@param overrides VVGitViewHandlerOverrides
function M.configure(overrides)
  handlers = vim.tbl_extend('force', handlers, overrides or {})
  configure_runtime()
end

---@param path string absolute path
---@return VVFsFileInfo?
local function binary_info(path)
  return FilePolicy.binary_info(path, handlers.get_config().binary)
end

local IGNORE_KEY = api.nvim_replace_termcodes('<Ignore>', true, false, true)

-- attach 期间 layout 会临时切到 b_win（vsplit 等），这些 WinEnter 不是用户进入右侧，
-- promote 必须忽略；计数而非布尔，嵌套降级（attach 内再 render）也安全
local attaching = 0

---@generic F: function
---@param fn F
---@return F
local function while_attaching(fn)
  return function(...)
    attaching = attaching + 1
    local ok, result = pcall(fn, ...)
    attaching = attaching - 1
    if not ok then error(result, 0) end
    return result
  end
end

-- 每次绑定捕获 view/request/root generation；promote 会为新 buffer 重新绑定
local function inline_options(state, view)
  local State = require('vv-git.state')
  local generation = State.root_generation(state)
  local req = state._show_req_id
  local buf = view.b_buf
  local cfg = handlers.get_config()
  return {
    b_win = view.b_win,
    fold_unchanged = cfg.fold_unchanged,
    navigation = view._inline_navigation,
    is_user_enter = function() return attaching == 0 end,
    is_valid = function()
      return not state._closing and state.view == view and state._show_req_id == req
        and State.root_generation(state) == generation and view.b_buf == buf
        and state.tabpage and api.nvim_tabpage_is_valid(state.tabpage)
    end,
    on_initial_ready = function(result)
      if not view._inline_navigation.pending or not result.first_b_line then return end
      view._inline_navigation.pending = false
      api.nvim_win_set_cursor(view.b_win, { result.first_b_line, 0 })
      api.nvim_win_call(view.b_win, function() vim.cmd('normal! zz') end)
    end,
  }
end

-- snapshot_promote_ms：光标停留后自动把快照换成真实 buffer。单例常驻 debounce，最后一次
-- 触发生效；回调核对目标仍是当前 view，被新 show 超越或 view 已关闭时直接放弃，无需取消
---@type { state:table, req:integer }?
local pending_promote
local promote_later
promote_later = Timer.debounce(function()
  local target = pending_promote
  pending_promote = nil
  if not target then return end

  local state, req = target.state, target.req
  local view = state.view
  if not view or not view.b_snapshot or view._show_req_id ~= req or state._show_req_id ~= req then return end
  -- 命令行 / 插入 / 可视等模式下换 buffer 会打断用户操作，回到普通模式后再试
  if api.nvim_get_mode().mode ~= 'n' then
    pending_promote = target
    promote_later()
    return
  end
  M.promote(state)
end, function() return tonumber(handlers.get_config().snapshot_promote_ms) or 0 end)

---@param state table
---@param req integer
local function schedule_promote(state, req)
  if not handlers.get_config().snapshot_promote_ms then return end
  pending_promote = { state = state, req = req }
  promote_later()
end

-- 解析 worktree_preview：字符串直接用，函数按上下文决定；出错或返回非法值一律回到 'buffer'
---@param root string
---@param node table
---@param section string
---@param abspath string
---@return VVGitWorktreePreview
local function worktree_mode(root, node, section, abspath)
  local option = handlers.get_config().worktree_preview
  if type(option) == 'function' then
    local stat = vim.uv.fs_stat(abspath)
    local ok, result = pcall(option, {
      root = root,
      path = node.relpath,
      abspath = abspath,
      section = section,
      xy = node.xy or '',
      size = stat and stat.size or nil,
    })
    if not ok then
      vim.notify('[vv-git] worktree_preview callback failed: ' .. tostring(result), vim.log.levels.WARN)
    end
    option = ok and result or 'buffer'
  end
  return option == 'snapshot' and 'snapshot' or 'buffer'
end

-- state 持有一个待执行槽：新 attach 替换捕获目标，close 永久释放 handle
-- 不按当前 tab 丢弃请求；后台 tab 的合法初始化也必须在自己的 diff 上完成
local function schedule_diff_sync(state)
  local view = state.view
  local a_win, a_buf, b_win, b_buf = view.a_win, view.a_buf, view.b_win, view.b_buf
  local c_win, c_buf = view.c_win, view.c_buf
  local tab, req, root = state.tabpage, state._show_req_id, view.root

  local State = require('vv-git.state')
  local generation = State.root_generation(state)

  local function valid_window(win, buf)
    return win and buf and api.nvim_win_is_valid(win) and api.nvim_buf_is_valid(buf)
      and api.nvim_win_get_tabpage(win) == tab and api.nvim_win_get_buf(win) == buf
  end

  local function is_valid()
    return not state._closing and state.view == view and state._show_req_id == req
      and view._show_req_id == req and State.root_generation(state) == generation
      and view.root == root and state.tabpage == tab and tab and api.nvim_tabpage_is_valid(tab)
      and view.a_win == a_win and view.a_buf == a_buf and view.b_win == b_win and view.b_buf == b_buf
      and view.c_win == c_win and view.c_buf == c_buf
      and valid_window(a_win, a_buf) and valid_window(b_win, b_buf)
      and (not c_win or valid_window(c_win, c_buf))
      and vim.wo[a_win].diff and vim.wo[b_win].diff
  end

  state._diff_sync_run = function()
    if not is_valid() then return end
    api.nvim_win_call(a_win, function() pcall(vim.cmd, 'diffupdate') end)

    -- zX 会强制把 foldenable 改回 true；仅在启用未改动折叠时才重算折叠
    if handlers.get_config().fold_unchanged then
      for _, w in ipairs({ a_win, b_win }) do
        -- DiffUpdated / foldexpr 等用户回调可能同步关闭或替换 owner
        if not is_valid() then return end
        api.nvim_win_call(w, function() pcall(vim.cmd, 'normal! zX') end)
      end
    end

    if not is_valid() then return end

    -- 定位首个 hunk 直接问原生 diff：窗口此刻已是 diff 模式，Neovim 内部刚算过一遍
    -- 旧实现把两侧全文取出来再跑一次 vim.diff（myers + linematch:60）纯属重复劳动，
    -- 大文件上是切换 diff 时最贵的一步，还得靠 inline_diff_max_lines 设限才不卡；
    -- `]c` 是 O(1) 的跳转，因此也不再需要那道行数上限
    -- 锚点取第 1 行上方没有 filler 的一侧：在有 filler 的一侧对第 1 行 zz 会把 filler 滚出视野，
    -- syncbind 再把另一侧对齐过去，顶部 hunk 就整段不可见
    --   顶部纯删除：filler 在新版侧 → 用旧版侧
    --   顶部纯新增：filler 在旧版侧 → 用新版侧
    -- 其余情况两侧第 1 行上方都没有 filler，沿用旧版侧
    local a_top_filler = api.nvim_win_call(a_win, function() return vim.fn.diff_filler(1) end)
    local anchor = a_top_filler > 0 and b_win or a_win
    local first

    api.nvim_win_call(anchor, function()
      local before = api.nvim_win_get_cursor(anchor)
      pcall(vim.cmd, 'normal! gg')
      -- 第 1 行本身就在 hunk 里时 `]c` 会跳过它去找下一个，故先判断再决定跳不跳
      if vim.fn.diff_hlID(1, 1) <= 0 and vim.fn.diff_filler(1) == 0 then pcall(vim.cmd, 'normal! ]c') end
      local lnum = api.nvim_win_get_cursor(anchor)[1]
      -- 没有任何 hunk 时 `]c` 原地不动：此时不要把光标钉在第 1 行，还原原位
      if lnum > 1 or vim.fn.diff_hlID(1, 1) > 0 or vim.fn.diff_filler(1) > 0 then
        first = lnum
      else
        pcall(api.nvim_win_set_cursor, anchor, before)
      end
    end)

    if not is_valid() then return end
    local row = first or api.nvim_win_get_cursor(anchor)[1]
    local b_max = api.nvim_buf_line_count(b_buf)
    local a_max = api.nvim_buf_line_count(a_buf)

    pcall(api.nvim_win_set_cursor, b_win, { math.min(row, b_max), 0 })
    pcall(api.nvim_win_set_cursor, a_win, { math.min(row, a_max), 0 })
    if c_win and c_buf then
      local c_max = api.nvim_buf_is_valid(c_buf) and api.nvim_buf_line_count(c_buf) or row
      if api.nvim_win_is_valid(c_win) then
        pcall(api.nvim_win_set_cursor, c_win, { math.min(row, c_max), 0 })
      end
    end

    if first then
      api.nvim_win_call(anchor, function() pcall(vim.cmd, 'normal! zz') end)
    end

    if not is_valid() then return end
    api.nvim_win_call(anchor, function()
      pcall(vim.cmd, 'syncbind')
      -- :syncbind 会置位 Neovim 内部的 did_syncbind，之后第一次在 scrollbind 窗口里
      -- 发生的滚动检查只重置标志、不做同步。面板驱动的 <C-e>/<C-y> 和 scrollbar 点击
      -- 都是 nvim_win_call + normal! 滚动，首次会被吞掉、另一侧不跟随，第二次才靠
      -- scrollopt=jump 补齐。这里立刻执行一个空操作 normal 命令把标志消费掉
      pcall(vim.cmd, 'normal! ' .. IGNORE_KEY)
    end)
  end

  if not state._diff_sync then
    state._diff_sync = Async.coalesce({
      run = function()
        local run = state._diff_sync_run
        state._diff_sync_run = nil
        if run then run() end
      end,
    })
  end
  state._diff_sync:request()
end

-- 按 section 路由：
--   staged:   a=HEAD (scratch)   vs  b=:0: (scratch，index 版)   —— 只看增量 staged
--   unstaged: a=:0:  (scratch)   vs  b=worktree (可编辑)          —— 只看未 stage 部分
-- 一侧内容缺失时降级为单栏：
--   staged   + A/??: HEAD 无此文件 → 单栏显示 :0:
--   staged   + D   : :0: 无此文件 → 单栏显示 HEAD（看被删前内容）
--   unstaged + ??  : :0: 无此文件 → 单栏显示工作区
--   unstaged + *D  : 工作区无此文件 → 单栏显示 :0:
-- 任一 git show 失败（二进制/LFS/非 UTF-8）→ 再降一级到工作区单栏
---@param state table
---@param node table  tree node（leaf file）
---@param section 'staged'|'unstaged'|'compare'|'conflicts'
---@param force_single boolean?  true → 强制走单栏分支（窄终端降级用）；正常 dual diff 时为 false/nil
---@param root string?  节点所属仓库根（子仓库时为子仓库根）；默认父仓库根
function M.show(state, node, section, force_single, root)
  ensure_runtime()

  -- 提前 return 前清掉 _reshow_view 刚设置但尚未绑定 req 的 reshow 全局，
  -- 否则它会泄漏给下一个普通 preview 被误消费（把焦点错误地还给旧 diff 窗口）
  local function drop_unbound_reshow()
    if state._reshow_restore_req == nil then state._reshow_restore_win = nil end
  end

  local owner = root or state.git_root
  local abspath = owner .. '/' .. node.relpath
  local cfg = handlers.get_config()
  local info = not node.is_dir and binary_info(abspath) or nil
  -- 工作区可能已被替换，历史版本要按各自的 Blob 验证图片
  local historical = section == 'compare' or section == 'staged' or section == 'conflicts'
  local is_image = info ~= nil and RightImage.is_image_candidate(abspath, historical)
  if not node.is_dir
    and not info
    and state.svg_image_view == true
    and cfg.image
    and cfg.image.enabled ~= false
    and RightImage.is_svg_candidate(abspath, historical)
  then
    info = require('vv-utils.fs.file_probe').inspect(abspath)
    is_image = true
  end

  local xy = node.xy or ''
  local compare = state.compare
  local plan
  local intrinsic_single

  -- 目录和非图片二进制只有单侧属性可展示；图片按版本变更支持新旧双栏对比，复用 Plan 路由
  if node.is_dir or (info and not is_image) then
    intrinsic_single = true
  else
    plan = Plan.resolve({
      section = section,
      xy = xy,
      compare_status = node.compare_status,
      force_single = force_single == true,
      from_rev = compare and compare.from_rev or nil,
      to_rev = compare and (compare.to_rev or 'HEAD') or nil,
      relpath = node.relpath,
      old_relpath = node.old_relpath,
    })
    if not plan then drop_unbound_reshow(); return end
    intrinsic_single = plan.intrinsic_single
  end

  -- 异步竞态守卫：每次 show 分配单调递增 req_id。快速切换文件时，嵌套 git show
  -- 回调可能乱序到达，用 req_id 确认当前请求仍是最新才继续。否则 scratch buf
  -- （bufhidden=wipe 因从未挂到窗口而不会触发）需要手动删掉防漏
  local req_id = (state._show_req_id or 0) + 1
  state._show_req_id = req_id
  state._diff_sync_run = nil

  -- _reshow_restore_win 由 _reshow_view 在调用本函数前设置，仅供「这一次 reshow」
  -- 在成功 attach 后把焦点还给它捕获的窗口。把它和当次 req_id 绑定：只有持有该
  -- req_id 的 show 才能消费它。否则一旦这次 reshow 被更新的 preview 超越（req_id
  -- 错位、alive() 提前 return 而来不及清理），残留的全局会被下一次普通 preview 误
  -- 消费，把焦点错误地还给旧 diff 窗口。普通 preview 自己从不设置该全局，故其
  -- req_id 不会匹配，会落到 panel 兜底分支
  local reshow_restore_win
  if state._reshow_restore_win and state._reshow_restore_req == nil then
    reshow_restore_win = state._reshow_restore_win
    state._reshow_restore_req = req_id
  end

  -- 焦点最终要落在 b_win（在右侧用 ]f 切文件、刷新后回到右侧）时直接用真实 buffer：
  -- 用户此刻就在可交互的位置，gd / K 等 LSP 键必须立即可用
  local prev_view = state.view
  local focus_b = prev_view ~= nil and prev_view.b_win ~= nil
    and (api.nvim_get_current_win() == prev_view.b_win or reshow_restore_win == prev_view.b_win)

  -- 已加载的 buffer 可能带未保存修改，磁盘快照会与之不一致，且复用它本身没有额外开销
  local function worktree_buffer()
    if not focus_b and vim.fn.bufloaded(abspath) == 0
        and worktree_mode(owner, node, section, abspath) == 'snapshot' then
      local buf = Buffers.create_snapshot(owner, node.relpath)
      if buf then return buf end
    end
    return Buffers.get_worktree(abspath)
  end

  -- 子仓库：node.relpath 已相对其所属仓库根（每个子仓库各建独立树），故 git show / index
  -- 取数直接 `git -C <owner>` + node.relpath，无需路径换算；owner == 父根时退化为改造前行为
  -- compare 模式是父仓库专属（其文件列表来自父仓 git diff），root 传 nil → owner = 父根

  -- 切换前的 b_buf：切到不同文件后需从旧 b_buf 拆掉 q/gf，避免它在 bufferline 里被
  -- 其它窗口打开时仍响应（a_buf 是 bufhidden=wipe，自动清理无需额外处理）
  local prev_b_buf = state.view and state.view.b_buf
  -- 切换前若挂着 inline diff 的 TextChanged autocmd，先拆掉再切；否则旧 buf 上的
  -- 定时器还会触发，把已经替换走的 a_lines 应到新 buf 上
  if state.view and state.view._inline_cleanup then
    pcall(state.view._inline_cleanup)
  end
  RightImage.clear(state)

  -- 本次 show 持有 reshow 目标时，把绑定的全局清掉（消费成功 / 被超越丢弃都要清），
  -- 避免 _reshow_restore_win / _reshow_restore_req 残留泄漏到后续 preview
  local function clear_reshow_restore()
    if state._reshow_restore_req == req_id then
      state._reshow_restore_win = nil
      state._reshow_restore_req = nil
    end
  end

  -- 公共守卫：回调进来时 req_id 错位或 tab 关了 → 丢弃结果
  -- 只 wipe vv-git 自建的 scratch；工作区 buf 可能别人还在用，不能动
  local function alive(bufs_to_wipe)
    if state._show_req_id == req_id
        and state.tabpage and api.nvim_tabpage_is_valid(state.tabpage) then
      return true
    end
    clear_reshow_restore()
    Buffers.wipe_scratch(bufs_to_wipe)
    return false
  end

  local function focus_back_to_panel()
    local rw = reshow_restore_win
    clear_reshow_restore()
    if rw then
      if api.nvim_win_is_valid(rw) then
        api.nvim_set_current_win(rw)
      end
      return
    end
    local pw = state.panel and state.panel.win
    if pw and api.nvim_win_is_valid(pw) then
      api.nvim_set_current_win(pw)
    end
  end

  -- 前向声明：render_* 互相调用（降级时）需要先声明才能跨向引用
  local render_single_worktree, render_single_rev
  local render_single_rev_with_inline, render_serial_rev_with_inline
  local render_single_worktree_with_inline
  local render_dual_rev_rev, render_dual_rev_worktree
  local render_conflict_triple

  --- 给 scratch buffer 提供真实 Git 来源，供 statuscol / scrollbar 投影行级 marker
  ---@param buf integer
  ---@param side 'new'|'old'
  local function set_git_diff_source(buf, side)
    -- 快照内容是工作区文件，不对应任何 revision / stage，不能借 scratch 身份声明来源
    if not vim.b[buf].vv_git_scratch or vim.b[buf].vv_git_snapshot then return end

    local source
    if section == 'staged' then
      source = {
        root = owner,
        path = node.relpath,
        mode = 'staged',
        side = side,
      }
    elseif section == 'compare' and state.compare then
      source = {
        root = owner,
        path = side == 'old' and (node.old_relpath or node.relpath) or node.relpath,
        from_rev = state.compare.from_rev,
        to_rev = state.compare.to_rev or 'HEAD',
        side = side,
      }
    elseif section == 'conflicts' then
      source = {
        root = owner,
        path = node.relpath,
        from_index_stage = 2,
        to_index_stage = 3,
        side = side,
        marker_kind = 'U',
      }
    end

    -- 声明与通知都经 vv-utils：diff buffer 是 scratch，没有 BufReadPost 可供消费方感知
    if source then require('vv-utils.git.diff_source').set(buf, source) end
  end

  -- 单栏挂载：只 b_win + b_buf；不动 diff opts
  -- a_lines（可选）：传入则在 b_buf 上叠 inline diff（行级 add/change + 删除虚拟行）
  -- 仅 force_single 的常规改动文件会传；intrinsic_single（A/D/?? 等）不传，保持空白
  ---@param b_buf integer
  ---@param a_lines string[]?
  ---@param side? 'new'|'old'
  local attach_single = while_attaching(function(b_buf, a_lines, side)
    local b_win = right_layout.ensure(state, false)
    if not b_win then
      Buffers.wipe_scratch({ b_buf })
      vim.notify('[vv-git] No main window available', vim.log.levels.ERROR); return
    end

    local snapshot = vim.b[b_buf].vv_git_snapshot == true
    state.view = {
      mode = 'single', section = section, path = node.relpath, root = owner,
      b_win = b_win, b_buf = b_buf,
      node = node, intrinsic_single = intrinsic_single, _show_req_id = req_id,
      -- promote 换成真实 buffer 时要用同一份 a 侧内容重挂 live inline diff
      b_snapshot = snapshot or nil, _inline_a_lines = snapshot and a_lines or nil,
    }
    right_layout.keep_scrollbar(b_win)

    if side then set_git_diff_source(b_buf, side) end
    if section == 'compare' then vim.w[b_win].vv_statuscol_git_disabled = nil end

    local ok, err = pcall(api.nvim_win_set_buf, b_win, b_buf)

    if not ok then
      if not tostring(err):find('E828') then error(err) end
    end

    right_options.restore(b_win)
    Buffers.ensure_highlighting(b_buf, node.relpath)

    if prev_b_buf and prev_b_buf ~= b_buf then right_keymaps.remove(prev_b_buf) end
    right_keymaps.install(b_buf)

    -- scratch buffer（只读 rev 视图）也阻止 Insert mode
    if vim.b[b_buf].vv_git_scratch then right_keymaps.block_insert(b_buf) end

    -- inline diff：worktree b_buf（unstaged，可编辑）→ 挂 live 钩子；scratch b_buf
    -- （staged，固定）→ 一次性后台请求
    -- opts.b_win + opts.fold_unchanged：让 InlineDiff 同时给 b_win 创建 manual fold，
    -- 仿 dual mode 的 foldmethod=diff 自动折叠未改动行
    if a_lines then
      -- InlineDiff 会改 foldmethod/foldlevel/foldcolumn 等 win-local 选项；先 save 一下
      -- b_win 的原值，让后续 close / 切回 dual 时能精确还原用户初值
      right_options.save(b_win)

      local view = state.view
      view._inline_navigation = { pending = true }
      local opts = inline_options(state, view)
      local max = handlers.get_config().inline_diff_max_lines
      if vim.b[b_buf].vv_git_scratch then
        view._inline_cleanup = InlineDiff.apply_async(b_buf, a_lines, max, opts)
      else
        view._inline_cleanup = InlineDiff.attach_live(b_buf, a_lines, max, opts)
      end
    end

    -- 冲突单栏：winbar 显示 theirs（b 侧）信息；切离冲突文件则清掉
    -- 注意：窄屏单栏的 b_buf 是纯净 :3:（theirs）scratch，既无冲突标记也无
    -- view.c_buf，hunk 级 accept 无从下手 → 不装 < / > 死键误导用户，改由左
    -- panel 的 accept_ours/accept_theirs（整文件级）解决冲突
    if section == 'conflicts' then
      Conflict.set_winbar(b_win, state, 'MERGE_HEAD', owner)
    else
      Conflict.clear_winbar(b_win)
    end

    focus_back_to_panel()
    if state.view.b_snapshot then schedule_promote(state, req_id) end
  end)

  -- 双栏只读信息/图片对比挂载：复用 a_win + b_win 与比例，但不启用文本 diffthis / scrollbind，
  -- 防止 Vim 文本 diff 把图片占位行涂上 DiffChange 底色或折成 diff fold
  local attach_dual_info = while_attaching(function(a_buf, b_buf)
    local b_win, a_win = right_layout.ensure(state, true)
    if not a_win or not b_win then
      Buffers.wipe_scratch({ a_buf, b_buf })
      vim.notify('[vv-git] Failed to create diff window', vim.log.levels.ERROR); return
    end

    state.view = {
      mode = 'diff2', section = section, path = node.relpath, root = owner,
      a_win = a_win, a_buf = a_buf,
      b_win = b_win, b_buf = b_buf,
      node = node, intrinsic_single = intrinsic_single, _show_req_id = req_id,
    }
    right_layout.keep_scrollbar(b_win)

    local ratio = handlers.get_config().diff_ratio
    if ratio and ratio[1] and ratio[2] and (ratio[1] + ratio[2]) > 0 then
      local total = api.nvim_win_get_width(a_win) + api.nvim_win_get_width(b_win)
      api.nvim_win_set_width(a_win, math.floor(total * ratio[1] / (ratio[1] + ratio[2])))
    end

    for _, pair in ipairs({ { a_win, a_buf }, { b_win, b_buf } }) do
      right_options.restore(pair[1])
      local ok, err = pcall(api.nvim_win_set_buf, pair[1], pair[2])
      if not ok and not tostring(err):find('E828') then error(err) end
    end

    if prev_b_buf and prev_b_buf ~= b_buf then right_keymaps.remove(prev_b_buf) end
    right_keymaps.install(a_buf)
    right_keymaps.install(b_buf)
    right_keymaps.block_insert(a_buf)
    right_keymaps.block_insert(b_buf)

    if section == 'conflicts' then
      Conflict.set_winbar(a_win, state, 'HEAD', owner)
      Conflict.set_winbar(b_win, state, 'MERGE_HEAD', owner)
    else
      Conflict.clear_winbar(a_win)
      Conflict.clear_winbar(b_win)
    end

    focus_back_to_panel()
  end)

  -- 双栏挂载：a_win + b_win，apply diff opts，延迟 zX + syncbind
  local attach_dual = while_attaching(function(a_buf, b_buf)
    local b_win, a_win = right_layout.ensure(state, true)
    if not a_win or not b_win then
      -- 两侧若是 scratch 则一并 wipe；worktree buf 不能动
      Buffers.wipe_scratch({ a_buf, b_buf })
      vim.notify('[vv-git] Failed to create diff window', vim.log.levels.ERROR); return
    end

    -- 先更新 state.view（在应用 diff options 触发 BufWinEnter 之前），
    -- 否则自检 autocmd 会把"正在切换的新 buf"误认为 stale 而把视图拆掉
    state.view = {
      mode = 'diff2', section = section, path = node.relpath, root = owner,
      a_win = a_win, a_buf = a_buf,
      b_win = b_win, b_buf = b_buf,
      node = node, intrinsic_single = intrinsic_single, _show_req_id = req_id,
      b_snapshot = vim.b[b_buf].vv_git_snapshot == true or nil,
    }
    right_layout.keep_scrollbar(b_win)

    if section == 'compare' then set_git_diff_source(a_buf, 'old') end

    set_git_diff_source(b_buf, 'new')
    if section == 'compare' then
      vim.w[a_win].vv_statuscol_git_disabled = nil
      vim.w[b_win].vv_statuscol_git_disabled = nil
    end

    local ratio = handlers.get_config().diff_ratio
    if ratio and ratio[1] and ratio[2] and (ratio[1] + ratio[2]) > 0 then
      local total = api.nvim_win_get_width(a_win) + api.nvim_win_get_width(b_win)
      api.nvim_win_set_width(a_win, math.floor(total * ratio[1] / (ratio[1] + ratio[2])))
    end

    right_options.apply_diff(a_win, a_buf, 'a')
    right_options.apply_diff(b_win, b_buf, 'b')
    Buffers.ensure_highlighting(a_buf, node.relpath)
    Buffers.ensure_highlighting(b_buf, node.relpath)

    if prev_b_buf and prev_b_buf ~= b_buf then right_keymaps.remove(prev_b_buf) end
    right_keymaps.install(a_buf)
    right_keymaps.install(b_buf)
    right_keymaps.block_insert(a_buf)

    -- attach_dual 只服务 staged / unstaged / compare；冲突始终走 conflict3 或 single
    Conflict.clear_winbar(a_win)
    Conflict.clear_winbar(b_win)

    schedule_diff_sync(state)
    focus_back_to_panel()
    if state.view.b_snapshot then schedule_promote(state, req_id) end
  end)

  -- Result winbar 右侧的键位提示：按键用主题高亮色，说明文字降为 Comment
  local RESULT_HINTS = {
    { '<', 'ours' }, { '>', 'theirs' }, { '=', 'both' }, { 'g?', 'help' },
  }
  local function result_winbar()
    local parts = {}
    for _, hint in ipairs(RESULT_HINTS) do
      parts[#parts + 1] = '%#VVGitWinbarKey#' .. hint[1] .. '%#VVGitWinbarHint# ' .. hint[2]
    end
    return '%#Title# Result%* — worktree (edit to resolve)'
      .. '%=' .. table.concat(parts, '  ') .. ' %*'
  end

  -- 三栏冲突挂载：a=:2:(ours) | b=:3:(theirs)，底部 c=worktree（可编辑，滚动同步）
  local attach_conflict_triple = while_attaching(function(a_buf, b_buf, c_buf)
    local b_win, a_win, c_win = right_layout.ensure_conflict(state)
    if not a_win or not b_win or not c_win then
      Buffers.wipe_scratch({ a_buf, b_buf })
      vim.notify('[vv-git] Failed to create conflict windows', vim.log.levels.ERROR); return
    end
    state.view = {
      mode = 'conflict3', section = section, path = node.relpath, root = owner,
      a_win = a_win, a_buf = a_buf,
      b_win = b_win, b_buf = b_buf,
      c_win = c_win, c_buf = c_buf,
      node = node, intrinsic_single = intrinsic_single, _show_req_id = req_id,
    }
    right_layout.keep_scrollbar(b_win)
    set_git_diff_source(b_buf, 'new')

    right_options.apply_diff(a_win, a_buf, 'a')
    right_options.apply_diff(b_win, b_buf, 'b')
    Buffers.ensure_highlighting(a_buf, node.relpath)
    Buffers.ensure_highlighting(b_buf, node.relpath)

    -- c_win：可编辑工作区文件，不开 diff 模式，scrollbind 保持滚动粗对齐
    right_options.apply_result(c_win, c_buf)
    api.nvim_set_option_value('winbar', result_winbar(), { win = c_win, scope = 'local' })
    Buffers.ensure_highlighting(c_buf, node.relpath)

    if prev_b_buf and prev_b_buf ~= b_buf then right_keymaps.remove(prev_b_buf) end
    right_keymaps.install(a_buf)
    right_keymaps.install(b_buf)
    right_keymaps.install(c_buf)
    right_keymaps.block_insert(a_buf)
    right_keymaps.block_insert(b_buf)

    Conflict.set_winbar(a_win, state, 'HEAD', owner)
    Conflict.set_winbar(b_win, state, 'MERGE_HEAD', owner)
    Conflict.install_keymaps(a_buf, state)
    Conflict.install_keymaps(b_buf, state)
    Conflict.install_keymaps(c_buf, state)

    schedule_diff_sync(state)
    focus_back_to_panel()
  end)

  local function dual_rev_fetch(rev_a, rev_b, a_path, b_path, on_both)
    local a_buf, b_buf, a_done, b_done
    local function finalize()
      if not (a_done and b_done) then return end
      if not alive({ a_buf, b_buf }) then return end
      on_both(a_buf, b_buf)
    end
    Buffers.create_revision(owner, rev_a, a_path, function(buf)
      a_buf = buf; a_done = true; finalize()
    end)
    Buffers.create_revision(owner, rev_b, b_path, function(buf)
      b_buf = buf; b_done = true; finalize()
    end)
  end

  render_single_worktree = function()
    attach_single(worktree_buffer(), nil, 'new')
  end

  -- 降级路径静默：UI 变成单栏就是用户可见的信号，WARN notify 反而打断工作流
  render_single_rev = function(rev, path, side)
    Buffers.create_revision(owner, rev, path, function(b_buf)
      if not alive({ b_buf }) then return end
      if not b_buf then
        render_single_worktree()
        return
      end
      attach_single(b_buf, nil, side)
    end)
  end

  -- staged 分类：HEAD ↔ :0:，两侧都需要 git show
  -- 两个 git show 互不依赖，并发发起 + barrier 合流，比串行省掉一次 RTT
  -- （staged 文件 j/k 快速切换时每次都能省 5-50ms，取决于仓库/磁盘）
  render_dual_rev_rev = function(a_rev, b_rev, a_path, b_path, fallback)
    dual_rev_fetch(a_rev, b_rev, a_path, b_path, function(a_buf, b_buf)
      if not a_buf and not b_buf then
        if fallback == 'staged' then render_single_worktree() end
      elseif not a_buf then
        attach_single(b_buf, nil, 'new')
      elseif not b_buf then
        if fallback == 'staged' then
          Buffers.wipe_scratch({ a_buf })
          render_single_rev(a_rev, a_path, 'old')
        else
          attach_single(a_buf, nil, 'old')
        end
      else
        attach_dual(a_buf, b_buf)
      end
    end)
  end

  -- unstaged 分类：rev ↔ worktree，a 侧 git show
  render_dual_rev_worktree = function(a_rev, a_path)
    Buffers.create_revision(owner, a_rev, a_path, function(a_buf)
      if not alive({ a_buf }) then return end
      if not a_buf then
        render_single_worktree()
        return
      end
      attach_dual(a_buf, worktree_buffer())
    end)
  end

  -- 三栏冲突：:2:(ours) / :3:(theirs) 并发 show；worktree c_buf 直接 get
  -- 任一侧缺失时降级：双侧均失败 → 单栏 worktree；a 失败 → 单栏 theirs；b 失败 → 单栏 worktree
  -- ours（:2:）缺失（UA / DU）时没有 stage 对可比，不再声明必然失败的 stage-pair source
  render_conflict_triple = function(a_rev, b_rev, a_path, b_path)
    local c_buf = Buffers.get_worktree(abspath)
    dual_rev_fetch(a_rev, b_rev, a_path, b_path, function(a_buf, b_buf)
      if not a_buf and not b_buf then
        attach_single(c_buf, nil, 'new')
      elseif not a_buf then
        attach_single(b_buf, nil, nil)
      elseif not b_buf then
        Buffers.wipe_scratch({ a_buf })
        attach_single(c_buf, nil, 'new')
      else
        attach_conflict_triple(a_buf, b_buf, c_buf)
      end
    end)
  end

  -- force_single 专用：staged 时拿 a_rev 内容做 inline diff，b 显示 b_rev 的 scratch
  -- 取 a_rev 失败 → 静默降级为无 inline 的 single（保持文件可见，丢失 hl 提示）
  -- 两次 git show 互不依赖，并发发起 + barrier 合流（仿 render_dual_rev_rev），
  -- 比串行省一次 RTT；快速 j/k 切 staged 文件每次省 5-50ms
  render_single_rev_with_inline = function(a_rev, b_rev, a_path, b_path)
    local a_lines, b_buf, a_done, b_done = nil, nil, false, false
    local function finalize()
      if not (a_done and b_done) then return end
      if not alive({ b_buf }) then return end
      if not b_buf then
        render_single_worktree()  -- b 侧拿不到（二进制 / 删了等）→ 整体降级到 worktree
        return
      end
      -- a_lines 拿不到也无妨：nil 时跳过 inline。冲突时它意味着 ours stage 不存在，
      -- stage-pair source 必然失败，此时不声明 source
      local side = (section == 'conflicts' and not a_lines) and nil or 'new'
      attach_single(b_buf, a_lines, side)
    end
    Git.show(owner, a_rev, a_path, function(lines)
      a_lines = lines; a_done = true; finalize()
    end)
    Buffers.create_revision(owner, b_rev, b_path, function(buf)
      b_buf = buf; b_done = true; finalize()
    end)
  end

  -- compare 窄屏保持原有串行时序：先读取旧 revision，再创建目标 revision buffer
  render_serial_rev_with_inline = function(a_rev, b_rev, a_path, b_path)
    Git.show(owner, a_rev, a_path, function(a_lines)
      if not alive({}) then return end
      Buffers.create_revision(owner, b_rev, b_path, function(b_buf)
        if not alive({ b_buf }) then return end
        attach_single(b_buf, a_lines, 'new')
      end)
    end)
  end

  -- force_single 专用：unstaged 时拿 a_rev 内容做 inline diff，b 是 worktree（可编辑）
  render_single_worktree_with_inline = function(a_rev, a_path)
    Git.show(owner, a_rev, a_path, function(a_lines)
      if not alive({}) then return end
      attach_single(worktree_buffer(), a_lines, 'new')
    end)
  end

  -- Plan 只决定目标形态；异步请求、fallback、资源清理和 attach 生命周期仍由 view 执行
  local function attach_plain_binary()
    local lines = FileFormat.lines(assert(info), { display_path = node.relpath })
    local buf = Buffers.create_info(lines, abspath)
    FileHighlight.apply(buf)
    attach_single(buf, nil, nil)
  end

  if node.is_dir then
    local lines = DirSummary.lines(node, node.relpath)
    local buf = Buffers.create_info(lines, abspath)
    FileHighlight.apply(buf)
    attach_single(buf, nil, nil)
  elseif is_image then
    RightImage.show(state, {
      owner = owner,
      node = node,
      section = section,
      plan = assert(plan),
      config = handlers.get_config(),
      alive = alive,
      create_info_buf = Buffers.create_info,
      attach_single = attach_single,
      attach_dual_info = attach_dual_info,
      attach_plain_binary = attach_plain_binary,
    })
  elseif info then
    attach_plain_binary()
  elseif plan.kind == 'single_rev' then
    render_single_rev(assert(plan.rev), assert(plan.path), assert(plan.side))
  elseif plan.kind == 'single_worktree' then
    render_single_worktree()
  elseif plan.kind == 'single_rev_inline' then
    local render = plan.fetch_mode == 'serial'
        and render_serial_rev_with_inline
        or render_single_rev_with_inline

    render(
      assert(plan.a_rev),
      assert(plan.b_rev),
      assert(plan.a_path),
      assert(plan.b_path)
    )
  elseif plan.kind == 'single_worktree_inline' then
    render_single_worktree_with_inline(assert(plan.a_rev), assert(plan.a_path))
  elseif plan.kind == 'dual_rev_rev' then
    render_dual_rev_rev(
      assert(plan.a_rev),
      assert(plan.b_rev),
      assert(plan.a_path),
      assert(plan.b_path),
      assert(plan.fallback)
    )
  elseif plan.kind == 'dual_rev_worktree' then
    render_dual_rev_worktree(assert(plan.a_rev), assert(plan.a_path))
  elseif plan.kind == 'conflict3' then
    render_conflict_triple(
      assert(plan.a_rev),
      assert(plan.b_rev),
      assert(plan.a_path),
      assert(plan.b_path)
    )
  end
end

---把快照 b 侧原地换成真实工作区 buffer，光标与滚动位置保持不变；换完 LSP / gd / K
---等真实 buffer 能力随之可用。非快照、attach 进行中或窗口已失效时不做任何事
---@param state table
---@return boolean promoted
function M.promote(state)
  ensure_runtime()
  local view = state.view
  if attaching > 0 or not view or not view.b_snapshot then return false end
  local b_win, snapshot = view.b_win, view.b_buf
  if not (b_win and api.nvim_win_is_valid(b_win)) then return false end

  -- 主动进入右侧是用户接管；自动 promote 则转交同一个尚未消费的意图
  if view._inline_navigation and api.nvim_get_current_win() == b_win then
    view._inline_navigation.pending = false
  end
  return while_attaching(function()
    local ok, real = pcall(Buffers.get_worktree, Path.resolve(view.root, view.path))
    if not ok then return false end
    local saved = api.nvim_win_call(b_win, vim.fn.winsaveview)
    if view._inline_cleanup then view._inline_cleanup() end

    -- 先改 view 再换 buffer：BufWinEnter 自检按 view.b_buf 判断 b_win 是否被外部切走
    view.b_buf, view.b_snapshot = real, nil
    if view.mode == 'diff2' then
      right_options.apply_diff(b_win, real, 'b')
    else
      local set_ok, err = pcall(api.nvim_win_set_buf, b_win, real)
      if not set_ok and not tostring(err):find('E828') then error(err) end
    end
    Buffers.ensure_highlighting(real, view.path)
    right_keymaps.remove(snapshot)
    right_keymaps.install(real)

    api.nvim_win_call(b_win, function()
      if view.mode == 'diff2' then pcall(vim.cmd, 'diffupdate') end
      vim.fn.winrestview(saved)
      pcall(vim.cmd, 'normal! zv')
      if view.mode == 'diff2' then
        pcall(vim.cmd, 'syncbind')
        pcall(vim.cmd, 'normal! ' .. IGNORE_KEY)
      end
    end)
    if view.mode == 'single' and view._inline_a_lines then
      local cfg = handlers.get_config()
      view._inline_cleanup = InlineDiff.attach_live(real, view._inline_a_lines, cfg.inline_diff_max_lines,
        inline_options(state, view))
      view._inline_a_lines = nil
    end

    Buffers.wipe_scratch({ snapshot })
    return true
  end)()
end

---当前已挂载 view 是否属于最新 show request
---异步切换期间 state.view 仍是旧 buffer，调用方不得据此再次发起 show
---@param state table
---@return boolean
function M.is_attached_current(state)
  local view = state.view
  if not view then return false end
  -- 兼容外部测试或旧调用方构造的 view；生产 attach 始终写入 _show_req_id
  return view._show_req_id == nil or view._show_req_id == state._show_req_id
end

---从 panel 驱动当前右侧 diff 的全部折叠 / 展开，调用前后焦点窗口不变
---@param state table
---@return boolean handled
function M.toggle_all_folds(state)
  ensure_runtime()
  return state.view and right_keymaps.toggle_all_folds(state.view) or false
end

--- 按当前远程状态重装右栏映射（<Esc> 是否绑定随之变化）；只处理已装过映射的 buffer
---@param state table
function M.refresh_keymaps(state)
  local view = state.view
  if not view or not right_keymaps then return end
  for _, buf in ipairs({ view.a_buf, view.b_buf }) do
    if buf and api.nvim_buf_is_valid(buf) and vim.b[buf].vv_git_right_keys ~= nil then
      right_keymaps.install(buf)
    end
  end
end

---@param state table
function M.close(state)
  RightImage.clear(state)
  state._diff_sync_run = nil
  if state._diff_sync then
    state._diff_sync:dispose()
    state._diff_sync = nil
  end
  -- close 也是上下文失效边界：即使当前尚未 attach view，也必须废弃所有在途 show
  state._show_req_id = (state._show_req_id or 0) + 1
  local view = state.view

  if not view then return end
  ensure_runtime()
  Conflict.reset(state)

  -- inline diff 的 TextChanged autocmd + extmark 在自家 namespace，关 view 必须显式拆
  if view._inline_cleanup then pcall(view._inline_cleanup) end
  if view.a_win and api.nvim_win_is_valid(view.a_win) then
    pcall(api.nvim_win_close, view.a_win, true)
  end

  if view.c_win and api.nvim_win_is_valid(view.c_win) then
    pcall(api.nvim_win_close, view.c_win, true)
  end

  if view.c_buf then
    right_keymaps.remove(view.c_buf)
    Conflict.remove_keymaps(view.c_buf)
  end

  -- b_win 是工作区文件，不主动关，只清 diff opts
  if view.b_win and api.nvim_win_is_valid(view.b_win) then
    right_options.restore(view.b_win)
    vim.w[view.b_win].vv_statuscol_git_disabled = nil
  end

  -- 拆 buf-local 快捷键；a_buf 是 bufhidden=wipe 自动清，b_buf 需显式处理
  if view.b_buf then right_keymaps.remove(view.b_buf) end
  state.view = nil
end

-- 仅清 b_win 的 diff winopts，保留 state.view（narrow 模式降级时用，便于 wide 复原）
---@param state table
function M.clear_b_winopts(state)
  local view = state.view
  if view and view.b_win and api.nvim_win_is_valid(view.b_win) then
    ensure_runtime()
    right_options.restore(view.b_win)
  end
end

return M
