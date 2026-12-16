-- 收集阶段只注册场景；每个场景由独立子进程执行
local T, child = dofile('tests/helpers.lua').new_set()

local CHILD_HELPERS = [=[
H = {}

function H.new_repo(opts)
  opts = opts or {}
  local root = vim.fn.tempname()
  vim.fn.mkdir(root, 'p')
  root = assert(vim.uv.fs_realpath(root))

  local function git(args)
    local cmd = { 'git', '--literal-pathspecs', '-C', root }
    vim.list_extend(cmd, args)
    local r = vim.system(cmd, { text = true }):wait()
    assert(r.code == 0, r.stderr)
    return r.stdout
  end

  local function write(rel, lines)
    local p = root .. '/' .. rel
    vim.fn.mkdir(vim.fn.fnamemodify(p, ':h'), 'p')
    vim.fn.writefile(lines, p)
  end

  local function del(rel) vim.fn.delete(root .. '/' .. rel) end
  local function read(rel) return vim.fn.readfile(root .. '/' .. rel) end
  local function stat(rel) return vim.uv.fs_lstat(root .. '/' .. rel) end
  local function status_text() return git({ '--no-optional-locks', 'status', '--porcelain=v1', '-uall' }) end

  local function status_map()
    local map = {}
    for _, line in ipairs(vim.split(status_text(), '\n', { plain = true })) do
      if line ~= '' then map[line:sub(4)] = line:sub(1, 2) end
    end
    return map
  end

  git({ 'init', '-q' })
  if opts.commit then
    git({ 'config', 'user.email', 'vv-git@example.invalid' })
    git({ 'config', 'user.name', 'vv-git test' })
    for rel, lines in pairs(opts.commit) do write(rel, lines) end
    git({ 'add', '.' })
    git({ 'commit', '-qm', 'initial' })
  end

  return {
    root = root,
    git = git,
    write = write,
    del = del,
    read = read,
    stat = stat,
    status_text = status_text,
    status_map = status_map,
    cleanup = function() vim.fn.delete(root, 'rf') end,
  }
end

function H.stub_confirm(auto_confirm)
  local original = package.loaded['vv-utils.confirm']
  local list = {}
  package.loaded['vv-utils.confirm'] = {
    open = function(opts)
      list[#list + 1] = opts
      if auto_confirm then vim.schedule(opts.on_confirm) end
      return { close = function() end }
    end,
  }
  return {
    list = list,
    latest = function() return list[#list] end,
    restore = function() package.loaded['vv-utils.confirm'] = original end,
  }
end

function H.open_panel(root)
  local Plugin = require('vv-git')
  local State = require('vv-git.state')
  Plugin.setup({ preview = false, keymap_toggle_panel = false, subrepo = { depth = 0 } })
  local ready, open_err
  assert(Plugin.open({
    root = root,
    on_ready = function() ready = true end,
    on_error = function(err) open_err = err end,
  }))
  assert(vim.wait(3000, function() return ready end), open_err or '打开仓库失败')
  local state = State.get()

  return {
    state = state,
    find_id = function(base, relpath)
      for lnum, id in pairs(state.panel.id_by_line) do
        if id.base == base and id.node and id.node.relpath == relpath then return id, lnum end
      end
    end,
    find_header = function(base)
      for _, id in pairs(state.panel.id_by_line) do
        if id.section_header and id.base == base then return id end
      end
    end,
    cursor_path = function()
      local id = state.panel.id_by_line[vim.api.nvim_win_get_cursor(state.panel.win)[1]]
      return id and id.node and id.node.relpath
    end,
    close = function() Plugin.close() end,
  }
end

function H.message_text(msg)
  local out = {}
  for _, line in ipairs(type(msg) == 'table' and msg or { msg }) do
    out[#out + 1] = type(line) == 'table' and line.text or tostring(line)
  end
  return table.concat(out, '\n')
end
]=]

local function with_helpers(fn)
  return function()
    child.lua(CHILD_HELPERS)
    child.lua_func(fn)
  end
end

T['单文件撤销非空、空及修改后的 intent-to-add 保留内容并保持显示预览与暂存能力'] = with_helpers(function()
  local r = H.new_repo({ commit = { ['tracked_staged_keep.ts'] = { 'base-1' } } })
  r.write('staged_keep.ts', { 'staged-new-content' })
  r.git({ 'add', '--', 'staged_keep.ts' })
  r.write('tracked_staged_keep.ts', { 'base-2' })
  r.git({ 'add', '--', 'tracked_staged_keep.ts' })

  r.write('ita_nonempty.ts', { 'export const a = 1', 'export const b = 2' })
  r.write('ita_empty.ts', {})
  r.write('ita_mod.ts', { 'version-1' })
  r.write('ita_stage.ts', { 'preview-and-stage' })
  r.git({ 'add', '-N', '--', 'ita_nonempty.ts', 'ita_empty.ts', 'ita_mod.ts', 'ita_stage.ts' })
  r.write('ita_mod.ts', { 'version-2', 'extra-line' })

  local confirm = H.stub_confirm(true)
  local Actions = require('vv-git.left.actions')
  local RightView = require('vv-git.right.view')
  local ui = H.open_panel(r.root)

  for _, name in ipairs({ 'ita_nonempty.ts', 'ita_empty.ts', 'ita_mod.ts', 'ita_stage.ts' }) do
    local id = assert(ui.find_id('unstaged', name), name .. ' 应显示在 Changes')
    assert(id.node.letter == 'A' and id.node.xy == ' A', name .. ' 应显示为 A')
  end

  -- 预览与正常暂存能力保持正常
  local stage_id = assert(ui.find_id('unstaged', 'ita_stage.ts'))
  RightView.show(ui.state, stage_id.node, 'unstaged', false, r.root)
  assert(vim.wait(3000, function()
    return ui.state.view and ui.state.view.path == 'ita_stage.ts' and vim.api.nvim_buf_is_valid(ui.state.view.b_buf)
  end, 10), 'intent-to-add 文件应可正常预览')
  assert(vim.deep_equal(vim.api.nvim_buf_get_lines(ui.state.view.b_buf, 0, -1, false), { 'preview-and-stage' }),
    '预览内容应与工作区一致')

  Actions.toggle_stage(ui.state, stage_id)
  assert(vim.wait(3000, function()
    return ui.find_id('staged', 'ita_stage.ts') ~= nil and ui.find_id('unstaged', 'ita_stage.ts') == nil
  end, 10), 'intent-to-add 应可正常暂存')
  assert(r.git({ 'show', ':0:ita_stage.ts' }) == 'preview-and-stage\n', '暂存内容应写入索引')

  -- 1. 非空 intent-to-add：保留内容、A → ?、光标停留原位
  local nonempty_id, nonempty_line = assert(ui.find_id('unstaged', 'ita_nonempty.ts'))
  vim.api.nvim_win_set_cursor(ui.state.panel.win, { nonempty_line, 0 })
  ui.state.cur_path, ui.state.cur_section = 'ita_nonempty.ts', 'unstaged'
  ui.state._action_hint = { section = 'unstaged', lnum = nonempty_line, next_path = 'ita_mod.ts' }

  Actions.discard(ui.state, nonempty_id)
  assert(vim.wait(3000, function()
    local cur = ui.find_id('unstaged', 'ita_nonempty.ts')
    return cur and cur.node.letter == '?' and cur.node.xy == '??'
  end, 10), '非空 intent-to-add 撤销后应刷新为 Changes ?')

  local c1 = confirm.latest()
  assert(c1.title == 'Remove intent-to-add?' and c1.confirm_label == 'Remove' and c1.severity == 'info',
    '非空 intent-to-add 确认框语义错误: ' .. vim.inspect(c1))
  assert(H.message_text(c1.message):find('Working tree files will not be changed.', 1, true)
    and not H.message_text(c1.message):lower():find('discard', 1, true),
    '确认文案不应误导为丢弃文件内容: ' .. H.message_text(c1.message))
  assert(vim.deep_equal(r.read('ita_nonempty.ts'), { 'export const a = 1', 'export const b = 2' }), '内容必须完整保留')
  assert(r.status_map()['ita_nonempty.ts'] == '??', 'Git 状态应恢复为 ??')
  assert(ui.cursor_path() == 'ita_nonempty.ts', '光标应停留在原文件')

  -- 2. 空 intent-to-add
  Actions.discard(ui.state, assert(ui.find_id('unstaged', 'ita_empty.ts')))
  assert(vim.wait(3000, function()
    local cur = ui.find_id('unstaged', 'ita_empty.ts')
    return cur and cur.node.letter == '?'
  end, 10), '空 intent-to-add 应恢复为 Changes ?')
  assert(assert(r.stat('ita_empty.ts')).size == 0 and r.status_map()['ita_empty.ts'] == '??', '空文件应保留且为 ??')

  -- 3. 登记后修改的 intent-to-add
  Actions.discard(ui.state, assert(ui.find_id('unstaged', 'ita_mod.ts')))
  assert(vim.wait(3000, function()
    local cur = ui.find_id('unstaged', 'ita_mod.ts')
    return cur and cur.node.letter == '?'
  end, 10), '修改后的 intent-to-add 应恢复为 Changes ?')
  assert(vim.deep_equal(r.read('ita_mod.ts'), { 'version-2', 'extra-line' }), '修改内容应完整保留')

  -- 4. 变为 ?? 后再次按 d 应按普通未跟踪文件删除
  Actions.discard(ui.state, assert(ui.find_id('unstaged', 'ita_nonempty.ts')))
  assert(vim.wait(3000, function() return ui.find_id('unstaged', 'ita_nonempty.ts') == nil end, 10),
    '再次丢弃应删除 untracked 文件')
  assert(confirm.latest().title == 'Discard changes?' and confirm.latest().severity == 'danger', 'untracked 丢弃应为 danger')
  assert(not r.stat('ita_nonempty.ts'), '文件应从磁盘删除')

  -- 5. 无关暂存内容保持不变
  local st = r.status_map()
  assert(st['staged_keep.ts'] == 'A ' and st['tracked_staged_keep.ts'] == 'M ' and st['ita_stage.ts'] == 'A ',
    '无关暂存状态不应受影响')
  assert(r.git({ 'show', ':0:staged_keep.ts' }) == 'staged-new-content\n', '无关暂存内容不应变化')

  ui.close()
  confirm.restore()
  r.cleanup()
end)

T['已删 intent-to-add 与已提交空或非空文件删除精确区分'] = with_helpers(function()
  local r = H.new_repo({
    commit = {
      ['tracked_del.ts'] = { 'committed-body' },
      ['tracked_empty_del.ts'] = {},
    },
  })
  r.write('staged_keep.ts', { 'keep-staged' })
  r.git({ 'add', '--', 'staged_keep.ts' })

  r.del('tracked_del.ts')
  r.del('tracked_empty_del.ts')
  r.write('ita_del.ts', { 'was-here' })
  r.git({ 'add', '-N', '--', 'ita_del.ts' })
  r.del('ita_del.ts')

  local confirm = H.stub_confirm(true)
  local Actions = require('vv-git.left.actions')
  local ui = H.open_panel(r.root)

  for _, name in ipairs({ 'tracked_del.ts', 'tracked_empty_del.ts', 'ita_del.ts' }) do
    local id = assert(ui.find_id('unstaged', name), name .. ' 应显示在 Changes')
    assert(id.node.letter == 'D' and id.node.xy == ' D', name .. ' 应为 D 状态')
  end

  -- 已删 intent-to-add：仅移除索引，不重建文件
  Actions.discard(ui.state, assert(ui.find_id('unstaged', 'ita_del.ts')))
  assert(vim.wait(3000, function() return ui.find_id('unstaged', 'ita_del.ts') == nil end, 10),
    '已删 intent-to-add 撤销后应消失')
  assert(confirm.latest().title == 'Remove intent-to-add?' and confirm.latest().severity == 'info',
    '已删 intent-to-add 应走撤销确认框')
  assert(not r.stat('ita_del.ts') and not r.status_text():find('ita_del.ts', 1, true),
    '已删 intent-to-add 不得重建且索引应清除')

  -- 已提交的空文件删除：仍恢复空文件
  Actions.discard(ui.state, assert(ui.find_id('unstaged', 'tracked_empty_del.ts')))
  assert(vim.wait(3000, function() return ui.find_id('unstaged', 'tracked_empty_del.ts') == nil end, 10),
    '已提交空文件删除应恢复')
  assert(confirm.latest().title == 'Discard changes?' and assert(r.stat('tracked_empty_del.ts')).size == 0,
    '已提交空文件删除必须按 tracked 恢复')

  -- 已提交非空文件删除：恢复原内容
  Actions.discard(ui.state, assert(ui.find_id('unstaged', 'tracked_del.ts')))
  assert(vim.wait(3000, function() return ui.find_id('unstaged', 'tracked_del.ts') == nil end, 10),
    '已提交非空文件删除应恢复')
  assert(vim.deep_equal(r.read('tracked_del.ts'), { 'committed-body' }), '应恢复提交内容')
  assert(r.status_text() == 'A  staged_keep.ts\n', '仅应保留无关暂存文件')

  ui.close()
  confirm.restore()
  r.cleanup()
end)

T['无 HEAD 提交的 unborn 仓库正确撤销存在与已删 intent-to-add'] = with_helpers(function()
  local r = H.new_repo()
  r.write('staged_u.ts', { 'unborn-staged' })
  r.git({ 'add', '--', 'staged_u.ts' })
  r.write('ita_u.ts', { 'unborn-ita-body' })
  r.write('ita_u_del.ts', { 'unborn-gone' })
  r.git({ 'add', '-N', '--', 'ita_u.ts', 'ita_u_del.ts' })
  r.del('ita_u_del.ts')

  local confirm = H.stub_confirm(true)
  local Actions = require('vv-git.left.actions')
  local ui = H.open_panel(r.root)

  Actions.discard(ui.state, assert(ui.find_id('unstaged', 'ita_u.ts')))
  assert(vim.wait(3000, function()
    local cur = ui.find_id('unstaged', 'ita_u.ts')
    return cur and cur.node.letter == '?'
  end, 10), 'unborn intent-to-add 应恢复为 ?')
  assert(vim.deep_equal(r.read('ita_u.ts'), { 'unborn-ita-body' }), '内容应保留')

  Actions.discard(ui.state, assert(ui.find_id('unstaged', 'ita_u_del.ts')))
  assert(vim.wait(3000, function() return ui.find_id('unstaged', 'ita_u_del.ts') == nil end, 10),
    'unborn 已删 intent-to-add 应消失')
  assert(not r.stat('ita_u_del.ts'), '已删文件不应重建')

  local st = r.status_map()
  assert(st['staged_u.ts'] == 'A ' and st['ita_u.ts'] == '??' and st['ita_u_del.ts'] == nil,
    'unborn 最终状态异常: ' .. vim.inspect(st))

  ui.close()
  confirm.restore()
  r.cleanup()
end)

T['DA 状态撤销 intent-to-add 保留原有暂存删除与工作区内容'] = with_helpers(function()
  local r = H.new_repo({
    commit = { ['da_same.ts'] = { 'orig-same' }, ['da_mod.ts'] = { 'orig-mod' } },
  })
  r.git({ 'rm', '--cached', '-q', '--', 'da_same.ts', 'da_mod.ts' })
  r.git({ 'add', '-N', '--', 'da_same.ts', 'da_mod.ts' })
  r.write('da_mod.ts', { 'edited-on-disk' })

  local confirm = H.stub_confirm(true)
  local Actions = require('vv-git.left.actions')
  local ui = H.open_panel(r.root)

  for _, name in ipairs({ 'da_same.ts', 'da_mod.ts' }) do
    assert(ui.find_id('staged', name).node.letter == 'D' and ui.find_id('unstaged', name).node.letter == 'A',
      name .. ' 应呈现 DA 状态')
    Actions.discard(ui.state, assert(ui.find_id('unstaged', name)))
    assert(vim.wait(3000, function()
      local cur = ui.find_id('unstaged', name)
      return cur and cur.node.letter == '?'
    end, 10), name .. ' 撤销登记后应在 Changes 变为 ?')
  end

  local out = r.status_text()
  assert(out:find('D  da_same.ts\n', 1, true) and out:find('?? da_same.ts\n', 1, true), 'da_same.ts 应保留 D 与 ??: ' .. out)
  assert(out:find('D  da_mod.ts\n', 1, true) and out:find('?? da_mod.ts\n', 1, true), 'da_mod.ts 应保留 D 与 ??: ' .. out)
  assert(ui.find_id('staged', 'da_same.ts') and ui.find_id('staged', 'da_mod.ts'), 'Staged Changes 中的 D 节点应保留')
  assert(vim.deep_equal(r.read('da_same.ts'), { 'orig-same' }) and vim.deep_equal(r.read('da_mod.ts'), { 'edited-on-disk' }),
    '工作区内容必须保留')

  ui.close()
  confirm.restore()
  r.cleanup()
end)

T['含通配符的特殊文件名不会误伤其他文件的暂存区与工作区'] = with_helpers(function()
  local r = H.new_repo({ commit = { ['a.ts'] = { 'a-base' } } })
  r.write('a.ts', { 'a-staged' })
  r.git({ 'add', '--', 'a.ts' })
  r.write('a.ts', { 'a-worktree' })
  r.write('b.ts', { 'b-staged' })
  r.git({ 'add', '--', 'b.ts' })
  r.write('[a].ts', { 'bracket-body' })
  r.write('*.ts', { 'star-body' })
  r.git({ 'add', '-N', '--', '[a].ts', '*.ts' })

  local confirm = H.stub_confirm(true)
  local Actions = require('vv-git.left.actions')
  local ui = H.open_panel(r.root)

  for _, name in ipairs({ '[a].ts', '*.ts' }) do
    Actions.discard(ui.state, assert(ui.find_id('unstaged', name)))
    assert(vim.wait(3000, function()
      local cur = ui.find_id('unstaged', name)
      return cur and cur.node.letter == '?'
    end, 10), name .. ' 应恢复为 Changes ?')
  end

  local st = r.status_map()
  assert(st['a.ts'] == 'MM' and st['b.ts'] == 'A ' and st['[a].ts'] == '??' and st['*.ts'] == '??',
    '通配符文件名不得污染其他文件状态: ' .. vim.inspect(st))
  assert(r.git({ 'show', ':0:a.ts' }) == 'a-staged\n' and vim.deep_equal(r.read('a.ts'), { 'a-worktree' }),
    'a.ts 暂存与工作区内容必须毫发无损')

  -- stage 共享入口同样不得通过 [a].ts 误暂存 a.ts
  local bracket_id = assert(ui.find_id('unstaged', '[a].ts'))
  Actions.toggle_stage(ui.state, bracket_id)
  assert(vim.wait(3000, function() return ui.find_id('staged', '[a].ts') ~= nil end, 10), '[a].ts 应可正常暂存')
  assert(r.git({ 'show', ':0:a.ts' }) == 'a-staged\n', '暂存 [a].ts 不得把 a.ts 的工作区修改写入暂存区')

  ui.close()
  confirm.restore()
  r.cleanup()
end)

T['确认期间状态或工作区文件变化时中止破坏性操作，仅撤销登记仍保留最新内容'] = with_helpers(function()
  local r = H.new_repo({
    commit = { ['mod_stage.ts'] = { 'base' }, ['mod_edit.ts'] = { 'base' } },
  })
  r.write('ita_stage.ts', { 'ita-v1' })
  r.write('ita_edit.ts', { 'ita-e1' })
  r.git({ 'add', '-N', '--', 'ita_stage.ts', 'ita_edit.ts' })
  r.write('draft_stage.ts', { 'draft-s1' })
  r.write('draft_edit.ts', { 'draft-e1' })
  r.write('mod_stage.ts', { 'mod-s1' })
  r.write('mod_edit.ts', { 'mod-e1' })

  local confirm = H.stub_confirm(false)
  local notices = {}
  local original_notify = vim.notify
  vim.notify = function(msg, level) notices[#notices + 1] = { msg = tostring(msg), level = level } end

  local Actions = require('vv-git.left.actions')
  local Loader = require('vv-git.loader')
  local Git = require('vv-git.git')
  local ui = H.open_panel(r.root)

  local function assert_aborted_on_confirm(relpath)
    local before = #notices
    confirm.latest().on_confirm()
    assert(vim.wait(3000, function() return #notices > before end, 10), relpath .. ' 变更后确认应中止并告警')
    assert(notices[#notices].level == vim.log.levels.WARN and notices[#notices].msg:find(relpath, 1, true),
      '应以 WARN 提示 ' .. relpath .. ' 已变更，实际 ' .. vim.inspect(notices[#notices]))
  end

  -- 1. ITA → AM（其他 Agent 暂存并继续修改，即使面板已刷新也不得撤销新暂存）
  Actions.discard(ui.state, assert(ui.find_id('unstaged', 'ita_stage.ts')))
  r.git({ 'add', '--', 'ita_stage.ts' })
  r.write('ita_stage.ts', { 'ita-v2-after-stage' })
  local refreshed = false
  Loader.reload_index(ui.state, function() refreshed = true end)
  assert(vim.wait(3000, function() return refreshed end, 10), '确认期间刷新应完成')
  assert_aborted_on_confirm('ita_stage.ts')
  assert(r.status_map()['ita_stage.ts'] == 'AM' and r.git({ 'show', ':0:ita_stage.ts' }) == 'ita-v1\n',
    '新暂存的 ita_stage.ts 不得被撤销')

  -- 2. untracked ?? → A （其他 Agent 暂存了未跟踪文件，不得删除）
  Actions.discard(ui.state, assert(ui.find_id('unstaged', 'draft_stage.ts')))
  r.git({ 'add', '--', 'draft_stage.ts' })
  assert_aborted_on_confirm('draft_stage.ts')
  assert(r.stat('draft_stage.ts') and r.status_map()['draft_stage.ts'] == 'A ', '已暂存的 draft_stage.ts 不得被删除')

  -- 3. untracked ?? → ??（状态码不变但其他 Agent 写入了新内容，不得永久删除）
  Actions.discard(ui.state, assert(ui.find_id('unstaged', 'draft_edit.ts')))
  r.write('draft_edit.ts', { 'draft-e2-from-other-agent' })
  assert_aborted_on_confirm('draft_edit.ts')
  assert(vim.deep_equal(r.read('draft_edit.ts'), { 'draft-e2-from-other-agent' }),
    '确认期间被改写的 untracked 文件不得被删除')

  -- 4. tracked  M → MM（其他 Agent 暂存并继续修改）
  Actions.discard(ui.state, assert(ui.find_id('unstaged', 'mod_stage.ts')))
  r.git({ 'add', '--', 'mod_stage.ts' })
  r.write('mod_stage.ts', { 'mod-s2' })
  assert_aborted_on_confirm('mod_stage.ts')
  assert(r.status_map()['mod_stage.ts'] == 'MM' and vim.deep_equal(r.read('mod_stage.ts'), { 'mod-s2' }),
    'mod_stage.ts 不得被回退')

  -- 5. tracked  M →  M（状态码不变但其他 Agent 继续修改了文件，不得覆盖）
  Actions.discard(ui.state, assert(ui.find_id('unstaged', 'mod_edit.ts')))
  r.write('mod_edit.ts', { 'mod-e2-from-other-agent' })
  assert_aborted_on_confirm('mod_edit.ts')
  assert(vim.deep_equal(r.read('mod_edit.ts'), { 'mod-e2-from-other-agent' }),
    '确认期间被改写的 tracked 文件不得被覆盖')

  -- 6. intent-to-add  A →  A（仅工作区内容变化：撤销登记不触碰工作区，应放行并保留最新内容）
  Actions.discard(ui.state, assert(ui.find_id('unstaged', 'ita_edit.ts')))
  r.write('ita_edit.ts', { 'ita-e2-latest' })
  confirm.latest().on_confirm()
  assert(vim.wait(3000, function()
    local cur = ui.find_id('unstaged', 'ita_edit.ts')
    return cur and cur.node.letter == '?'
  end, 10), '仅撤销登记时工作区编辑不应误拦，应正常恢复为 ?')
  assert(vim.deep_equal(r.read('ita_edit.ts'), { 'ita-e2-latest' }), '应保留最新工作区内容')

  -- 7. 写队列内第二道防线：直接调用 remove_intent_to_add 对非 ITA 路径必须拒绝
  local done, ok, err = false, nil, nil
  Git.remove_intent_to_add(r.root, { 'ita_stage.ts' }, function(v_ok, v_err) done, ok, err = true, v_ok, v_err end)
  assert(vim.wait(3000, function() return done end, 10), '回调应完成')
  assert(ok == false and tostring(err):find('ita_stage.ts', 1, true), '写队列内发现已非 ITA 应拒绝执行')

  ui.close()
  vim.notify = original_notify
  confirm.restore()
  r.cleanup()
end)

T['ls-files --debug 格式异常、空输出或漏记录时均 fail-closed 拒绝丢弃'] = with_helpers(function()
  local r = H.new_repo({ commit = { ['base.ts'] = { 'base' } } })
  r.write('new.ts', { 'precious-content' })
  r.write('gone.ts', { 'deleted-ita' })
  r.git({ 'add', '-N', '--', 'new.ts', 'gone.ts' })
  r.del('gone.ts')

  local confirm = H.stub_confirm(false)
  local notices = {}
  local original_notify = vim.notify
  vim.notify = function(msg, level) notices[#notices + 1] = { msg = tostring(msg), level = level } end

  -- 故障模式：'corrupt'（篡改 flags:）、'empty'（返回空 stdout）、'drop_new'（漏掉 new.ts）、nil（正常）
  local fault_mode = 'corrupt'
  local original_system = vim.system
  vim.system = function(cmd, opts, cb)
    local is_ls = type(cmd) == 'table' and vim.tbl_contains(cmd, 'ls-files')
    if is_ls and fault_mode and type(cb) == 'function' then
      return original_system(cmd, opts, function(res)
        local copy = vim.tbl_extend('force', {}, res)
        if type(copy.stdout) == 'string' then
          if fault_mode == 'corrupt' then
            copy.stdout = copy.stdout:gsub('flags: ', 'flags : ')
          elseif fault_mode == 'empty' then
            copy.stdout = ''
          elseif fault_mode == 'drop_new' then
            -- 仅保留 gone.ts 记录，漏掉 new.ts
            local replaced
            copy.stdout, replaced = copy.stdout:gsub('new%.ts%z  ctime:.-flags: %x+\r?\n', '')
            assert(replaced == 1, '故障注入应精准剔除 new.ts 记录')
          end
        end
        cb(copy)
      end)
    end
    return original_system(cmd, opts, cb)
  end

  local Actions = require('vv-git.left.actions')
  local Loader = require('vv-git.loader')
  local ui = H.open_panel(r.root)

  local function reload_sync()
    local done = false
    Loader.reload_index(ui.state, function() done = true end)
    assert(vim.wait(3000, function() return done end, 10), '刷新超时')
  end

  -- 依次验证三种故障：corrupt、empty、drop_new 均不得打开确认框或清空文件
  local expected_err = {
    corrupt = 'missing flags',
    empty = 'incomplete',
    drop_new = 'missing new.ts',
  }
  for _, mode in ipairs({ 'corrupt', 'empty', 'drop_new' }) do
    fault_mode = mode
    reload_sync()
    assert(ui.state.index.intent_to_add == nil
      and tostring(ui.state.index.intent_to_add_error):find(expected_err[mode], 1, true),
      mode .. ' 下必须记录对应失败原因，实际 ' .. tostring(ui.state.index.intent_to_add_error))
    local confirms_before = #confirm.list
    Actions.discard(ui.state, assert(ui.find_id('unstaged', 'new.ts')))
    Actions.discard(ui.state, assert(ui.find_id('unstaged', 'gone.ts')))
    assert(#confirm.list == confirms_before, mode .. ' 下不得弹出丢弃确认框')
    assert(notices[#notices].level == vim.log.levels.ERROR, mode .. ' 拒绝应报 ERROR')
    assert(vim.deep_equal(r.read('new.ts'), { 'precious-content' }), mode .. ' 下 new.ts 内容必须完好')
    assert(not r.stat('gone.ts'), mode .. ' 下 gone.ts 不得重建')
  end

  -- 初始正常弹窗、确认前注入 empty 故障：复核同样 fail-closed 拒绝
  fault_mode = nil
  reload_sync()
  Actions.discard(ui.state, assert(ui.find_id('unstaged', 'new.ts')))
  assert(confirm.latest().title == 'Remove intent-to-add?', '正常时应弹出确认框')

  fault_mode = 'empty'
  local notices_before = #notices
  confirm.latest().on_confirm()
  assert(vim.wait(3000, function() return #notices > notices_before end, 10), '确认复核空输出应报错中止')
  assert(notices[#notices].level == vim.log.levels.ERROR, '确认复核失败应报 ERROR')
  assert(vim.deep_equal(r.read('new.ts'), { 'precious-content' }) and r.status_map()['new.ts'] == ' A',
    '确认复核失败不得清空文件或改动索引')

  vim.system = original_system
  ui.close()
  vim.notify = original_notify
  confirm.restore()
  r.cleanup()
end)

T['跨 Staged 与 Changes 同时多选同一文件（MM、AM、DA）按最新状态完成而不自触发竞态'] = with_helpers(function()
  local r = H.new_repo({
    commit = {
      ['both_mm.ts'] = { 'mm-base' },
      ['both_da.ts'] = { 'da-base' },
      ['both_da_mod.ts'] = { 'da-mod-base' },
    },
  })
  -- MM：暂存区与工作区都有不同修改
  r.write('both_mm.ts', { 'mm-staged' })
  r.git({ 'add', '--', 'both_mm.ts' })
  r.write('both_mm.ts', { 'mm-worktree' })
  -- AM：暂存新文件后又修改工作区
  r.write('both_am.ts', { 'am-staged' })
  r.git({ 'add', '--', 'both_am.ts' })
  r.write('both_am.ts', { 'am-worktree' })
  -- DA（未改磁盘内容）：unstage 后直接恢复干净，无需多余确认
  -- DA（已改磁盘内容）：unstage 后变为  M，确认后还原到 HEAD
  r.git({ 'rm', '--cached', '-q', '--', 'both_da.ts', 'both_da_mod.ts' })
  r.git({ 'add', '-N', '--', 'both_da.ts', 'both_da_mod.ts' })
  r.write('both_da_mod.ts', { 'da-mod-dirty' })

  local confirm = H.stub_confirm(true)
  local notices = {}
  local original_notify = vim.notify
  vim.notify = function(msg, level) notices[#notices + 1] = { msg = tostring(msg), level = level } end

  local Actions = require('vv-git.left.actions')
  local ui = H.open_panel(r.root)

  -- 1. MM 跨分组多选：先 unstage 成  M，再按最新状态确认并恢复到 HEAD，不得自触发竞态告警
  Actions.discard_selection(ui.state, {
    { root = r.root, base = 'staged', relpath = 'both_mm.ts' },
    { root = r.root, base = 'unstaged', relpath = 'both_mm.ts' },
  })
  assert(vim.wait(3000, function()
    return ui.find_id('staged', 'both_mm.ts') == nil and ui.find_id('unstaged', 'both_mm.ts') == nil
  end, 10), 'MM 跨分组多选丢弃后应彻底还原并移出面板')
  assert(vim.deep_equal(r.read('both_mm.ts'), { 'mm-base' }), 'both_mm.ts 应还原为 HEAD 内容')
  assert(#notices == 0, 'MM 跨分组多选不应自触发竞态或错误提示，实际 ' .. vim.inspect(notices))

  -- 2. AM 跨分组多选：先 unstage 成 ??，确认框应正确按 untracked(danger) 提示并删除文件
  Actions.discard_selection(ui.state, {
    { root = r.root, base = 'staged', relpath = 'both_am.ts' },
    { root = r.root, base = 'unstaged', relpath = 'both_am.ts' },
  })
  assert(vim.wait(3000, function()
    return ui.find_id('staged', 'both_am.ts') == nil and ui.find_id('unstaged', 'both_am.ts') == nil
  end, 10), 'AM 跨分组多选丢弃后应删除并移出面板')
  assert(confirm.latest().severity == 'danger', 'AM unstage 后变为 untracked，确认框应升级为 danger')
  assert(not r.stat('both_am.ts'), 'both_am.ts 应被彻底删除')
  assert(#notices == 0, 'AM 跨分组多选不应触发异常提示')

  -- 3. DA 跨分组多选（磁盘与 HEAD 一致）：unstage 后已干净，不再弹多余丢弃确认框
  local confirms_before_da = #confirm.list
  Actions.discard_selection(ui.state, {
    { root = r.root, base = 'staged', relpath = 'both_da.ts' },
    { root = r.root, base = 'unstaged', relpath = 'both_da.ts' },
  })
  assert(vim.wait(3000, function()
    return ui.find_id('staged', 'both_da.ts') == nil and ui.find_id('unstaged', 'both_da.ts') == nil
  end, 10), 'DA 跨分组多选后应恢复干净并移出面板')
  assert(#confirm.list == confirms_before_da, 'DA unstage 后已无剩余改动，不应弹出空确认框')
  assert(vim.deep_equal(r.read('both_da.ts'), { 'da-base' }), 'both_da.ts 内容应保持原样')

  -- 4. DA 跨分组多选（磁盘相对 HEAD 已改写）：unstage 后变为  M，确认后还原为 HEAD
  Actions.discard_selection(ui.state, {
    { root = r.root, base = 'staged', relpath = 'both_da_mod.ts' },
    { root = r.root, base = 'unstaged', relpath = 'both_da_mod.ts' },
  })
  assert(vim.wait(3000, function()
    return ui.find_id('staged', 'both_da_mod.ts') == nil and ui.find_id('unstaged', 'both_da_mod.ts') == nil
  end, 10), '已改写 DA 跨分组多选丢弃后应还原并移出面板')
  assert(confirm.latest().title == 'Discard selected changes?' and confirm.latest().severity == 'warn',
    '已改写 DA unstage 后变为 tracked 修改，确认框应为 warn')
  assert(vim.deep_equal(r.read('both_da_mod.ts'), { 'da-mod-base' }), 'both_da_mod.ts 应还原为 HEAD 内容')
  assert(#notices == 0, 'DA 跨分组多选不应触发竞态或错误提示')

  ui.close()
  vim.notify = original_notify
  confirm.restore()
  r.cleanup()
end)

T['目录、多选与整组 Changes 混合状态批量操作正确分流且保留无关暂存'] = with_helpers(function()
  local r = H.new_repo({
    commit = {
      ['dir/tracked_mod.ts'] = { 'dir-tracked-orig' },
      ['dir/tracked_del.ts'] = { 'dir-tracked-del-orig' },
      ['sel_tracked.ts'] = { 'sel-tracked-orig' },
      ['sec_tracked.ts'] = { 'sec-tracked-orig' },
      ['staged_mod_keep.ts'] = { 'staged-mod-base' },
    },
  })

  r.write('staged_keep.ts', { 'staged-keep-body' })
  r.write('staged_mod_keep.ts', { 'staged-mod-next' })
  r.git({ 'add', '--', 'staged_keep.ts', 'staged_mod_keep.ts' })

  -- 目录 dir/ 含全量混合状态（空 ITA + 已删 ITA 会触发 Git 工作区 ` R` 重命名配对）
  r.write('dir/ita_live.ts', { 'dir-ita-live' })
  r.write('dir/ita_mod.ts', { 'dir-ita-mod-v1' })
  r.write('dir/ita_empty.ts', {})
  r.write('dir/ita_del.ts', { 'dir-ita-del' })
  r.git({ 'add', '-N', '--', 'dir/ita_live.ts', 'dir/ita_mod.ts', 'dir/ita_empty.ts', 'dir/ita_del.ts' })
  r.write('dir/ita_mod.ts', { 'dir-ita-mod-v2' })
  r.del('dir/ita_del.ts')
  r.write('dir/tracked_mod.ts', { 'dir-tracked-dirty' })
  r.del('dir/tracked_del.ts')
  r.write('dir/untracked.ts', { 'dir-untracked' })

  r.write('outside_ita.ts', { 'outside-ita-body' })
  r.write('sel_ita.ts', { 'sel-ita-body' })
  r.write('sel_ita_del.ts', { 'sel-ita-del-body' })
  r.write('pure_ita_1.ts', { 'pure-ita-1' })
  r.write('pure_ita_2.ts', { 'pure-ita-2' })
  r.git({ 'add', '-N', '--', 'outside_ita.ts', 'sel_ita.ts', 'sel_ita_del.ts', 'pure_ita_1.ts', 'pure_ita_2.ts' })
  r.del('sel_ita_del.ts')

  r.write('sel_staged.ts', { 'sel-staged-body' })
  r.write('staged_new_mod.ts', { 'staged-new-v1' })
  r.write('staged_new_del.ts', { 'staged-new-del-body' })
  r.git({ 'add', '--', 'sel_staged.ts', 'staged_new_mod.ts', 'staged_new_del.ts' })
  r.write('staged_new_mod.ts', { 'staged-new-v2' })
  r.del('staged_new_del.ts')

  r.write('sel_tracked.ts', { 'sel-tracked-dirty' })
  r.write('sel_untracked.ts', { 'sel-untracked-body' })
  r.write('sec_tracked.ts', { 'sec-tracked-dirty' })
  r.write('sec_untracked.ts', { 'sec-untracked-body' })

  local confirm = H.stub_confirm(true)
  local Actions = require('vv-git.left.actions')
  local ui = H.open_panel(r.root)

  -- A. 目录混合 discard
  Actions.discard(ui.state, assert(ui.find_id('unstaged', 'dir')))
  assert(vim.wait(5000, function()
    local live, empty = ui.find_id('unstaged', 'dir/ita_live.ts'), ui.find_id('unstaged', 'dir/ita_empty.ts')
    return live and live.node.letter == '?' and empty and empty.node.letter == '?'
        and ui.find_id('unstaged', 'dir/tracked_mod.ts') == nil
        and ui.find_id('unstaged', 'dir/tracked_del.ts') == nil
        and ui.find_id('unstaged', 'dir/untracked.ts') == nil
        and ui.find_id('unstaged', 'dir/ita_del.ts') == nil
  end, 10), 'dir 目录混合操作后应刷新全部子项')

  local c_dir_msg = H.message_text(confirm.latest().message)
  assert(confirm.latest().severity == 'danger' and c_dir_msg:find('only be removed from the index', 1, true),
    '目录混合确认文案应说明 intent-to-add 仅移除索引: ' .. c_dir_msg)
  assert(vim.deep_equal(r.read('dir/ita_live.ts'), { 'dir-ita-live' })
    and vim.deep_equal(r.read('dir/ita_mod.ts'), { 'dir-ita-mod-v2' })
    and assert(r.stat('dir/ita_empty.ts')).size == 0
    and not r.stat('dir/ita_del.ts')
    and vim.deep_equal(r.read('dir/tracked_mod.ts'), { 'dir-tracked-orig' })
    and vim.deep_equal(r.read('dir/tracked_del.ts'), { 'dir-tracked-del-orig' })
    and not r.stat('dir/untracked.ts'), 'dir 下各类文件实际结果不符预期')
  assert(r.status_map()['outside_ita.ts'] == ' A', '目录外 intent-to-add 不应受影响')

  -- B. 纯 intent-to-add 多选
  Actions.discard_selection(ui.state, {
    { root = r.root, base = 'unstaged', relpath = 'pure_ita_1.ts' },
    { root = r.root, base = 'unstaged', relpath = 'pure_ita_2.ts' },
  })
  assert(vim.wait(5000, function()
    local p1, p2 = ui.find_id('unstaged', 'pure_ita_1.ts'), ui.find_id('unstaged', 'pure_ita_2.ts')
    return p1 and p1.node.letter == '?' and p2 and p2.node.letter == '?'
  end, 10), '纯 intent-to-add 多选应恢复为 Changes ?')
  assert(confirm.latest().title == 'Remove intent-to-add?' and confirm.latest().severity == 'info',
    '纯 intent-to-add 多选应为 info 确认框')

  -- C. 混合多选（staged + tracked + untracked + 存在/已删 ITA）
  Actions.discard_selection(ui.state, {
    { root = r.root, base = 'staged', relpath = 'sel_staged.ts' },
    { root = r.root, base = 'unstaged', relpath = 'sel_ita.ts' },
    { root = r.root, base = 'unstaged', relpath = 'sel_ita_del.ts' },
    { root = r.root, base = 'unstaged', relpath = 'sel_tracked.ts' },
    { root = r.root, base = 'unstaged', relpath = 'sel_untracked.ts' },
  })
  assert(vim.wait(5000, function()
    local sel_ita, sel_staged = ui.find_id('unstaged', 'sel_ita.ts'), ui.find_id('unstaged', 'sel_staged.ts')
    return sel_ita and sel_ita.node.letter == '?' and sel_staged and sel_staged.node.letter == '?'
        and ui.find_id('staged', 'sel_staged.ts') == nil
        and ui.find_id('unstaged', 'sel_ita_del.ts') == nil
        and ui.find_id('unstaged', 'sel_tracked.ts') == nil
        and ui.find_id('unstaged', 'sel_untracked.ts') == nil
  end, 10), '混合多选操作完成后应刷新面板')
  assert(vim.deep_equal(r.read('sel_ita.ts'), { 'sel-ita-body' })
    and vim.deep_equal(r.read('sel_staged.ts'), { 'sel-staged-body' })
    and not r.stat('sel_ita_del.ts')
    and vim.deep_equal(r.read('sel_tracked.ts'), { 'sel-tracked-orig' })
    and not r.stat('sel_untracked.ts'), '混合多选磁盘结果不符预期')

  -- D. 整组 Changes 丢弃（含 AM / AD 普通暂存新文件 + 剩余 ITA）
  Actions.discard(ui.state, assert(ui.find_header('unstaged')))
  assert(vim.wait(5000, function()
    local out_ita = ui.find_id('unstaged', 'outside_ita.ts')
    return out_ita and out_ita.node.letter == '?'
        and ui.find_id('unstaged', 'sec_tracked.ts') == nil
        and ui.find_id('unstaged', 'sec_untracked.ts') == nil
        and ui.find_id('unstaged', 'staged_new_mod.ts') == nil
        and ui.find_id('unstaged', 'staged_new_del.ts') == nil
  end, 10), '整组 Changes 操作完成后应仅保留恢复为 ? 的 outside_ita.ts')

  assert(vim.deep_equal(r.read('outside_ita.ts'), { 'outside-ita-body' })
    and vim.deep_equal(r.read('sec_tracked.ts'), { 'sec-tracked-orig' })
    and not r.stat('sec_untracked.ts')
    and vim.deep_equal(r.read('staged_new_mod.ts'), { 'staged-new-v1' })
    and vim.deep_equal(r.read('staged_new_del.ts'), { 'staged-new-del-body' }), '整组 Changes 磁盘结果不符预期')

  local st_final = r.status_map()
  assert(st_final['outside_ita.ts'] == '??'
    and st_final['staged_keep.ts'] == 'A '
    and st_final['staged_mod_keep.ts'] == 'M '
    and st_final['staged_new_mod.ts'] == 'A '
    and st_final['staged_new_del.ts'] == 'A ', '原有暂存与 AM/AD 暂存侧应保持完整')

  ui.close()
  confirm.restore()
  r.cleanup()
end)

T['批量 intent-to-add 识别与撤销复用单次批量 Git 调用且支持取消'] = with_helpers(function()
  local r = H.new_repo({ commit = { ['base.ts'] = { 'init' } } })
  r.write('base.ts', { 'changed' })
  r.write('u.ts', { 'untracked' })

  local ls_files_calls = 0
  local original_system = vim.system
  vim.system = function(cmd, opts, cb)
    if type(cmd) == 'table' and vim.tbl_contains(cmd, 'ls-files') then
      ls_files_calls = ls_files_calls + 1
    end
    return original_system(cmd, opts, cb)
  end

  local Git = require('vv-git.git')
  local idx1
  Git.index(r.root, function(idx) idx1 = idx end)
  assert(vim.wait(3000, function() return idx1 ~= nil end, 10), 'Git.index 应完成')
  assert(ls_files_calls == 0 and next(idx1.intent_to_add) == nil, '无候选路径时不应额外起 ls-files 进程')

  for _, name in ipairs({ 'a.ts', 'b.ts', 'c.ts' }) do r.write(name, { name }) end
  r.git({ 'add', '-N', '--', 'a.ts', 'b.ts', 'c.ts' })
  local idx2
  Git.index(r.root, function(idx) idx2 = idx end)
  assert(vim.wait(3000, function() return idx2 ~= nil end, 10), '含多个 ITA 的 Git.index 应完成')
  assert(ls_files_calls == 1, '3 个 intent-to-add 应合并为单次 ls-files 批量查询')
  for _, name in ipairs({ 'a.ts', 'b.ts', 'c.ts' }) do
    assert(idx2.intent_to_add[r.root .. '/' .. name] == true, name .. ' 应识别为 intent-to-add')
  end

  local confirm = H.stub_confirm(true)
  local State = require('vv-git.state')
  local Tree = require('vv-git.tree')
  local Loader = require('vv-git.loader')
  local Actions = require('vv-git.left.actions')

  local original_remove, original_discard, original_reload = Git.remove_intent_to_add, Git.discard, Loader.reload_index
  local remove_batches, discard_calls, reloaded = {}, 0, false
  Git.remove_intent_to_add = function(root, paths, cb, opts)
    remove_batches[#remove_batches + 1] = {
      paths = vim.deepcopy(paths),
      has_guard = type(opts and opts.is_current) == 'function',
    }
    return original_remove(root, paths, cb, opts)
  end
  Git.discard = function(...) discard_calls = discard_calls + 1; return original_discard(...) end
  Loader.reload_index = function() reloaded = true end

  State.clear()
  local state = State.create()
  state.git_root = r.root
  state.index = { status_map = idx2.status_map, rename_map = idx2.rename_map, intent_to_add = idx2.intent_to_add }
  state.tree = Tree.build(idx2.status_map, r.root)

  Actions.discard_selection(state, {
    { root = r.root, base = 'unstaged', relpath = 'a.ts' },
    { root = r.root, base = 'unstaged', relpath = 'b.ts' },
    { root = r.root, base = 'unstaged', relpath = 'c.ts' },
  })
  assert(vim.wait(3000, function() return reloaded end, 10), '批量撤销应完成并刷新')
  assert(#remove_batches == 1 and remove_batches[1].has_guard and discard_calls == 0,
    '多个 intent-to-add 应合并为单次带守卫的批量移除，且不调用 Git.discard')
  table.sort(remove_batches[1].paths)
  assert(vim.deep_equal(remove_batches[1].paths, { 'a.ts', 'b.ts', 'c.ts' }), '单次批量应包含全部目标')

  -- 在 ls-files 阶段取消 Git.index
  r.git({ 'add', '-N', '--', 'a.ts' })
  local cancelled_cb_called, ls_files_killed = false, false
  local cancel_fn
  vim.system = function(cmd, opts, cb)
    if type(cmd) == 'table' and vim.tbl_contains(cmd, 'ls-files') then
      vim.schedule(function() cancel_fn() end)
      return { kill = function() ls_files_killed = true end }
    end
    return original_system(cmd, opts, cb)
  end
  cancel_fn = Git.index(r.root, function() cancelled_cb_called = true end)
  assert(vim.wait(1000, function() return ls_files_killed end, 10), '取消进行中的 ls-files 应触发 kill')
  vim.wait(100, function() return false end, 10)
  assert(not cancelled_cb_called, '取消后不得交付回调')

  vim.system = original_system
  Git.remove_intent_to_add, Git.discard, Loader.reload_index = original_remove, original_discard, original_reload
  confirm.restore()
  State.clear()
  r.cleanup()
end)

return T
