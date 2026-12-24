local Path = require('vv-utils.path')
-- Git 工作区与历史版本图片源文件提取（按 Blob OID 内容寻址落盘缓存到 stdpath('cache')/vv-git/blobs）

local CacheDir = require('vv-utils.fs.cache_dir')
local FileProbe = require('vv-utils.fs.file_probe')
local Fs = require('vv-utils.fs')
local Process = require('vv-utils.process')
local UtilImage = require('vv-utils.image')

local uv = vim.uv

local M = {}

local BLOB_CACHE_MAX_BYTES = 100 * 1024 * 1024 -- 100 MiB

---@param path string
---@return string
local function ext_of(path)
  return (vim.fs.basename(path):match('%.([%w_]+)$') or ''):lower()
end

---判断已被 binary 策略拦截的路径是否属于图片（磁盘存在时按文件头魔数核验；已删除/历史路径按共享扩展名表核验）
---@param abspath string
---@param historical? boolean
---@return boolean
function M.is_image_candidate(abspath, historical)
  if historical or not uv.fs_stat(abspath) then return UtilImage.is_image_ext(abspath) end
  return UtilImage.inspect(abspath) ~= nil
end

---历史版本按扩展名路由，工作区还要核验文件头
---@param abspath string
---@param historical? boolean
---@return boolean
function M.is_svg_candidate(abspath, historical)
  local ext = ext_of(abspath)
  if ext ~= 'svg' and ext ~= 'svgz' then return false end
  if historical or not uv.fs_stat(abspath) then return true end
  local meta = UtilImage.inspect(abspath)
  return meta ~= nil and meta.format == 'svg'
end

---@return string
---@return VVFsCacheDirStore
local function ensure_blob_cache_dir()
  local dir = Path.norm(vim.fn.stdpath('cache') .. '/vv-git/blobs')
  Fs.mkdir_p(dir)
  local store = CacheDir.for_dir({
    dir = dir,
    max_bytes = BLOB_CACHE_MAX_BYTES,
  })
  return dir, store
end

---解析单侧目标（工作区直接读盘；Git 版本经 `git cat-file --batch-check` + `cat-file blob` 提取缓存）
---@param owner string
---@param target VVGitImageSideTarget
---@param max_bytes? integer|false
---@param callback fun(resolved: VVGitImageSideResolved)
---@return fun() cancel
function M.resolve_side(owner, target, max_bytes, callback)
  if target.kind == 'worktree' then
    local probe = FileProbe.inspect(target.abspath)
    local meta = UtilImage.inspect(target.abspath)
    local over = (max_bytes and probe.size and probe.size > max_bytes) or false
    callback({
      ok = probe.exists and meta ~= nil,
      file_path = target.abspath,
      probe = probe,
      meta = meta,
      size = probe.size,
      too_large = over,
    })
    return function() end
  end

  local cancelled = false
  local active_cancel
  local spec = target.rev .. ':' .. target.relpath

  active_cancel = Process.start(
    { 'git', '-C', owner, 'cat-file', '--batch-check' },
    { stdin = spec .. '\n', text = true },
    function(check_res)
      if cancelled then return end
      if check_res.code ~= 0 or type(check_res.stdout) ~= 'string' then
        callback({ ok = false })
        return
      end

      local line = vim.trim(check_res.stdout)
      local oid, obj_type, size_str = line:match('^(%x+)%s+(%S+)%s+(%d+)$')
      if not oid or obj_type ~= 'blob' then
        callback({ ok = false })
        return
      end

      local size = tonumber(size_str) or 0
      local ext = ext_of(target.relpath)
      local suffix = ext ~= '' and ('.' .. ext) or ''
      local cache_dir, blob_store = ensure_blob_cache_dir()
      local blob_path = cache_dir .. '/' .. oid .. suffix

      local cached = uv.fs_stat(blob_path)
      if cached and cached.size == size then
        blob_store:touch(blob_path)
        local probe = FileProbe.inspect(blob_path)
        local meta = UtilImage.inspect(blob_path)
        callback({
          ok = meta ~= nil,
          file_path = blob_path,
          probe = probe,
          meta = meta,
          size = size,
          too_large = (max_bytes and size > max_bytes) or false,
        })
        return
      end

      if max_bytes and size > max_bytes then
        callback({
          ok = true,
          file_path = nil,
          probe = {
            path = target.abspath,
            exists = true,
            readable = true,
            binary = true,
            kind = UtilImage.ext_kind(target.relpath) or 'Binary data',
            size = size,
            executable = false,
            symlink = false,
            link_broken = false,
            link_loop = false,
          },
          meta = nil,
          size = size,
          too_large = true,
        })
        return
      end

      active_cancel = Process.start(
        { 'git', '-C', owner, 'cat-file', 'blob', oid },
        { text = false },
        function(blob_res)
          if cancelled then return end
          local bytes = blob_res.stdout
          if blob_res.code ~= 0 or not bytes or #bytes ~= size
            or not pcall(Fs.write_all, blob_path, bytes, { mode = 384, fsync = false })
          then
            callback({ ok = false })
            return
          end
          blob_store:record(blob_path, size)

          local probe = FileProbe.inspect(blob_path)
          local meta = UtilImage.inspect(blob_path)
          callback({
            ok = meta ~= nil,
            file_path = blob_path,
            probe = probe,
            meta = meta,
            size = size,
            too_large = false,
          })
        end
      )
    end
  )

  return function()
    if cancelled then return end
    cancelled = true
    if active_cancel then active_cancel() end
  end
end

---@class VVGitImageSideTarget
---@field kind 'worktree'|'rev'
---@field rev? string
---@field side 'old'|'new'
---@field title string
---@field relpath string
---@field abspath string

---@class VVGitImageSideResolved
---@field ok boolean
---@field file_path? string
---@field probe? VVFsFileInfo
---@field meta? VVImageMeta
---@field size? integer
---@field too_large? boolean

return M
