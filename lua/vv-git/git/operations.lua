-- Git 索引与基础操作：状态分类、index 写队列、stage/commit/discard

local utils_git = require('vv-utils.git')
local Async = require('vv-utils.async')
local UProcess = require('vv-utils.process')
local Fs = require('vv-utils.fs')
local Process = require('vv-git.process')
local IndexLock = require('vv-git.index_lock')
local IndexQueue = require('vv-git.index_queue')

local M = {}
local index_resolutions = {}

-- Git cache_entry.ce_flags 中的 CE_INTENT_TO_ADD（1 << 29），由 index v3+ 扩展标志加载
local CE_INTENT_TO_ADD = 0x20000000
local LS_FILES_BATCH_SIZE = 500

-- 严格解析 `git ls-files --debug -z` 输出，提取带 CE_INTENT_TO_ADD 标志的规范绝对路径集合，
-- 同时记录实际返回的所有索引路径（seen），供调用方校验候选路径是否全部得到核验（fail-closed）
-- 每条记录形如 `<path>\0  ctime: ...\n...  size: <n>\tflags: <hex>\n`
---@param data string?
---@param root string
---@param out? table<string, boolean>
---@param seen? table<string, boolean>
---@return table<string, boolean>? intent_to_add, table<string, boolean>? seen, string? err
local function parse_intent_to_add_debug(data, root, out, seen)
  out = out or {}
  seen = seen or {}
  if not data or data == '' then return out, seen, nil end

  local norm_root = vim.fs.normalize(root)
  local parts = vim.split(data, '\0', { plain = true })
  if #parts < 2 then return nil, nil, 'unexpected git ls-files --debug output' end

  local path = parts[1]
  for i = 2, #parts do
    if path == '' then return nil, nil, 'unexpected empty path in git ls-files --debug output' end
    local block = parts[i]
    if block:sub(1, 8) ~= '  ctime:' then
      return nil, nil, 'unexpected git ls-files --debug record header'
    end
    local _, finish, flags_hex = block:find('\n  size:[^\n]*\tflags: (%x+)\r?\n')
    if not finish then return nil, nil, 'missing flags field in git ls-files --debug output' end

    local flags = tonumber(flags_hex, 16)
    if not flags then return nil, nil, 'invalid flags hex in git ls-files --debug output' end
    local abs = vim.fs.normalize(norm_root .. '/' .. path)
    seen[abs] = true
    if bit.band(flags, CE_INTENT_TO_ADD) ~= 0 then
      out[abs] = true
    end
    path = block:sub(finish + 1)
  end

  if path ~= '' then return nil, nil, 'unexpected trailing data in git ls-files --debug output' end
  return out, seen, nil
end

-- 判断 porcelain XY 是否可能涉及 intent-to-add：
--   * 工作区新增（ A / DA）：已登记且文件存在
--   * 无暂存差异的工作区删除（ D）：已登记后删除与已提交文件删除共用状态码，需向索引核实
--   * 工作区 rename/copy（ R / C）：Git 可能把空/已删 intent-to-add 折叠进配对
---@param xy string?
---@return boolean
function M.is_intent_to_add_candidate(xy)
  if not xy or xy == '??' or utils_git.is_conflict(xy) then return false end
  local x = xy:sub(1, 1)
  local y = xy:sub(2, 2)
  return y == 'A' or (x == ' ' and y == 'D') or y == 'R' or y == 'C'
end

-- 筛出需要向索引核实 CE_INTENT_TO_ADD 的候选相对路径；无候选时不额外起进程
---@param root string
---@param status_map table<string, string>?
---@param rename_map table<string, string>?
---@return string[]
local function intent_to_add_candidates(root, status_map, rename_map)
  local norm_root = vim.fs.normalize(root)
  local prefix = norm_root .. '/'
  local seen = {}
  local candidates = {}

  local function add(abs)
    if not abs or seen[abs] then return end
    local rel = abs:sub(1, #prefix) == prefix and abs:sub(#prefix + 1) or abs
    if rel == '' then return end
    seen[abs] = true
    candidates[#candidates + 1] = rel
  end

  for abs, xy in pairs(status_map or {}) do
    if M.is_intent_to_add_candidate(xy) then
      add(abs)
      if xy:sub(2, 2) == 'R' and rename_map and rename_map[abs] then
        add(rename_map[abs])
      end
    end
  end

  return candidates
end

-- 批量查询候选路径在 Git 索引中的 CE_INTENT_TO_ADD 状态（常规规模单子进程，超大批次按 500 切分）
-- 除格式校验外还校验完整性：所有候选路径都必须出现在 ls-files 结果中，否则 fail-closed
---@param root string
---@param candidates string[]
---@param cb fun(ok: boolean, intent_to_add?: table<string, boolean>, err?: string)
---@return fun() cancel
local function query_intent_to_add(root, candidates, cb)
  local norm_root = vim.fs.normalize(root)
  local result, seen = {}, {}
  if #candidates == 0 then
    cb(true, result)
    return function() end
  end

  local scope = Async.scope({ cancel_previous = true })

  local function run_batch(start_idx)
    if scope:is_disposed() then return end
    local req = scope:begin({ key = 'batch' })
    local stop_idx = math.min(#candidates, start_idx + LS_FILES_BATCH_SIZE - 1)
    local cmd = { 'git', '--literal-pathspecs', '-C', norm_root, 'ls-files', '--debug', '-z', '--' }
    for i = start_idx, stop_idx do
      cmd[#cmd + 1] = candidates[i]
    end

    local cancel_proc = UProcess.start(cmd, { text = false }, function(r)
      if not req:finish() then return end
      if r.code ~= 0 then
        cb(false, nil, r.stderr or 'git ls-files --debug failed')
        return
      end
      local parsed, _, parse_err = parse_intent_to_add_debug(r.stdout, norm_root, result, seen)
      if not parsed then
        cb(false, nil, parse_err)
        return
      end
      if stop_idx < #candidates then
        run_batch(stop_idx + 1)
      else
        for _, rel in ipairs(candidates) do
          if not seen[vim.fs.normalize(norm_root .. '/' .. rel)] then
            cb(false, nil, 'incomplete git ls-files --debug output: missing ' .. rel)
            return
          end
        end
        cb(true, result)
      end
    end)
    req:set_cancel(cancel_proc)
  end

  run_batch(1)
  return function() scope:dispose() end
end

---@param root string
---@param cb fun(index: vv-utils.git.Index?)
---@return fun() cancel
function M.index(root, cb)
  local scope = Async.scope({ cancel_previous = true })
  local status_req = scope:begin({ key = 'index' })

  local cancel_status = utils_git.index(root, function(idx)
    if not status_req:finish() then return end
    if not idx then cb(nil); return end

    local candidates = intent_to_add_candidates(root, idx.status_map, idx.rename_map)
    if #candidates == 0 then
      idx.intent_to_add = {}
      cb(idx)
      return
    end

    local ita_req = scope:begin({ key = 'index' })
    local cancel_ita = query_intent_to_add(root, candidates, function(ok, ita_map, err)
      if not ita_req:finish() then return end
      if ok then
        idx.intent_to_add = ita_map
      else
        idx.intent_to_add = nil
        idx.intent_to_add_error = err or 'failed to inspect intent-to-add state'
      end
      cb(idx)
    end)
    ita_req:set_cancel(cancel_ita)
  end, { untracked = 'all', ignored = false })

  status_req:set_cancel(cancel_status)
  return function() scope:dispose() end
end

M.is_conflict = utils_git.is_conflict

---@param xy string
---@return boolean staged, boolean unstaged
function M.classify(xy)
  if xy == '??' then return false, true end
  if utils_git.is_conflict(xy) then return false, false end
  local x = xy:sub(1, 1)
  local y = xy:sub(2, 2)
  return x ~= ' ', y ~= ' '
end

local function exec_git(cmd, cb)
  vim.system(
    cmd,
    { text = true },
    vim.schedule_wrap(function(r)
      if r.code ~= 0 then cb(false, r.stderr or 'git failed') else cb(true) end
    end)
  )
end

local function run(root, args, cb)
  exec_git(vim.list_extend({ 'git', '-C', root }, args), cb)
end

---@param root string
---@param cb fun(ok:boolean, stderr?:string)
function M.init(root, cb)
  run(root, { 'init' }, cb)
end

local function with_index(root, action, cb, opts)
  IndexLock.ensure_available(root, function(ok, err)
    if not ok then cb(false, err); return end
    if opts and opts.is_current and not opts.is_current() then
      cb(false, 'Git operation cancelled: request is no longer current')
      return
    end
    local action_ok, action_err = xpcall(action, debug.traceback)
    if not action_ok then cb(false, action_err) end
  end)
end

local function queue_index_write(root, action, cb, opts)
  local canonical_root = vim.uv.fs_realpath(root)
      or vim.fs.normalize(vim.fn.fnamemodify(root, ':p'))
  local resolution_key = canonical_root .. '\0' .. (vim.env.GIT_INDEX_FILE or '')
  local resolution = index_resolutions[resolution_key]

  if not resolution then
    resolution = { pending = {} }
    index_resolutions[resolution_key] = resolution
  end

  local function enqueue(index_path)
    local index_key = vim.uv.fs_realpath(index_path)
    if not index_key then
      local parent = vim.fs.dirname(index_path)
      local real_parent = vim.uv.fs_realpath(parent)
      index_key = real_parent and (real_parent .. '/' .. vim.fs.basename(index_path))
          or vim.fs.normalize(index_path)
    end
    resolution.index_key = index_key

    IndexQueue.enqueue(index_key, function(done)
      with_index(root, function() action(done) end, done, opts)
    end, function(ok, err, idle)
      local callback_ok, callback_err = xpcall(function() cb(ok, err, idle) end, debug.traceback)
      if idle then
        vim.schedule(function()
          if IndexQueue.is_active(index_key) then return end
          for key, candidate in pairs(index_resolutions) do
            if candidate.index_key == index_key then index_resolutions[key] = nil end
          end
        end)
      end
      if not callback_ok then error(callback_err, 0) end
    end)
  end

  if resolution.path then enqueue(resolution.path); return end
  resolution.pending[#resolution.pending + 1] = {
    enqueue = enqueue,
    reject = function(err) cb(false, err) end,
  }
  if resolution.resolving then return end
  resolution.resolving = true

  IndexLock.resolve_path(root, function(index_path, err)
    resolution.resolving = false
    local pending = resolution.pending
    resolution.pending = {}
    if not index_path then
      index_resolutions[resolution_key] = nil
      for _, item in ipairs(pending) do
        local ok, callback_err = xpcall(function() item.reject(err) end, debug.traceback)
        if not ok then vim.schedule(function() error(callback_err, 0) end) end
      end
      return
    end
    resolution.path = index_path
    for _, item in ipairs(pending) do item.enqueue(index_path) end
  end)
end

-- 所有按字面路径操作的 Git 命令统一加 --literal-pathspecs，防止 `[id].tsx`、`*.ts` 等通配符误伤其他文件
local function run_paths(root, prefix_args, paths, cb)
  if #paths == 0 then cb(true); return end
  local cmd = vim.list_extend({ 'git', '--literal-pathspecs', '-C', root }, prefix_args)
  vim.list_extend(cmd, paths)
  exec_git(cmd, cb)
end

---@param root string
---@param paths string[]
---@param cb fun(ok:boolean, stderr?:string, idle?:boolean)
---@param opts? VVGitIndexWriteOptions
function M.stage(root, paths, cb, opts)
  queue_index_write(root, function(done)
    run_paths(root, { 'add', '--' }, paths, done)
  end, cb, opts)
end

---@param root string
---@param cb fun(ok:boolean, stderr?:string)
---@param opts? VVGitIndexWriteOptions
function M.stage_all(root, cb, opts)
  queue_index_write(root, function(done) run(root, { 'add', '-A' }, done) end, cb, opts)
end

---@param root string
---@param paths string[]
---@param cb fun(ok:boolean, stderr?:string, idle?:boolean)
---@param opts? VVGitIndexWriteOptions
function M.unstage(root, paths, cb, opts)
  if #paths == 0 then cb(true); return end
  queue_index_write(root, function(done)
    vim.system(
      { 'git', '-C', root, 'rev-parse', '--verify', 'HEAD' },
      { text = true },
      vim.schedule_wrap(function(r)
        if r.code == 0 then
          run_paths(root, { 'restore', '--staged', '--' }, paths, done)
        else
          run_paths(root, { 'rm', '--cached', '--' }, paths, done)
        end
      end)
    )
  end, cb, opts)
end

-- 仅移除 intent-to-add 索引登记：
--   * 走同一 index 写队列，持有队列槽位后再次核实目标仍带 CE_INTENT_TO_ADD，避免撤销期间被其他进程暂存的真实内容
--   * 使用 `rm --cached` 而非 `restore --staged`：同时兼容 unborn 仓库与 `DA`（保留已有暂存删除，不从 HEAD 覆盖索引）
---@param root string
---@param paths string[]
---@param cb fun(ok:boolean, stderr?:string, idle?:boolean)
---@param opts? VVGitIndexWriteOptions
function M.remove_intent_to_add(root, paths, cb, opts)
  if #paths == 0 then cb(true); return end
  queue_index_write(root, function(done)
    query_intent_to_add(root, paths, function(ok, ita_map, err)
      if not ok then
        done(false, err or 'failed to verify intent-to-add state')
        return
      end
      if opts and opts.is_current and not opts.is_current() then
        done(false, 'Git operation cancelled: request is no longer current')
        return
      end
      local norm_root = vim.fs.normalize(root)
      for _, p in ipairs(paths) do
        if not (ita_map and ita_map[vim.fs.normalize(norm_root .. '/' .. p)]) then
          done(false, 'Git index changed before removing intent-to-add: ' .. p)
          return
        end
      end
      run_paths(root, { 'rm', '--cached', '--' }, paths, done)
    end)
  end, cb, opts)
end

---@param root string
---@param paths string[]
---@param cb fun(ok:boolean, stderr?:string)
function M.discard(root, paths, cb)
  run_paths(root, { 'restore', '--worktree', '--' }, paths, cb)
end

---@param root string
---@param paths string[]
---@param cb fun(ok:boolean, stderr?:string)
function M.discard_untracked(root, paths, cb)
  -- 分片异步删除：大目录同步递归删除会冻结 UI（loading 帧也停住）；逐个路径删除，
  -- 单个路径失败记下后继续其余路径，与原同步实现的语义一致
  local errors = {}
  local function step(index)
    local p = paths[index]
    if not p then
      if #errors > 0 then cb(false, table.concat(errors, '\n')) else cb(true) end
      return
    end
    Fs.delete_async(root .. '/' .. p, {
      on_done = function(ok, err)
        if not ok then errors[#errors + 1] = p .. ': ' .. tostring(err) end
        step(index + 1)
      end,
    })
  end
  step(1)
end

---@param root string
---@param message string
---@param cb fun(ok:boolean, stderr?:string)
---@param opts? VVGitIndexWriteOptions
function M.commit(root, message, cb, opts)
  queue_index_write(root, function(done)
    vim.system(
      { 'git', '-C', root, 'commit', '-F', '-' },
      { text = true, stdin = message },
      vim.schedule_wrap(function(r)
        if r.code ~= 0 then
          done(false, r.stderr or r.stdout or 'commit failed')
        else
          done(true, r.stdout)
        end
      end)
    )
  end, cb, opts)
end

local function net_op(root, sub, cb)
  return Process.network({ 'git', '-C', root, sub }, cb)
end

---@param root string
---@param cb fun(ok:boolean, output?:string)
---@return fun() cancel
function M.push(root, cb) return net_op(root, 'push', cb) end

---@param root string
---@param cb fun(ok:boolean, output?:string)
---@return fun() cancel
function M.pull(root, cb) return net_op(root, 'pull', cb) end

---@param root string
---@param cb fun(has_staged: boolean)
function M.has_staged(root, cb)
  vim.system(
    { 'git', '-C', root, 'diff', '--cached', '--quiet' },
    { text = true },
    vim.schedule_wrap(function(r) cb(r.code == 1) end)
  )
end

M._run = run
M._run_paths = run_paths
M._queue_index_write = queue_index_write

---@class VVGitIndexWriteOptions
---@field is_current? fun():boolean Request guard checked immediately before starting Git. @default nil

return M
