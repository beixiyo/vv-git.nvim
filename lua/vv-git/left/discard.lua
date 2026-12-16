-- Discard confirmation and irreversible operation lifecycle

local Git = require('vv-git.git')
local State = require('vv-git.state')
local Async = require('vv-utils.async')
local Confirm = require('vv-utils.confirm')
local Subrepo = require('vv-git.subrepo')
local Fs = require('vv-utils.fs')
local LeftLoading = require('vv-git.left.loading')

local M = {}
local scope = Async.scope({ cancel_previous = true })

---@param name string
---@param path string
---@return boolean
local function under(name, path)
  return name == path or name:sub(1, #path + 1) == path .. '/'
end

-- discard 在磁盘上还原或删除了文件，让已打开的 buffer 跟上，否则 LSP 会继续以旧内容、已不存在的路径为准：
--   - 文件被删掉（未跟踪文件；或还原后不存在）：关闭未修改的 buffer，服务端收到 didClose（Fs.close_stale_buffers）
--   - 文件被还原：对未修改的 buffer checktime，autoread 重新加载，服务端收到新内容（关掉 autoread 时跳过）
-- 已修改的 buffer 这里不关闭、不 checktime（关闭会丢失未保存内容）；Neovim 自己之后的时间戳检查仍可能对它弹 W12
---@param root string
---@param paths string[] 相对 root 的路径
local function sync_buffers(root, paths)
  for _, relpath in ipairs(paths) do
    local path = vim.fs.normalize(root .. '/' .. relpath)
    Fs.close_stale_buffers(path)

    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].buftype == '' and not vim.bo[buf].modified then
        local name = vim.api.nvim_buf_get_name(buf)
        if name ~= '' and under(vim.fs.normalize(name), path) then
          -- 必须带 bufnr：不带参数的 checktime 检查全部 buffer，已修改且被还原的 buffer 照样会弹 W12
          -- 关掉 autoread 时 checktime 会弹阻塞的 W11 提示，留给 Neovim 之后自己检查
          pcall(vim.api.nvim_buf_call, buf, function()
            if vim.o.autoread then vim.cmd('silent! checktime ' .. buf) end
          end)
        end
      end
    end
  end
end

-- 捕获工作区路径的轻量元数据签名（单次 lstat，不读文件内容、不递归目录）
-- 仅用于会覆盖或删除工作区文件的 tracked / untracked 丢弃，防止确认期间其他进程写入的新内容被抹掉
---@param abs string
---@return table
function M.worktree_signature(abs)
  local st = vim.uv.fs_lstat(abs)
  if not st then return { missing = true } end
  return {
    type = st.type,
    ino = st.ino,
    size = st.size,
    mtime_sec = st.mtime and st.mtime.sec or 0,
    mtime_nsec = st.mtime and st.mtime.nsec or 0,
    ctime_sec = st.ctime and st.ctime.sec or 0,
    ctime_nsec = st.ctime and st.ctime.nsec or 0,
  }
end

---@param a table?
---@param b table?
---@return boolean
local function same_signature(a, b)
  if a == b then return true end
  if not a or not b then return false end
  return a.missing == b.missing
      and a.type == b.type
      and a.ino == b.ino
      and a.size == b.size
      and a.mtime_sec == b.mtime_sec
      and a.mtime_nsec == b.mtime_nsec
      and a.ctime_sec == b.ctime_sec
      and a.ctime_nsec == b.ctime_nsec
end

-- 确认后、真正写入前实时复核目标路径的 Git 状态与工作区元数据，防止确认期间其他进程改写了暂存区或工作区
---@param groups table[]
---@param cb fun(ok:boolean, reason?:string, level?:integer)
---@return fun() cancel
local function verify_groups(groups, cb)
  local targets = {}
  for _, group in ipairs(groups) do
    if group.expected and next(group.expected) then
      targets[#targets + 1] = group
    end
  end
  if #targets == 0 then
    cb(true)
    return function() end
  end

  local verify_scope = Async.scope()
  local pending = #targets
  local settled = false

  local function fail(reason, level)
    if settled then return end
    settled = true
    verify_scope:dispose()
    cb(false, reason, level)
  end

  for _, group in ipairs(targets) do
    local req = verify_scope:begin({ key = group.root, mode = 'parallel' })
    local norm_root = vim.fs.normalize(group.root)
    local cancel_idx = Git.index(group.root, function(fresh)
      if not req:finish() or settled then return end
      if not fresh then
        fail('failed to refresh Git status before operation', vim.log.levels.ERROR)
        return
      end
      if fresh.intent_to_add_error then
        fail('cannot verify intent-to-add state: ' .. fresh.intent_to_add_error, vim.log.levels.ERROR)
        return
      end

      local status_map = fresh.status_map or {}
      local rename_map = fresh.rename_map or {}
      local ita_map = fresh.intent_to_add
      for relpath, exp in pairs(group.expected) do
        local abs = vim.fs.normalize(norm_root .. '/' .. relpath)
        local actual_xy = status_map[abs]
        local actual_old = rename_map[abs]
        if ita_map == nil and (exp.intent_to_add or Git.is_intent_to_add_candidate(actual_xy)) then
          fail('intent-to-add state unavailable for ' .. relpath, vim.log.levels.ERROR)
          return
        end
        local actual_ita = (ita_map and ita_map[abs]) == true
        if actual_xy ~= exp.xy or actual_old ~= exp.rename_old or actual_ita ~= exp.intent_to_add then
          fail('Git status changed for ' .. relpath .. '; panel refreshed, please retry', vim.log.levels.WARN)
          return
        end
        if exp.worktree and not same_signature(exp.worktree, M.worktree_signature(abs)) then
          fail('File changed on disk for ' .. relpath .. '; panel refreshed, please retry', vim.log.levels.WARN)
          return
        end
      end

      pending = pending - 1
      if pending == 0 then
        settled = true
        verify_scope:dispose()
        cb(true)
      end
    end)
    req:set_cancel(cancel_idx)
  end

  return function()
    settled = true
    verify_scope:dispose()
  end
end

---@param state table
---@param groups {root:string, tracked?:string[], untracked?:string[], intent_to_add?:string[], expected?:table<string, table>}[]
---@param opts {title:string, message:any, severity:'info'|'warn'|'danger', confirm_label?:string, error_label?:string, preserve_cursor?:boolean, after:fun(), on_cancel?:fun(), owner_root?:string, owner_generation?:integer, loading_items?:{root:string, base:string, relpath?:string}[]}
function M.confirm(state, groups, opts)
  local owner_root = opts.owner_root or state.git_root
  local owner_generation = opts.owner_generation or State.root_generation(state)
  -- 按键时预设的落点 hint 先收起、写入完成后再放回：确认浮窗抢焦点会发 BufEnter 触发 auto_refresh，
  -- 带 hint 的渲染会在用户确认前就把光标挪到相邻文件。必须在 begin 之前取出，被顶掉的旧请求
  -- disposer 会清空 state._action_hint
  local hint = state._action_hint
  state._action_hint = nil
  local request = scope:begin({ key = 'discard' })
  local handle

  local function groups_are_current()
    for _, group in ipairs(groups) do
      if Subrepo.current_root(state, group.root) ~= group.root then return false end
    end
    return true
  end

  local function current()
    local panel = state.panel
    return request:is_current()
        and State.is_current(state)
        and not state._closing
        and state.git_root == owner_root
        and State.root_generation(state) == owner_generation
        and groups_are_current()
        and (not panel or (panel.buf and vim.api.nvim_buf_is_valid(panel.buf)
          and panel.win and vim.api.nvim_win_is_valid(panel.win)))
  end

  local function dispose()
    state._action_hint = nil
    request:dispose()
  end

  handle = Confirm.open({
    title = opts.title,
    message = opts.message,
    severity = opts.severity,
    confirm_label = opts.confirm_label or 'Discard',
    on_confirm = function()
      if not current() then dispose(); return end
      -- 确认后才显示：被丢弃项上转圈，直到写入后的 reload 渲染完成（项从面板消失或状态更新）
      local written = LeftLoading.begin_write(state, opts.loading_items or {})
      local operations = {}
      local write_opts = { is_current = current }
      for _, group in ipairs(groups) do
        local tracked = group.tracked or {}
        local untracked = group.untracked or {}
        local intent_to_add = group.intent_to_add or {}
        if #tracked > 0 then
          operations[#operations + 1] = { root = group.root, paths = tracked, apply = Git.discard, sync = true }
        end
        if #untracked > 0 then
          operations[#operations + 1] = {
            root = group.root,
            paths = untracked,
            apply = Git.discard_untracked,
            sync = true,
          }
        end
        if #intent_to_add > 0 then
          operations[#operations + 1] = {
            root = group.root,
            paths = intent_to_add,
            apply = Git.remove_intent_to_add,
            opts = write_opts,
            sync = false,
          }
        end
      end

      local function run(index, first_error)
        if not current() then written(false); dispose(); return end
        local operation = operations[index]
        if not operation then
          if first_error then
            vim.notify(
              string.format('[vv-git] %s failed: %s', opts.error_label or 'discard', tostring(first_error)),
              vim.log.levels.ERROR
            )
          end
          -- 部分失败也交给随后的 reload 清帧：成功项消失、失败项留在原处
          local finished = request:finish()
          written(finished)
          if finished then
            -- finish 会执行 disposer 清空 hint，写入完成后再放回，交给 after 的 reload 渲染落到相邻文件；
            -- 仅撤销仍存在于工作区的 intent-to-add 时文件留在原分组（A → ?），不跳过当前文件
            if not opts.preserve_cursor then
              state._action_hint = hint
            end
            opts.after()
          end
          return
        end
        operation.apply(operation.root, operation.paths, function(ok, err)
          -- 不论成败、也不论面板是否已过期都要同步：磁盘可能已经被部分改动
          -- 同步出错（用户 autocmd 等）不能打断后续操作与面板刷新
          if operation.sync ~= false then
            pcall(sync_buffers, operation.root, operation.paths)
          end
          run(index + 1, first_error or (not ok and (err or 'operation failed')) or nil)
        end, operation.opts)
      end

      local cancel_verify = verify_groups(groups, function(ok, reason, level)
        if not current() then written(false); dispose(); return end
        if not ok then
          vim.notify('[vv-git] ' .. tostring(reason), level or vim.log.levels.WARN)
          local finished = request:finish()
          written(finished)
          if finished then opts.after() end
          return
        end
        run(1)
      end)
      request:set_cancel(cancel_verify)
    end,
    on_cancel = function()
      dispose()
      if opts.on_cancel then opts.on_cancel() end
    end,
  })

  if type(handle) == 'table' and type(handle.close) == 'function' then
    request:set_disposer(function()
      state._action_hint = nil
      handle.close()
    end)
  else
    request:dispose()
  end
end

function M.cancel()
  scope:cancel()
end

return M
