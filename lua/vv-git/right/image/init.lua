-- vv-git 右栏图片预览与新旧双栏图片对比协调器
--
-- 子模块职责：
--   • targets.lua — 将 VVGitRightPlan 映射为单栏或双栏 VVGitImageSideTarget
--   • blob.lua    — 工作区读盘与 `git cat-file` 历史 Blob 按 OID 内容寻址缓存
--   • format.lua  — 带 Revision / Dimensions 的属性页排版与只读信息 Buffer 写入

local Path = require('vv-utils.path')
local api = vim.api
local Blob = require('vv-git.right.image.blob')
local Format = require('vv-git.right.image.format')
local Targets = require('vv-git.right.image.targets')
local UtilImage = require('vv-utils.image')

local M = {
  is_image_candidate = Blob.is_image_candidate,
  is_svg_candidate = Blob.is_svg_candidate,
}

-- state -> { cancels: fun()[], handles: VVImageHandle[] }
M.sessions = setmetatable({}, { __mode = 'k' })

---@param state table
function M.clear(state)
  local session = M.sessions[state]
  if not session then return end
  M.sessions[state] = nil

  for _, cancel in ipairs(session.cancels) do
    pcall(cancel)
  end
  for _, handle in ipairs(session.handles) do
    pcall(function() handle:close() end)
  end
end

---@param session { cancels: fun()[], handles: VVImageHandle[] }
---@param buf integer
---@param win integer
---@param target VVGitImageSideTarget
---@param resolved VVGitImageSideResolved
---@param img_cfg? VVGitImageConfig
local function mount_side_image(session, buf, win, target, resolved, img_cfg)
  if not img_cfg or img_cfg.enabled == false then return end
  if resolved.too_large or not resolved.file_path or not resolved.meta then return end

  local max_bytes = img_cfg.max_size_mb * 1024 * 1024
  local source_key = Path.key(target.abspath)
  local zoom_opt = false
  if img_cfg.zoom ~= false then
    zoom_opt = type(img_cfg.zoom) == 'table' and vim.deepcopy(img_cfg.zoom) or {}
    zoom_opt.title = zoom_opt.title or ('%s · %s'):format(vim.fs.basename(target.relpath), target.title)
    if zoom_opt.max_size_bytes == nil then
      zoom_opt.max_size_bytes = max_bytes
    end
  end

  local handle = UtilImage.mount({
    buf = buf,
    win = win,
    src = resolved.file_path,
    meta = resolved.meta,
    max_width = img_cfg.max_width,
    max_height = img_cfg.max_height,
    max_size_bytes = max_bytes,
    zoom_on_click = zoom_opt,
    reserved_rows = function(meta_info)
      local header = Format.format_side_lines(target, resolved, meta_info.width, meta_info.height, meta_info.kind)
      return #header + 1
    end,
    check_owner = function(target_buf)
      return Path.key(vim.b[target_buf].vv_git_source_path) == source_key
    end,
    render = function(ctx)
      local header = Format.format_side_lines(target, resolved, ctx.meta.width, ctx.meta.height, ctx.meta.kind)
      header[#header + 1] = ''
      local start_row = #header
      vim.list_extend(header, ctx.grid_lines)
      Format.write_info_lines(ctx.buf, header)
      return start_row
    end,
  })
  session.handles[#session.handles + 1] = handle
end

---@class VVGitImageShowParams
---@field owner string
---@field node table
---@field section string
---@field plan VVGitRightPlan
---@field config VVGitConfig
---@field alive fun(bufs: (integer?)[]): boolean
---@field create_info_buf fun(lines: string[], source_path: string): integer
---@field attach_single fun(b_buf: integer, a_lines?: string[], side?: 'new'|'old')
---@field attach_dual_info fun(a_buf: integer, b_buf: integer)
---@field attach_plain_binary fun()

---@param state table
---@param params VVGitImageShowParams
function M.show(state, params)
  M.clear(state)

  local img_cfg = params.config and params.config.image
  local max_bytes = (img_cfg and img_cfg.max_size_mb) and (img_cfg.max_size_mb * 1024 * 1024) or false
  local session = { cancels = {}, handles = {} }
  M.sessions[state] = session

  ---@param target VVGitImageSideTarget
  ---@param resolved VVGitImageSideResolved
  local function present_single(target, resolved)
    local buf = Format.build_side_buf(params.create_info_buf, target, resolved, img_cfg)
    params.attach_single(buf, nil, nil)
    local b_win = state.view and state.view.b_win
    if b_win and api.nvim_win_is_valid(b_win) then
      mount_side_image(session, buf, b_win, target, resolved, img_cfg)
    end
  end

  local mode, first_target, second_target = Targets.build(params.plan, params.owner, params.node)

  if mode == 'single' then
    session.cancels[#session.cancels + 1] = Blob.resolve_side(params.owner, first_target, max_bytes, function(resolved)
      if M.sessions[state] ~= session or not params.alive({}) then return end
      if not resolved.ok then
        params.attach_plain_binary()
        return
      end
      present_single(first_target, resolved)
    end)
    return
  end

  local right_target = assert(second_target)
  local a_res, b_res
  local a_done, b_done = false, false
  local function finalize()
    if not (a_done and b_done) then return end
    if M.sessions[state] ~= session or not params.alive({}) then return end

    if not a_res.ok and not b_res.ok then
      params.attach_plain_binary()
      return
    end
    if not a_res.ok then
      present_single(right_target, b_res)
      return
    end
    if not b_res.ok then
      present_single(first_target, a_res)
      return
    end

    local a_buf = Format.build_side_buf(params.create_info_buf, first_target, a_res, img_cfg)
    local b_buf = Format.build_side_buf(params.create_info_buf, right_target, b_res, img_cfg)
    params.attach_dual_info(a_buf, b_buf)

    local view = state.view
    if view then
      if view.a_win and api.nvim_win_is_valid(view.a_win) then
        mount_side_image(session, a_buf, view.a_win, first_target, a_res, img_cfg)
      end
      if view.b_win and api.nvim_win_is_valid(view.b_win) then
        mount_side_image(session, b_buf, view.b_win, right_target, b_res, img_cfg)
      end
    end
  end

  session.cancels[#session.cancels + 1] = Blob.resolve_side(params.owner, first_target, max_bytes, function(res)
    a_res = res
    a_done = true
    finalize()
  end)
  session.cancels[#session.cancels + 1] = Blob.resolve_side(params.owner, right_target, max_bytes, function(res)
    b_res = res
    b_done = true
    finalize()
  end)
end

return M
