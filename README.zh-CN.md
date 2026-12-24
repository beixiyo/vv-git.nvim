<div align="center">
  <h1>vv-git.nvim</h1>
  <p><a href="./README.md">English</a> | 中文</p>
  <p><em>VSCode 风格 Git Diff 双栏视图 — 专属 Tab 隔离、自动折叠未改动代码与双栏图片对比</em></p>
  <p>
    <img src="https://img.shields.io/badge/Neovim-0.10+-57A143?style=flat-square&logo=neovim&logoColor=white" alt="Requires Neovim 0.10+" />
    <img src="https://img.shields.io/badge/Lua-2C2D72?style=flat-square&logo=lua&logoColor=white" alt="Lua" />
  </p>

  <table>
    <tr>
      <td><img src="https://github.com/beixiyo/vv-git.nvim/releases/download/assets-2026-07-25/vv-git.png" alt="双栏 Git Diff" width="440" /></td>
      <td><img src="https://github.com/beixiyo/vv-git.nvim/releases/download/assets-2026-12-24/image-diff.jpg" alt="双栏图片对比" width="440" /></td>
    </tr>
    <tr>
      <td><img src="https://github.com/beixiyo/vv-git.nvim/releases/download/assets-2026-07-25/vv-git-conflict.png" alt="冲突解决" width="440" /></td>
      <td><img src="https://github.com/beixiyo/vv-git.nvim/releases/download/assets-2026-12-24/help-panel.png" alt="快捷键帮助" width="440" /></td>
    </tr>
  </table>

  <p>完整 Neovim 配置：<a href="https://github.com/beixiyo/dotfiles">dotfiles</a></p>
</div>

---

## 依赖

- **必须**：Neovim 0.10+、[Git](https://github.com/git/git)、[vv-utils.nvim](https://github.com/beixiyo/vv-utils.nvim)、[vv-icons.nvim](https://github.com/beixiyo/vv-icons.nvim)
- **可选（内联与双栏图片对比）**：**Kitty** 或 **Ghostty** 终端（tmux 内需 `allow-passthrough on|all` + `*:RGB`）。PNG 零外部工具原生直出；其他格式自动挑选首个已安装 CLI（`resvg` / `rsvg-convert` / `magick` / `ffmpeg` / macOS `sips`），非支持终端静默降级为属性页。

## 安装

```lua
{
  'beixiyo/vv-git.nvim',
  dependencies = { 'beixiyo/vv-utils.nvim', 'beixiyo/vv-icons.nvim' },
  cmd = {
    'VVGit', 'VVGitClose', 'VVGitToggle', 'VVGitTogglePanel', 'VVGitToggleImage',
    'VVGitRefresh', 'VVGitCompare', 'VVGitCompareRef', 'VVGitCompareRefs',
    'VVGitCompareFile', 'VVGitCompareStop', 'VVGitCommitShow', 'VVGitWorktree',
    'VVGitPublish', 'VVGitShow', 'VVGitSubrepoDepth', 'VVGitLoad',
  },
  ---@type VVGitOpts
  opts = {},
}
```

## 配置

所有选项及默认值（`image` 支持直接写 `false` 禁用）：

```lua
---@type VVGitOpts
opts = {
  width = 30,                        -- 左栏宽度（手动 resize 后由 vv-utils.state 持久化）
  parent_repository = 'prompt',      -- cwd 位于祖先仓库内时的处理：'prompt' | 'always' | 'never'
  single_col_threshold = 120,        -- 窗口列数 < 此值时降级为单栏 + inline diff
  diff_ratio = { 5, 5 },             -- 双栏 a_win:b_win 宽度比例（如 { 4, 6 }）
  conflict_result_ratio = 0.5,       -- 冲突视图底部 result 窗口高度比例（0.1~0.9）
  fold_unchanged = true,             -- 默认折叠未改动代码
  fold_staged = false,               -- 打开面板时折叠父仓库的 Staged Changes
  diff_fill = ' ',                   -- diff 空行填充符（Vim 默认 '-'）
  diff_nowrap = false,               -- diff 视图强制关闭折行
  preview = true,                    -- 左栏移动光标时自动刷新右侧 diff
  directory_preview = true,          -- 光标停在目录行时显示变更统计与状态分布
  preview_debounce_ms = 150,         -- 预览防抖毫秒数（0 = 不防抖）
  auto_refresh = true,               -- BufEnter / FocusGained 时自动刷新 Git 状态
  inline_diff_max_lines = 10000,     -- 单栏 inline diff 最大行数
  worktree_preview = 'snapshot',     -- 'snapshot' | 'buffer' | fun(ctx): ('buffer' | 'snapshot')
  snapshot_promote_ms = 400,         -- 快照停留该毫秒数后自动换为真实 buffer（false = 仅进入右侧时替换）
  right_click = 'toggle_stage',      -- 左栏右键 action（false 禁用）
  yank_notify = false,               -- `Y` / 右键复制路径后是否弹出通知
  select_move_down = true,           -- <Tab> 多选后自动下移一行
  keymap_toggle_panel = '<leader>b', -- 切换左栏显示，仅 vv-git 内生效（false 禁用）
  keymap_select = '<Tab>',           -- 左栏多选切换键
  keymap_next_file = '<C-j>',        -- diff buffer 内切到下一个文件（false 禁用）
  keymap_prev_file = '<C-k>',        -- diff buffer 内切到上一个文件（false 禁用）
  highlights = nil,                  -- 可选表，覆盖任意 `VVGit*` 高亮组
  before_open = nil,                 -- 可选 fun(): fun()? 打开前钩子（可返回关闭恢复函数）
  mappings = {},                     -- 新增或覆盖左栏映射：{ key = fun(state) }
  revision_mappings = {},            -- 新增或覆盖只读 revision/index buffer 的映射

  binary = {
    intercept = true,                -- 拦截二进制文件显示属性页；按 'o' 用系统默认程序打开
    extensions = {},                 -- 与内置二进制扩展名合并（设 false 放行）
  },

  image = {
    enabled = true,                  -- Kitty / Ghostty 内联渲染与双栏 Before/After 图片对比
    max_size_mb = 20,                -- 单侧自动提取 Blob、转码与渲染的最大体积（MiB）
    max_width = false,               -- 单侧最大列数（false = 跟随分屏可用内宽）
    max_height = false,              -- 单侧最大行数（false = 跟随分屏可用高度）
    zoom = true,                     -- 点击图片弹 90% 放大浮窗（或传 { min_scale = 1.0, max_scale = 5.0 }）
  },

  subrepo = {
    depth = 0,                       -- 嵌套子仓库扫描深度（0 禁用）
    respect_gitignore = false,       -- HOME-as-repo 需保持 false，避免屏蔽被忽略的子仓库
    scan_worktrees = false,          -- 是否将 linked worktree 视为子仓库
    prune = { ... },                 -- 覆盖语义！传入会整体替换内置跳过目录列表
  },

  worktree = {
    path = function(root, branch)    -- 默认：<root>/.worktrees/<branch-short>
      return vim.fs.joinpath(root, '.worktrees', branch:match('/([^/]+)$') or branch)
    end,
  },
}
```

## 功能与配置示例

<details>
<summary><strong>图片预览与双栏图片对比</strong> — Kitty 图形协议、放大浮窗与 SVG 切换</summary>

- **双栏 Before / After 对比**：修改图片时按 OID 异步提取历史 Git Blob，经 Kitty 图形协议（`U+10EEEE`）双栏并排渲染 `Before (index / ref)` 与 `After (worktree / ref)`。PNG 原生直出；非 PNG 异步转码缓存（SVG：`resvg` → `rsvg-convert` → `magick`/`convert`；WebP/AVIF：`magick`/`convert` → `ffmpeg`；JPEG/GIF/BMP/TIFF/ICO：`magick`/`convert` → `ffmpeg` → macOS `sips`；PSD/HEIC：`magick`/`convert`）。
- **交互放大与 SVG 切换**：点击单栏或双栏图片弹出 90% 居中放大浮窗（滚轮/`+`/`-` 缩放、拖拽/`hjkl` 平移、`0` 重置、`q`/`<Esc>` 关闭）。按 `gi`（或 `:VVGitToggleImage`）在 XML 文本 Diff 与矢量图对比间切换。

```lua
opts = {
  image = { max_size_mb = 20, zoom = { min_scale = 1.0, max_scale = 5.0 } },
  -- image = false, -- 关闭图片渲染，仅保留属性页
  binary = {
    extensions = { png = false, jpg = false, jpeg = false }, -- 放行给外部插件
  },
}
```

</details>

<details>
<summary><strong>工作区预览、子仓库、高亮与插件集成</strong></summary>

- **工作区预览（`worktree_preview`）**：默认 `'snapshot'` 浏览时渲染只读快照、不挂 LSP，停留 `snapshot_promote_ms`（400ms）或进入右侧窗口后自动换为真实 buffer；`'buffer'` 立即加载真实文件；冲突 Result 窗口始终用真实 buffer。
- **插件集成**：`vv-scrollbar.nvim` 显示 staged/unstaged 双轨（冲突视图仅 theirs 单轨 `U`）；`vv-statuscol.nvim` 自动隐藏 diff 窗口重复的 Git 双轨。

```lua
opts = {
  -- 按文件动态选择快照或真实 buffer
  worktree_preview = function(ctx) -- { root, path, abspath, section, xy, size? }
    return (ctx.size or 0) > 200 * 1024 and 'snapshot' or 'buffer'
  end,
  subrepo = {
    depth = 1,
    respect_gitignore = false,
    -- 覆盖语义：若需保留默认跳过项需一并列出
    prune = { 'node_modules', '.cache', '.local', '.cargo', 'my_huge_dir' },
  },
  highlights = {
    VVGitDiffAdd = { bg = '#1a3a1a' },
    VVGitDiffAddAsDelete = { bg = '#4a1a1a' },
  },
}
```

</details>

## 快捷键

<details>
<summary><strong>左栏面板键位</strong>（在面板内按 <code>g?</code> 可随时查看帮助）</summary>

在非 Git 目录打开 `:VVGit` 会进入初始化提示（`i`）；若 cwd 位于祖先仓库内，默认 `parent_repository = 'prompt'` 提供 `p`（打开祖先仓库，按目录记住当前会话）或 `i`（当前目录初始化）。

| 键 | 说明 |
|---|---|
| `<CR>` / `l` / `→` | 打开 diff / 展开收起目录或 section / 执行决策页选项 |
| `h` / `←` | 折叠当前节点、退回父目录或折叠整个顶层 section |
| `j` / `k` / `↓` / `↑` | 下/上一个可选项（`<C-n>` / `<C-p>` 同义） |
| `<Tab>` | 切换多选（仅文件；`keymap_select`） |
| `<Esc>` | 清空选区，或关闭面板 |
| `-` | 切换 stage / unstage（支持多选批量） |
| `d` | staged 为 unstage；unstaged 为确认后 discard（支持批量） |
| `c` / `p` / `P` / `u` | Commit / Push / Pull / Publish 分支（自动选 `origin` 或输入 URL） |
| `i` / `p`（决策页） | 初始化当前目录为 Git 仓库 / 打开祖先仓库 |
| `gf` / `Y` | 跳转到文件 / 复制绝对路径 |
| `o` / `X` | 系统默认程序打开 / 在分屏终端执行文件 |
| `zR` | 焦点留在左栏，切换右侧 diff 全部折叠/展开 |
| `<C-e>` / `<C-y>` | 向下/向上滚动右侧 diff |
| `]c` / `[c` | 从左栏驱动跳到右侧下/上一个 diff chunk |
| `gc` / `H` | 选分支 → 选 commit 查看单提交变更（`commit^..commit`）或与 HEAD 对比（`commit..HEAD`） |
| `gw` | 打开 Worktree 管理浮窗（`:VVGitWorktree`） |
| `gi` | 切换 `.svg` 视图（XML 文本 Diff ↔ 矢量图对比；亦可用 `:VVGitToggleImage`） |
| `<` / `>` | 冲突视图：整文件级接受 ours / theirs |
| `g?` | 打开键位帮助浮窗 |

</details>

<details>
<summary><strong>右侧 Diff 与冲突窗口键位</strong></summary>

在普通 diff、ours、theirs、Result 窗口均生效（底部 Result 为真实工作区文件，可直接编辑 `:w` 保存）：

| 键 | 说明 |
|---|---|
| `q` / `<Esc>` | 关闭右侧视图 |
| `gf` / `-` | 跳转到文件 / 切换 stage-unstage |
| `]c` / `[c` | 下/上一个 diff chunk 并居中 |
| `<C-j>` / `<C-k>` | 切换到左栏下/上一个文件（`keymap_next_file` / `keymap_prev_file`） |
| `gi` | 只读窗口中切换 `.svg` 文本与矢量图对比（可编辑窗口用 `:VVGitToggleImage`） |
| `z*` | 原生折叠命令透传（`za`、`zR`、`zM` 等） |
| `<` / `>` | **冲突视图**：接受 ours / theirs 冲突块（自动写盘，最后一块自动 `git add`） |
| `=` | **冲突视图**：保留双方内容（等价 `git merge-file --union`） |
| `g?` | 显示当前 buffer 的键位帮助 |

</details>

## 公开接口

<details>
<summary><strong>用户命令、Lua API 与外部事件</strong></summary>

**命令**
- **面板**：`:VVGit` · `:VVGitClose` · `:VVGitToggle` · `:VVGitTogglePanel` · `:VVGitToggleImage` · `:VVGitRefresh`
- **选择器**：`:VVGitCompare` · `:VVGitCommitShow` · `:VVGitWorktree`
- **Revision**：`:VVGitShow <ref>` · `:VVGitCompareRef <ref>` · `:VVGitCompareRefs <from> <to>` · `:VVGitCompareFile <ref>` · `:VVGitCompareStop`
- **其他**：`:VVGitPublish` · `:VVGitSubrepoDepth [n]` · `:VVGitLoad`

**Lua API**（`_` 开头均为内部实现）：

```lua
local git = require('vv-git')

git.setup(opts, deps?) -- deps.state：可选面板宽度句柄（默认 `vv-git/panel`）
git.get_config()       -- 返回解析后配置的副本
git.open({
  root = '/path/to/repo',               -- 仓库或子目录（默认 cwd）
  path = 'src/main.lua',                -- 相对或绝对路径
  on_ready = function(ctx) end,
  on_error = function(msg) end,
  on_close = function(ctx) end,
  on_goto_file = function(ctx) end,     -- 可选：接管 `gf`
})
git.close() ; git.toggle() ; git.toggle_panel() ; git.refresh()
git.is_open() ; git.get_context()

git.show_commit(ref, opts?)
git.compare_with_head(ref, opts?)
git.compare_refs(from_ref, to_ref, opts?)
git.compare_file(ref, opts?)            -- 亦支持 `bufnr`
git.stop_compare()

git.get_subrepo_depth() ; git.set_subrepo_depth(n)
git.get_node_path() ; git.get_target_paths() ; git.get_node_dir()
```

**外部事件**：索引刷新后广播 `User VVGitStatusChanged`（`args.data.root`），并监听 `User VVExplorerRootChanged`（`{ root = '/path/to/dir' }`）。

```lua
vim.api.nvim_create_autocmd('User', {
  pattern = 'VVGitStatusChanged',
  callback = function(args)
    local root = args.data.root
  end,
})
```

</details>

<details>
<summary><strong>开发测试</strong></summary>

```sh
./tests/run.sh [literal-filter]
```

需 Unix-like 系统、Neovim 0.12+、Git 与 `vv-utils.nvim` / `vv-icons.nvim` 源码（可通过 `VV_UTILS` / `VV_ICONS` / `NVIM_BIN` 覆盖）。详见 [共享测试说明](https://github.com/beixiyo/vv-utils.nvim/blob/main/dev/test/README.zh-CN.md)。

</details>

## License

MIT
