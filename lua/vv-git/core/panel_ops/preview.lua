-- panel 预览与 diff 文件导航

local Timer = require('vv-utils.timer')

local L = {}

---@param context table
---@return table
function L.new(context)
  local M = {}
  local State = context.State
  local Keymaps = context.Keymaps
  local RightView = context.RightView
  local Navigation = context.Navigation
  local function config() return context.config() end
  local function narrow() return context.narrow() end

  M._reshow_view = State.guarded(function(state)
    local view = state.view
    if not view or not view.node then return end
    -- 新文件的异步 show 尚未 attach 时，state.view 仍指向旧 buffer。此时任何
    -- 被动 reshow 都不能拿旧 view 再发请求，否则会以更大的 req_id 覆盖新目标
    if not RightView.is_attached_current(state) then return end

    local node, section = view.node, view.section
    state.view.path = nil
    state._reshow_restore_win = vim.api.nvim_get_current_win()
    RightView.show(state, node, section, narrow(), view.root)
  end)

  M.toggle_image_view = State.guarded(function(state)
    local cfg = config()
    if not cfg.image or cfg.image.enabled == false then
      vim.notify('[vv-git] Image rendering is disabled in config', vim.log.levels.WARN)
      return
    end
    state.svg_image_view = not state.svg_image_view
    vim.notify('[vv-git] SVG image view: ' .. (state.svg_image_view and 'on' or 'off'), vim.log.levels.INFO)

    -- 左栏移动后可能仍在防抖或读取 Blob，优先使用光标目标，而不是旧的右栏
    if state.panel and state.panel.win == vim.api.nvim_get_current_win() then
      local id = Keymaps.id_under_cursor(state)
      if id and not id.section_header and id.node and not id.node.is_dir then
        state.cur_path = id.node.relpath
        state.cur_section = id.section
        RightView.show(state, id.node, id.base, narrow(), id.root or state.git_root)
        return
      end
    end
    M._reshow_view()
  end)

  M._preview = State.guarded(function(state)
    if not config().preview then return end
    if not state.panel or state.panel.win ~= vim.api.nvim_get_current_win() then return end

    local id = Keymaps.id_under_cursor(state)
    if not id or id.section_header then return end
    local node = id.node

    if not node then return end
    if node.is_dir and not config().directory_preview then return end

    local root = id.root or state.git_root
    local view = state.view

    if view and RightView.is_attached_current(state)
      and view.path == node.relpath and view.section == id.base and view.root == root
        and (view.node and view.node.xy) == node.xy
        and view.b_win and vim.api.nvim_win_is_valid(view.b_win) then
      return
    end
    -- 目录只是变更树的聚合节点，预览它不改变「当前文件」，否则 stage / 导航
    -- 这些按文件工作的动作会拿着一个目录路径去执行
    if not node.is_dir then
      state.cur_path = node.relpath
      state.cur_section = id.section
    end

    RightView.show(state, node, id.base, narrow(), root)
  end)

  -- 预览防抖：单例常驻 timer，wait 每次读取最新 config
  local preview_debounced = Timer.debounce(function()
    M._preview()
  end, function() return config().preview_debounce_ms end)

  -- CursorMoved 入口：按距上次移动的间隔区分单按与按住
  --   间隔 > preview_debounce_ms：单独一次 j/k，立即预览，不白等防抖
  --   间隔 ≤ preview_debounce_ms：正在按住连切，交给防抖，停下后只预览最后一个文件
  -- 前一种情况防抖窗口早已过去，不会有待执行的防抖回调与之重复
  -- preview_debounce_ms = 0 时始终同步直刷
  local last_move_ms
  M._preview_on_move = function()
    local wait = config().preview_debounce_ms
    local now = vim.uv.hrtime() / 1e6
    local idle = last_move_ms == nil or now - last_move_ms > wait
    last_move_ms = now

    if wait > 0 and not idle then
      preview_debounced()
    else
      M._preview()
    end
  end

  -- 从右侧 buffer 切换左栏中的上/下一个文件。只移动 panel 光标，不把焦点
  -- 切到 panel；RightView 的 restore 机制会在异步 show 完成后回到触发窗口
  M._navigate_view_file = State.guarded(function(state, direction, count)
    local panel = state.panel
    if not panel or not panel.win or not vim.api.nvim_win_is_valid(panel.win) then return end

    local current = vim.api.nvim_win_get_cursor(panel.win)[1]
    local target = Navigation.move(panel.id_by_line, current, direction, function(id)
      local node = id and id.node
      local root = id and (id.root or state.git_root)
      return node and not node.is_dir and root
    end, count)
    if not target then return end

    local restore_win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_cursor(panel.win, { target.lnum, 0 })
    state.cur_path = target.id.node.relpath
    state.cur_section = target.id.section
    state._reshow_restore_win = restore_win
    local root = target.id.root or state.git_root
    RightView.show(state, target.id.node, target.id.base, narrow(), root)
  end)

  -- 右侧 buffer 的 g?：读取当前 buffer 的键位，冲突视图把 Conflict 分类提到最前
  M._view_help = State.guarded(function(state)
    local view = state.view
    local mode = view and view.section == 'conflicts' and 'conflict' or 'diff'
    require('vv-git.help').open(state, {
      source_buf = vim.api.nvim_get_current_buf(),
      mode = mode,
    })
  end)

  return M
end

return L
