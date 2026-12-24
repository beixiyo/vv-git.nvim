local T, child = dofile('tests/helpers.lua').new_set()

local make_png_code = [=[
  local bit = require('bit')
  local function u32be(n)
    return string.char(
      bit.band(bit.rshift(n, 24), 0xFF),
      bit.band(bit.rshift(n, 16), 0xFF),
      bit.band(bit.rshift(n, 8), 0xFF),
      bit.band(n, 0xFF)
    )
  end
  function write_fake_png(target_path, width, height, pad_bytes)
    local header = '\137PNG\r\n\26\n'
      .. u32be(13) .. 'IHDR'
      .. u32be(width) .. u32be(height)
      .. '\8\6\0\0\0'
      .. '\31\21\196\137'
    local body = string.rep('A', pad_bytes or 32)
    local tail = '\0\0\0\0IEND\174B`\130'
    local fh = assert(io.open(target_path, 'wb'))
    fh:write(header .. body .. tail)
    fh:close()
  end

  function git_exec(repo, args)
    local cmd = vim.list_extend({ 'git', '-C', repo }, args)
    local res = vim.system(cmd, { text = true }):wait()
    assert(res.code == 0, 'git 命令失败：' .. table.concat(cmd, ' ') .. '\n' .. (res.stderr or ''))
  end
]=]

T['修改图片宽屏双栏并排渲染新旧版本且不开文本 diff，切窄屏降级单栏并释放旧显存'] = function()
  child.lua(make_png_code)
  child.lua_func(function()
    vim.o.columns = 140
    vim.o.lines = 36

    local sent = {}
    local UtilImage = require('vv-utils.image')
    UtilImage.terminal._configure_for_test({
      cap = { supported = true, tmux = true, remote = false },
      cell_size = { width = 10, height = 20 },
      send = function(seq) sent[#sent + 1] = seq end,
    })

    local repo = vim.env.VV_TEST_TMP .. '/repo'
    vim.fn.mkdir(repo .. '/assets', 'p')
    git_exec(repo, { 'init' })
    git_exec(repo, { 'config', 'user.email', 'test@example.com' })
    git_exec(repo, { 'config', 'user.name', 'Test' })

    write_fake_png(repo .. '/assets/logo.png', 100, 60)
    git_exec(repo, { 'add', 'assets/logo.png' })
    git_exec(repo, { 'commit', '-m', 'add initial logo' })

    -- 工作区修改为 200×80 新图
    write_fake_png(repo .. '/assets/logo.png', 200, 80)

    require('vv-git').setup({})
    local RightView = require('vv-git.right.view')

    vim.cmd('tabnew')
    local state = {
      tabpage = vim.api.nvim_get_current_tabpage(),
      git_root = repo,
      panel = { main_win = vim.api.nvim_get_current_win() },
    }
    local node = { is_dir = false, relpath = 'assets/logo.png', xy = ' M' }
    RightView.show(state, node, 'unstaged', false, repo)

    local placeholder = vim.fn.nr2char(0x10EEEE)
    assert(vim.wait(3000, function()
      local v = state.view
      if not (v and v.mode == 'diff2' and v.a_buf and v.b_buf) then return false end
      local a_text = table.concat(vim.api.nvim_buf_get_lines(v.a_buf, 0, -1, false), '\n')
      local b_text = table.concat(vim.api.nvim_buf_get_lines(v.b_buf, 0, -1, false), '\n')
      return a_text:find(placeholder, 1, true) ~= nil and b_text:find(placeholder, 1, true) ~= nil
    end), '双栏新旧图片未在预期时间内完成提取与占位渲染')

    local v = state.view
    assert(not v.intrinsic_single, '修改态图片不得标记为固有单栏，以便跟随宽窄屏重排')
    assert(not vim.wo[v.a_win].diff and not vim.wo[v.b_win].diff, '图片双栏对比必须关闭文本 diffthis')

    local a_text = table.concat(vim.api.nvim_buf_get_lines(v.a_buf, 0, -1, false), '\n')
    local b_text = table.concat(vim.api.nvim_buf_get_lines(v.b_buf, 0, -1, false), '\n')
    assert(a_text:find('Before (index)', 1, true) and a_text:find('Dimensions: 100 × 60', 1, true),
      '左栏必须显示暂存区旧图尺寸信息：\n' .. a_text)
    assert(b_text:find('After (worktree)', 1, true) and b_text:find('Dimensions: 200 × 80', 1, true),
      '右栏必须显示工作区新图尺寸信息：\n' .. b_text)
    assert(#sent == 4, '双栏两张图应发送 2 次传输与 2 次虚拟放置，实际：' .. #sent)

    -- 切换窄屏 force_single = true：应释放两侧旧图显存并降级为单栏 After 图
    RightView.show(state, node, 'unstaged', true, repo)
    assert(vim.wait(2000, function()
      return state.view and state.view.mode == 'single' and #sent >= 8
    end), '切窄屏后未完成旧双栏显存释放与新单栏挂载')

    local deletes = 0
    for _, seq in ipairs(sent) do
      if seq:find('a=d,q=2,d=I,i=', 1, true) then deletes = deletes + 1 end
    end
    assert(deletes == 2, '从双栏切单栏时必须释放前两张图的终端显存，实际释放次数：' .. deletes)

    RightView.close(state)
    vim.cmd('tabclose')
  end)
end

T['已删除图片从 HEAD 提取历史 Blob 渲染单栏删除视图，且 image=false 时只显示属性不发序列'] = function()
  child.lua(make_png_code)
  child.lua_func(function()
    local sent = {}
    local UtilImage = require('vv-utils.image')
    UtilImage.terminal._configure_for_test({
      cap = { supported = true, tmux = false, remote = false },
      cell_size = { width = 10, height = 20 },
      send = function(seq) sent[#sent + 1] = seq end,
    })

    local repo = vim.env.VV_TEST_TMP .. '/repo-del'
    vim.fn.mkdir(repo, 'p')
    git_exec(repo, { 'init' })
    git_exec(repo, { 'config', 'user.email', 'test@example.com' })
    git_exec(repo, { 'config', 'user.name', 'Test' })

    write_fake_png(repo .. '/banner.png', 120, 60)
    git_exec(repo, { 'add', 'banner.png' })
    git_exec(repo, { 'commit', '-m', 'add banner' })
    git_exec(repo, { 'rm', 'banner.png' })
    assert(vim.uv.fs_stat(repo .. '/banner.png') == nil, '前置：工作区文件已物理删除')

    require('vv-git').setup({})
    local RightView = require('vv-git.right.view')

    vim.cmd('tabnew')
    local state = {
      tabpage = vim.api.nvim_get_current_tabpage(),
      git_root = repo,
      panel = { main_win = vim.api.nvim_get_current_win() },
    }
    local deleted_node = { is_dir = false, relpath = 'banner.png', xy = 'D ' }
    RightView.show(state, deleted_node, 'staged', false, repo)

    local placeholder = vim.fn.nr2char(0x10EEEE)
    assert(vim.wait(3000, function()
      local buf = state.view and state.view.b_buf
      if not buf then return false end
      local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
      return text:find(placeholder, 1, true) ~= nil
    end), '已删除图片未能从 HEAD 提取历史 Blob 渲染')

    local del_text = table.concat(vim.api.nvim_buf_get_lines(state.view.b_buf, 0, -1, false), '\n')
    assert(del_text:find('Deleted image (HEAD)', 1, true)
      and del_text:find('Revision: HEAD', 1, true)
      and del_text:find('Dimensions: 120 × 60', 1, true),
      '删除视图缺少 HEAD 版本或像素尺寸信息：\n' .. del_text)

    RightView.close(state)
    assert(sent[#sent] and sent[#sent]:find('a=d,q=2,d=I,i=', 1, true), '关闭删除视图必须发送 d=I 释放显存')

    -- 历史图既不依赖当前同名文件的内容，也不能信任上次写盘失败留下的空缓存
    local cached = vim.fn.glob(vim.fn.stdpath('cache') .. '/vv-git/blobs/*.png', false, true)
    assert(#cached == 1)
    vim.fn.writefile({}, cached[1])
    vim.fn.writefile({ 'not a png' }, repo .. '/banner.png')

    -- image = false 禁用渲染：仍提取历史信息展示尺寸，但不发送任何图形协议
    sent = {}
    require('vv-git').setup({ image = false })
    assert(require('vv-git').get_config().image.enabled == false, 'image = false 必须归一化为禁用')
    RightView.show(state, deleted_node, 'staged', false, repo)
    assert(vim.wait(3000, function()
      local buf = state.view and state.view.b_buf
      if not buf then return false end
      local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
      return text:find('Dimensions: 120 × 60', 1, true) ~= nil
    end), 'image=false 时仍应展示提取到的图片属性与像素宽高')
    assert(#sent == 0, 'image = false 时不得发送任何终端图形序列')

    RightView.close(state)
    vim.cmd('tabclose')
  end)
end

T['image.zoom 支持点击对比图片弹出带版本标题的放大 Modal 并透传 min_scale/max_scale'] = function()
  child.lua(make_png_code)
  local click_pos = child.lua_func(function()
    vim.o.columns = 140
    vim.o.lines = 36
    vim.o.mouse = 'a'

    local UtilImage = require('vv-utils.image')
    UtilImage.terminal._configure_for_test({
      cap = { supported = true, tmux = false, remote = false },
      cell_size = { width = 10, height = 20 },
      send = function() end,
    })

    local repo = vim.env.VV_TEST_TMP .. '/repo-zoom'
    vim.fn.mkdir(repo, 'p')
    git_exec(repo, { 'init' })
    git_exec(repo, { 'config', 'user.email', 'test@example.com' })
    git_exec(repo, { 'config', 'user.name', 'Test' })

    write_fake_png(repo .. '/hero.png', 180, 100)
    git_exec(repo, { 'add', 'hero.png' })
    git_exec(repo, { 'commit', '-m', 'add hero' })
    write_fake_png(repo .. '/hero.png', 240, 120)

    require('vv-git').setup({
      image = {
        zoom = { min_scale = 1.0, max_scale = 3.0 },
      },
    })
    local RightView = require('vv-git.right.view')

    vim.cmd('tabnew')
    _G.GIT_ZOOM_STATE = {
      tabpage = vim.api.nvim_get_current_tabpage(),
      git_root = repo,
      panel = { main_win = vim.api.nvim_get_current_win() },
    }
    RightView.show(_G.GIT_ZOOM_STATE, { is_dir = false, relpath = 'hero.png', xy = ' M' }, 'unstaged', false, repo)

    local placeholder = vim.fn.nr2char(0x10EEEE)
    assert(vim.wait(3000, function()
      local v = _G.GIT_ZOOM_STATE.view
      if not (v and v.b_buf) then return false end
      local b_text = table.concat(vim.api.nvim_buf_get_lines(v.b_buf, 0, -1, false), '\n')
      return b_text:find(placeholder, 1, true) ~= nil
    end), '右栏 After 图片未完成渲染')
    vim.cmd('redraw!')

    local v = _G.GIT_ZOOM_STATE.view
    local grid_lnum
    for idx, line in ipairs(vim.api.nvim_buf_get_lines(v.b_buf, 0, -1, false)) do
      if line:find(placeholder, 1, true) then
        grid_lnum = idx
        break
      end
    end
    local sp = vim.fn.screenpos(v.b_win, grid_lnum, 2)
    return { row = sp.row - 1, col = sp.col - 1 }
  end)

  child.api.nvim_input_mouse('left', 'press', '', 0, click_pos.row, click_pos.col)
  child.api.nvim_input_mouse('left', 'release', '', 0, click_pos.row, click_pos.col)
  child.lua_func(function()
    local UtilImage = require('vv-utils.image')
    assert(vim.wait(300, function() return UtilImage.zoom.current() ~= nil end), '点击 vv-git 对比图片应弹出放大 Modal')
    local z = assert(UtilImage.zoom.current())
    local vp = assert(z.viewport())
    assert(vp.min_percent == 100 and vp.max_percent == 300,
      'vv-git image.zoom 的 min_scale/max_scale 必须透传生效：' .. vim.inspect(vp))
    local cfg = vim.api.nvim_win_get_config(z.win)
    local title_str = vim.inspect(cfg.title)
    assert(title_str:find('hero.png · After (worktree)', 1, true) ~= nil,
      '放大浮窗标题应带上文件名与对比侧标识：' .. title_str)
  end)
  child.type_keys('q')
  child.lua_func(function()
    assert(require('vv-utils.image').zoom.current() == nil, '按 q 应关闭 vv-git 放大 Modal')
    require('vv-git.right.view').close(_G.GIT_ZOOM_STATE)
    vim.cmd('tabclose')
  end)
end

T['SVG 修改默认展示 XML 文本 Diff，按 gi / :VVGitToggleImage 一键切换双栏 Before/After 矢量图对比与源码 Diff'] = function()
  child.lua(make_png_code)
  child.lua_func(function()
    vim.o.columns = 140
    vim.o.lines = 36

    local bin_dir = vim.env.VV_TEST_TMP .. '/fake-rsvg'
    vim.fn.mkdir(bin_dir, 'p')
    local png_old = vim.env.VV_TEST_TMP .. '/svg_old.png'
    local png_new = vim.env.VV_TEST_TMP .. '/svg_new.png'
    write_fake_png(png_old, 80, 40)
    write_fake_png(png_new, 160, 80)

    local rsvg = bin_dir .. '/rsvg-convert'
    vim.fn.writefile({
      '#!/bin/sh',
      'for last; do src="$last"; done',
      'while [ $# -gt 0 ]; do',
      '  if [ "$1" = "-o" ]; then dst="$2"; shift 2; else shift; fi',
      'done',
      'if grep -q "160" "$src" 2>/dev/null; then',
      '  cp ' .. vim.fn.shellescape(png_new) .. ' "$dst"',
      'else',
      '  cp ' .. vim.fn.shellescape(png_old) .. ' "$dst"',
      'fi',
    }, rsvg)
    vim.uv.fs_chmod(rsvg, tonumber('755', 8))
    vim.env.PATH = bin_dir .. ':' .. vim.env.PATH

    local sent = {}
    local UtilImage = require('vv-utils.image')
    UtilImage.source._reset_converter_cache_for_test()
    UtilImage.terminal._configure_for_test({
      cap = { supported = true, tmux = false, remote = false },
      cell_size = { width = 10, height = 20 },
      send = function(seq) sent[#sent + 1] = seq end,
    })

    local repo = vim.env.VV_TEST_TMP .. '/repo-svg'
    vim.fn.mkdir(repo, 'p')
    git_exec(repo, { 'init' })
    git_exec(repo, { 'config', 'user.email', 'test@example.com' })
    git_exec(repo, { 'config', 'user.name', 'Test' })

    vim.fn.writefile({
      '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 80 40">',
      '  <circle cx="20" cy="20" r="15" fill="red"/>',
      '</svg>',
    }, repo .. '/badge.svg')
    git_exec(repo, { 'add', 'badge.svg' })
    git_exec(repo, { 'commit', '-m', 'add badge svg' })

    vim.fn.writefile({
      '<svg xmlns="http://www.w3.org/2000/svg" width="160" height="80">',
      '  <circle cx="40" cy="40" r="30" fill="blue"/>',
      '</svg>',
    }, repo .. '/badge.svg')

    local vv_git = require('vv-git')
    vv_git.setup({ preview_debounce_ms = 0 })
    local ready = false
    vv_git.open({
      root = repo,
      path = 'badge.svg',
      on_ready = function() ready = true end,
    })
    local State = require('vv-git.state')
    assert(vim.wait(3000, function() return ready and State.has() end), 'vv-git 未能在预期时间内就绪')
    local st = State.get()
    vim.api.nvim_exec_autocmds('CursorMoved', { buffer = st.panel.buf })
    assert(vim.wait(3000, function()
      return st.view and st.view.mode == 'diff2' and vim.wo[st.view.b_win].diff == true
    end), '打开 vv-git 后 .svg 默认应进入双栏 XML 文本 diff')
    local xml_b = table.concat(vim.api.nvim_buf_get_lines(st.view.b_buf, 0, -1, false), '\n')
    assert(xml_b:find('<circle cx="40"', 1, true) ~= nil and #sent == 0,
      '默认文本 diff 下不得发送任何图片序列：\n' .. xml_b)

    -- 2. 在左栏按 gi（调用 toggle_image_view）：原地切换为 Before / After 双栏矢量图对比
    vim.api.nvim_feedkeys(vim.keycode('gi'), 'xt', false)
    local placeholder = vim.fn.nr2char(0x10EEEE)
    assert(vim.wait(3000, function()
      local v = st.view
      if not (v and v.mode == 'diff2' and v.a_buf and v.b_buf and not vim.wo[v.b_win].diff) then return false end
      local at = table.concat(vim.api.nvim_buf_get_lines(v.a_buf, 0, -1, false), '\n')
      local bt = table.concat(vim.api.nvim_buf_get_lines(v.b_buf, 0, -1, false), '\n')
      return at:find(placeholder, 1, true) ~= nil and bt:find(placeholder, 1, true) ~= nil
    end), '按 gi 后应切换为双栏 Before/After 矢量图对比')

    local a_img = table.concat(vim.api.nvim_buf_get_lines(st.view.a_buf, 0, -1, false), '\n')
    local b_img = table.concat(vim.api.nvim_buf_get_lines(st.view.b_buf, 0, -1, false), '\n')
    assert(a_img:find('Type: SVG image', 1, true) and a_img:find('Dimensions: 80 × 40', 1, true),
      '左栏应显示旧版 SVG 类型与 80 × 40 尺寸：\n' .. a_img)
    assert(b_img:find('Type: SVG image', 1, true) and b_img:find('Dimensions: 160 × 80', 1, true),
      '右栏应显示新版 SVG 类型与 160 × 80 尺寸：\n' .. b_img)

    -- 3. 执行 :VVGitToggleImage：释放双栏 SVG 显存并切回 XML 文本 diff
    local before_back = #sent
    vim.cmd('VVGitToggleImage')
    assert(vim.wait(3000, function()
      local v = st.view
      return v and v.mode == 'diff2' and vim.wo[v.a_win].diff == true and vim.wo[v.b_win].diff == true
    end), ':VVGitToggleImage 应将 .svg 切回标准双栏文本 diff')
    local deletes = 0
    for i = before_back + 1, #sent do
      if sent[i]:find('a=d,q=2,d=I,i=', 1, true) then deletes = deletes + 1 end
    end
    assert(deletes == 2, '从 SVG 双栏图形切回文本 diff 时必须释放两侧图片显存，实际：' .. deletes)

    vv_git.close()
  end)
end

T['A → B → A 快速切换时，在途的 B 图不能覆盖光标所指的 A 图'] = function()
  child.lua(make_png_code)
  child.lua_func(function()
    local api = vim.api
    vim.o.columns = 180
    local repo = vim.env.VV_TEST_TMP .. '/switch'
    vim.fn.mkdir(repo, 'p')
    git_exec(repo, { 'init' })
    write_fake_png(repo .. '/b.png', 200, 40)
    git_exec(repo, { 'add', 'b.png' })
    write_fake_png(repo .. '/b.png', 210, 40)
    write_fake_png(repo .. '/a.png', 100, 20)
    local git = require('vv-git')
    git.setup({ preview_debounce_ms = 0, auto_refresh = false })
    local ready = false
    git.open({ root = repo, path = 'a.png', on_ready = function() ready = true end })
    assert(vim.wait(3000, function() return ready end))
    local state = require('vv-git.state').get()
    local function move(name)
      for row, id in pairs(state.panel.id_by_line) do
        if id.base == 'unstaged' and id.node and id.node.relpath == name then
          api.nvim_win_set_cursor(state.panel.win, { row, 0 })
          api.nvim_exec_autocmds('CursorMoved', { buffer = state.panel.buf })
          return
        end
      end
      error('未找到 ' .. name)
    end
    api.nvim_set_current_win(state.panel.win)
    move('a.png')
    assert(state.view.path == 'a.png')
    move('b.png')
    assert(state.cur_path == 'b.png')
    move('a.png')
    assert(state.cur_path == 'a.png' and state.view.path == 'a.png')
    assert(require('vv-git.right.view').is_attached_current(state), '之前的异步请求未失效')
    git.close()
  end)
end

return T
