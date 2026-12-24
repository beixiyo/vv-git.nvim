-- Git 右栏图片属性页排版与只读信息 Buffer 写入（复用 vv-utils.fs.file_format）

local api = vim.api
local FileFormat = require('vv-utils.fs.file_format')
local FileHighlight = require('vv-utils.fs.file_info_highlight')
local Targets = require('vv-git.right.image.targets')
local UtilImage = require('vv-utils.image')

local M = {}

local hint_ns = api.nvim_create_namespace('vv-git.image-hint')

---@param buf integer
---@param lines string[]
---@param hint_line? integer
function M.write_info_lines(buf, lines, hint_line)
  api.nvim_set_option_value('modifiable', true, { buf = buf })
  api.nvim_set_option_value('readonly', false, { buf = buf })
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  api.nvim_set_option_value('modifiable', false, { buf = buf })
  api.nvim_set_option_value('readonly', true, { buf = buf })

  FileHighlight.apply(buf)
  api.nvim_buf_clear_namespace(buf, hint_ns, 0, -1)
  if hint_line and lines[hint_line] then
    api.nvim_buf_set_extmark(buf, hint_ns, hint_line - 1, 0, {
      end_col = #lines[hint_line],
      hl_group = 'Comment',
    })
  end
end

---@param target VVGitImageSideTarget
---@param resolved VVGitImageSideResolved
---@param width? integer
---@param height? integer
---@param kind_override? string
---@param max_size_mb? number
---@return string[] lines
---@return integer? hint_line
function M.format_side_lines(target, resolved, width, height, kind_override, max_size_mb)
  local base_probe = vim.tbl_extend('force', {}, resolved.probe, {
    modified = target.kind == 'worktree' and resolved.probe.modified or nil,
  })
  local image_kind = kind_override
    or (resolved.meta and resolved.meta.kind)
    or UtilImage.ext_kind(target.relpath)
  local w = width or (resolved.meta and resolved.meta.width)
  local h = height or (resolved.meta and resolved.meta.height)

  local lines = FileFormat.lines(base_probe, {
    title = target.title,
    display_path = target.relpath,
    kind = image_kind,
    revision = target.rev and Targets.rev_display(target.rev) or nil,
    dimensions = (w and h) and { width = w, height = h } or nil,
  })

  local hint_line
  if resolved.too_large and max_size_mb then
    lines[#lines + 1] = ''
    lines[#lines + 1] = ('Hint: Image exceeds %.4g MiB limit'):format(max_size_mb)
    hint_line = #lines
  end

  return lines, hint_line
end

---@param create_info_buf fun(lines: string[], source_path: string): integer
---@param target VVGitImageSideTarget
---@param resolved VVGitImageSideResolved
---@param img_cfg? VVGitImageConfig
---@return integer buf
function M.build_side_buf(create_info_buf, target, resolved, img_cfg)
  local max_mb = img_cfg and img_cfg.max_size_mb
  local lines, hint_line = M.format_side_lines(target, resolved, nil, nil, nil, max_mb)
  local buf = create_info_buf(lines, target.abspath)
  M.write_info_lines(buf, lines, hint_line)
  return buf
end

return M
