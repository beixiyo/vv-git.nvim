<div align="center">
  <h1>vv-git.nvim</h1>
  <p>English | <a href="./README.zh-CN.md">中文</a></p>
  <p><em>A VS Code-style two-column Git diff view with dedicated tab isolation, automatic folding, and side-by-side image diff</em></p>
  <p>
    <img src="https://img.shields.io/badge/Neovim-0.10+-57A143?style=flat-square&logo=neovim&logoColor=white" alt="Requires Neovim 0.10+" />
    <img src="https://img.shields.io/badge/Lua-2C2D72?style=flat-square&logo=lua&logoColor=white" alt="Lua" />
  </p>

  <table>
    <tr>
      <td><img src="https://github.com/beixiyo/vv-git.nvim/releases/download/assets-2026-07-25/vv-git.png" alt="Two-column Git diff" width="440" /></td>
      <td><img src="https://github.com/beixiyo/vv-git.nvim/releases/download/assets-2026-12-24/image-diff.jpg" alt="Side-by-side image diff" width="440" /></td>
    </tr>
    <tr>
      <td><img src="https://github.com/beixiyo/vv-git.nvim/releases/download/assets-2026-07-25/vv-git-conflict.png" alt="Conflict resolution" width="440" /></td>
      <td><img src="https://github.com/beixiyo/vv-git.nvim/releases/download/assets-2026-12-24/help-panel.png" alt="Keymap help" width="440" /></td>
    </tr>
  </table>

  <p>Full Neovim setup: <a href="https://github.com/beixiyo/dotfiles">dotfiles</a></p>
</div>

---

## Requirements

- **Required**: Neovim 0.10+, [Git](https://github.com/git/git), [vv-utils.nvim](https://github.com/beixiyo/vv-utils.nvim), [vv-icons.nvim](https://github.com/beixiyo/vv-icons.nvim)
- **Optional (inline & side-by-side image diff)**: **Kitty** or **Ghostty** (in tmux: `allow-passthrough on|all` + `*:RGB`). PNG renders natively with zero external tools; other formats auto-pick the first installed CLI (`resvg` / `rsvg-convert` / `magick` / `ffmpeg` / macOS `sips`). Unsupported terminals degrade silently to metadata sheets.

## Installation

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

## Configuration

All options and defaults (`image` also accepts `false` to disable):

```lua
---@type VVGitOpts
opts = {
  width = 30,                        -- Left panel width (manual resize persisted via vv-utils.state)
  parent_repository = 'prompt',      -- Ancestor Git repo outside cwd: 'prompt' | 'always' | 'never'
  single_col_threshold = 120,        -- Fall back to single-column + inline diff below this width
  diff_ratio = { 5, 5 },             -- Two-column a_win:b_win width ratio (e.g. { 4, 6 })
  conflict_result_ratio = 0.5,       -- Bottom result-window height ratio in conflict view (0.1–0.9)
  fold_unchanged = true,             -- Fold unchanged lines by default
  fold_staged = false,               -- Fold parent repo's Staged Changes section on open
  diff_fill = ' ',                   -- Diff filler character (Vim defaults to '-')
  diff_nowrap = false,               -- Force wrapping off in diff windows
  preview = true,                    -- Refresh right-side diff while moving in left panel
  directory_preview = true,          -- Show change counts & status breakdown on directory rows
  preview_debounce_ms = 150,         -- Preview debounce delay in ms (0 = immediate)
  auto_refresh = true,               -- Refresh Git status on BufEnter / FocusGained
  inline_diff_max_lines = 10000,     -- Max line count for inline diff in single-column mode
  worktree_preview = 'snapshot',     -- 'snapshot' | 'buffer' | fun(ctx): ('buffer' | 'snapshot')
  snapshot_promote_ms = 400,         -- Promote snapshot to real buffer after idle ms (false = on enter only)
  right_click = 'toggle_stage',      -- Right-click action in left panel (false disables)
  yank_notify = false,               -- Notify after `Y` / right-click copies path
  select_move_down = true,           -- Move cursor down after <Tab> multi-select
  keymap_toggle_panel = '<leader>b', -- Toggle left panel inside vv-git buffers (false disables)
  keymap_select = '<Tab>',           -- Multi-select toggle key in left panel
  keymap_next_file = '<C-j>',        -- Next file from diff buffer (false disables)
  keymap_prev_file = '<C-k>',        -- Previous file from diff buffer (false disables)
  highlights = nil,                  -- Optional table overriding any `VVGit*` highlight group
  before_open = nil,                 -- Optional fun(): fun()? hook before opening tab
  mappings = {},                     -- Extra/override left-panel mappings: { key = fun(state) }
  revision_mappings = {},            -- Extra/override mappings in read-only revision/index buffers

  binary = {
    intercept = true,                -- Show attribute sheet for binaries; open externally via 'o'
    extensions = {},                 -- Merged with built-in binary extensions (false passes through)
  },

  image = {
    enabled = true,                  -- Inline & Before/After image diff on Kitty / Ghostty
    max_size_mb = 20,                -- Per-side max blob/file size (MiB) for rendering/transcoding
    max_width = false,               -- Per-side max columns (false = follow pane width)
    max_height = false,              -- Per-side max rows (false = follow pane height)
    zoom = true,                     -- Click image for 90% zoom modal (or { min_scale = 1.0, max_scale = 5.0 })
  },

  subrepo = {
    depth = 0,                       -- Nested-repository scan depth (0 disables)
    respect_gitignore = false,       -- Keep false for HOME-as-repo so ignored child repos are visible
    scan_worktrees = false,          -- Treat linked worktrees as nested repositories
    prune = { ... },                 -- Replacement semantics! Passing this replaces the built-in skip list
  },

  worktree = {
    path = function(root, branch)    -- Default: <root>/.worktrees/<branch-short>
      return vim.fs.joinpath(root, '.worktrees', branch:match('/([^/]+)$') or branch)
    end,
  },
}
```

## Features & Examples

<details>
<summary><strong>Image Preview &amp; Side-by-Side Diff</strong> — Kitty graphics, zoom lightbox &amp; SVG toggle</summary>

- **Side-by-side Before / After**: Modified images extract historical Git blobs by OID and render `Before (index / ref)` and `After (worktree / ref)` side-by-side via Kitty graphics (`U+10EEEE`). PNG renders natively; non-PNG formats transcode asynchronously (`SVG`: `resvg` → `rsvg-convert` → `magick`/`convert`; `WebP/AVIF`: `magick`/`convert` → `ffmpeg`; `JPEG/GIF/BMP/TIFF/ICO`: `magick`/`convert` → `ffmpeg` → macOS `sips`; `PSD/HEIC`: `magick`/`convert`).
- **Zoom Modal & SVG Toggle**: Click any single or side-by-side image to open a 90% centered zoom lightbox (scroll/`+`/`-` zoom, drag/`hjkl` pan, `0` reset, `q`/`<Esc>` close). Press `gi` (or `:VVGitToggleImage`) to toggle `.svg` between XML text diff and vector image diff.

```lua
opts = {
  image = { max_size_mb = 20, zoom = { min_scale = 1.0, max_scale = 5.0 } },
  -- image = false, -- Disable image rendering and keep attribute sheets only
  binary = {
    extensions = { png = false, jpg = false, jpeg = false }, -- Pass through to external plugin
  },
}
```

</details>

<details>
<summary><strong>Worktree Preview, Subrepos, Highlights &amp; Plugin Integration</strong></summary>

- **Worktree preview (`worktree_preview`)**: `'snapshot'` (default) renders a fast read-only snapshot while scrolling without attaching LSP, then promotes to the real buffer after `snapshot_promote_ms` (400 ms) or on entering the right window. `'buffer'` always loads real buffers immediately. Conflict Result windows always use the real worktree buffer.
- **Plugin integration**: `vv-scrollbar.nvim` shows staged/unstaged lanes (and a single `U` lane on theirs in conflict view); `vv-statuscol.nvim` hides duplicate Git gutters in diff windows.

```lua
opts = {
  -- Decide snapshot vs real buffer per file
  worktree_preview = function(ctx) -- { root, path, abspath, section, xy, size? }
    return (ctx.size or 0) > 200 * 1024 and 'snapshot' or 'buffer'
  end,
  subrepo = {
    depth = 1,
    respect_gitignore = false,
    -- Replacement semantics: include defaults you still want skipped
    prune = { 'node_modules', '.cache', '.local', '.cargo', 'my_huge_dir' },
  },
  highlights = {
    VVGitDiffAdd = { bg = '#1a3a1a' },
    VVGitDiffAddAsDelete = { bg = '#4a1a1a' },
  },
}
```

</details>

## Keymaps

<details>
<summary><strong>Left Panel Keymaps</strong> (press <code>g?</code> in panel for live help)</summary>

Opening `:VVGit` outside a Git repo shows an initialization prompt (`i`). When cwd is inside an ancestor repo, `parent_repository = 'prompt'` offers `p` (open ancestor, remembered per cwd for the session) or `i` (init here).

| Key | Description |
|---|---|
| `<CR>` / `l` / `→` | Open diff / expand-collapse directory or section / confirm choice screen |
| `h` / `←` | Collapse node, jump to parent dir, or collapse top-level section |
| `j` / `k` / `↓` / `↑` | Next / previous selectable item (`<C-n>` / `<C-p>` aliases) |
| `<Tab>` | Toggle multi-select (files only; `keymap_select`) |
| `<Esc>` | Clear selection, or close panel |
| `-` | Stage / unstage (single or multi-selected batch) |
| `d` | Unstage (staged) or discard with confirmation (unstaged; batch supported) |
| `c` / `p` / `P` / `u` | Commit / Push / Pull / Publish branch (auto-picks `origin` or prompts URL) |
| `i` / `p` (prompt) | Initialize cwd as Git repo / open ancestor repository |
| `gf` / `Y` | Jump to file / copy absolute path |
| `o` / `X` | Open with system app / execute file in split terminal |
| `zR` | Toggle all folds in right-side diff while keeping focus in panel |
| `<C-e>` / `<C-y>` | Scroll right-side diff down / up |
| `]c` / `[c` | Jump to next / previous diff chunk from panel |
| `gc` / `H` | Pick branch → commit to inspect (`commit^..commit`) or compare (`commit..HEAD`) |
| `gw` | Open worktree manager (`:VVGitWorktree`) |
| `gi` | Toggle `.svg` view (XML text diff ↔ vector image diff; also `:VVGitToggleImage`) |
| `<` / `>` | Conflict view: accept whole file (ours / theirs) |
| `g?` | Open keymap help popup |

</details>

<details>
<summary><strong>Right Diff &amp; Conflict Window Keymaps</strong></summary>

Active in regular diff, ours, theirs, and Result windows (bottom Result window is the real worktree file and can be edited and saved with `:w`):

| Key | Description |
|---|---|
| `q` / `<Esc>` | Close right-hand view |
| `gf` / `-` | Jump to file / toggle stage-unstage |
| `]c` / `[c` | Next / previous diff chunk (centered) |
| `<C-j>` / `<C-k>` | Next / previous file in left panel (`keymap_next_file` / `keymap_prev_file`) |
| `gi` | Toggle `.svg` text vs vector diff in read-only buffers (use `:VVGitToggleImage` in editable buffers) |
| `z*` | Native fold commands (`za`, `zR`, `zM`, …) |
| `<` / `>` | **Conflict view**: accept ours / theirs block (auto-writes; last block runs `git add`) |
| `=` | **Conflict view**: keep both sides (`git merge-file --union`) |
| `g?` | Show keymaps for current buffer |

</details>

## Public Interfaces

<details>
<summary><strong>User Commands, Lua API &amp; Events</strong></summary>

**Commands**
- **Panel**: `:VVGit` · `:VVGitClose` · `:VVGitToggle` · `:VVGitTogglePanel` · `:VVGitToggleImage` · `:VVGitRefresh`
- **Pickers**: `:VVGitCompare` · `:VVGitCommitShow` · `:VVGitWorktree`
- **Revisions**: `:VVGitShow <ref>` · `:VVGitCompareRef <ref>` · `:VVGitCompareRefs <from> <to>` · `:VVGitCompareFile <ref>` · `:VVGitCompareStop`
- **Other**: `:VVGitPublish` · `:VVGitSubrepoDepth [n]` · `:VVGitLoad`

**Lua API** (methods starting with `_` are internal):

```lua
local git = require('vv-git')

git.setup(opts, deps?) -- deps.state: optional panel-width handle (default `vv-git/panel`)
git.get_config()       -- Copy of resolved config
git.open({
  root = '/path/to/repo',               -- Repo or subdirectory (default: cwd)
  path = 'src/main.lua',                -- Repo-relative or absolute path
  on_ready = function(ctx) end,
  on_error = function(msg) end,
  on_close = function(ctx) end,
  on_goto_file = function(ctx) end,     -- Optional: override `gf`
})
git.close() ; git.toggle() ; git.toggle_panel() ; git.refresh()
git.is_open() ; git.get_context()

git.show_commit(ref, opts?)
git.compare_with_head(ref, opts?)
git.compare_refs(from_ref, to_ref, opts?)
git.compare_file(ref, opts?)            -- Also accepts `bufnr`
git.stop_compare()

git.get_subrepo_depth() ; git.set_subrepo_depth(n)
git.get_node_path() ; git.get_target_paths() ; git.get_node_dir()
```

**Events**: emits `User VVGitStatusChanged` (`args.data.root`) after index refresh, and listens for `User VVExplorerRootChanged` (`{ root = '/path/to/dir' }`).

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
<summary><strong>Development &amp; Tests</strong></summary>

```sh
./tests/run.sh [literal-filter]
```

Requires Unix-like OS, Neovim 0.12+, Git, and `vv-utils.nvim` / `vv-icons.nvim` (override paths via `VV_UTILS`, `VV_ICONS`, `NVIM_BIN`). See the [shared test guide](https://github.com/beixiyo/vv-utils.nvim/blob/main/dev/test/README.md).

</details>

## License

MIT
