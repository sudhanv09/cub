# cub

A spiritual successor to Emacs built around **simplicity**, **performance**, and **extensibility**.

**cub** pairs a small, fast **C3 core** (rope text storage, files, Wayland/X11 windowing, multi-view OpenGL rendering, Tree-sitter) with a hackable **LuaJIT layer** that owns everything with a name: buffers, windows, tabs, modes, keymaps, commands, the minibuffer, undo, hooks, variables, faces, and packages.

See [DESIGN.md](DESIGN.md) for architecture and internals.

## Features

- **Emacs-first editing (with optional CUA & modal):** Default Emacs keybindings (`cub.config.keys = "cua"` for CUA), structural pair/expression editing (`C-c s`), undo/redo with region undo & goto-last-change, kill ring, macros, registers, rectangles, narrowing, code folding, and interruptible Lua (`C-g` stops stuck scripts/hooks cleanly).
- **Completion & discovery:** Orderless fuzzy matching with live annotations and previews across prompts, buffers, lines, files, and symbols; in-buffer completion while typing; contextual actions (`C-.`); which-key; and full `C-h` introspection (`C-h t` tutorial, `C-h f`, `C-h v`, `C-h k`).
- **Code & IDE:** Tree-sitter syntax highlighting, folding, and structural selection (Lua, C3, C, JSON, TOML, YAML, Markdown, Python, Rust, Go); multi-server LSP (completion, diagnostics, hover, definitions, references, rename, formatting); project search (`rg` / `fd`), compile (`C-c c`), occur, and merge-conflict resolution (`C-c ^`).
- **Terminal (`C-c t`):** Shells, REPLs, `lazygit` and coding agents in a buffer, on Ghostty's terminal emulation. `C-c t` shows and hides the project's terminal, `C-c S-t` (`new_terminal`) always starts another one, and `C-x p t` (`project_open_terminal`; `C-c p t` with `projectile`) goes to the project's, asking which project outside of one. Every key goes to the program, `Escape` too, but `C-x` and `M-x` (`terminal.cub_keys`). `S-escape` gives the keys back to cub: the output with its scrollback is then text to search, select and copy, and `RET` opens the `file:line` at point. `M-x terminal_type` goes back. With `meow` these are `NORMAL` and `INSERT`, `i` goes back, and `C-x` and `M-x` are the program's as well. `C-S-v` pastes.
- **Git & jj (`C-x g`, `C-x v`):** Status, hunk/line staging, commit, pull/push, log, branches/bookmarks, blame, and gutter diff marks.
- **Files & safety:** Native Dired & inline batch renaming (`wdired`), atomic temp-file saves, autosave recovery, `.editorconfig` and `.dir-locals.lua`, and automatic 3-way merging when files change on disk.
- **Org, Markdown & notes:** Outlining, folding, auto-aligning tables, checkboxes, inline images, hidden markup, prose/variable-pitch mode, Org todos & repeating dates, agenda (`C-c a`), and notes/journal (`C-c n`).
- **Display & input:** Native Wayland and X11 with live fractional scaling, proportional + monospace font families with bold/italic/fallback fonts, full Unicode grapheme movement, smooth scrolling, soft wrap, tabs, built-in themes (Gruber Darker, Doom One, Catppuccin, Gruvbox), and mouse + file-drop support.
- **Packages (`cub.use` / `M-x load_package`):** Eight bundled packages (off until loaded):
  - **`meow`** — modal editing (`NORMAL`/`INSERT`/`MOTION`/`BEACON`, `SPC` keypad)
  - **`projectile`** — project switching, project-grouped buffers, Harpoon-style bookmarks and named sessions (`C-c p`). `C-c p a` adds any folder as a project and `C-c p k` closes one. `C-c p n` starts a session and `C-c p o` reopens one with its buffers, splits, Magit views and bookmarks; without a session nothing of that is saved.
  - **`avy`** — jump to any visible text by label (`M-g c` / `C` / `w` / `l`)
  - **`ace-window`** — jump/swap/close windows by label (`M-o`)
  - **`diff-hl`** — background Git/jj diff marks (`C-x v`)
  - **`apheleia`** — background formatters on save or idle (`M-x format_buffer`)
  - **`indent-outline`** — indentation guides (`M-x indent_outline_mode`)
  - **`treesit`** — installs more Tree-sitter grammars (see [Configuration](#configuration))

## Install

Prebuilt 64-bit Linux binary (glibc 2.34+ with standard Wayland/X11/OpenGL libraries):

```sh
mkdir -p ~/.local/bin
curl -fsSL https://github.com/sudhanv09/cub/releases/latest/download/cub-linux-x86_64.tar.gz \
  | tar -xz -C ~/.local/bin --strip-components=1 cub-linux-x86_64/cub
```

For a specific version, replace `latest/download` with `download/v0.8.1`.

The archive also has a desktop entry and icon, for application menus:

```sh
curl -fsSL https://github.com/sudhanv09/cub/releases/latest/download/cub-linux-x86_64.tar.gz \
  | tar -xz -C ~/.local --strip-components=1 cub-linux-x86_64/share
```

From a source checkout: `cp -r share ~/.local/`. The entry starts `cub` from your `PATH`.

## Build & Test

Requires the [C3 compiler](https://c3-lang.org/) (`c3c`), a C compiler, `make`, and Wayland/X11 dev libraries (`wayland-client`, `wayland-cursor`, `wayland-egl`, `xkbcommon`, `X11`). LuaJIT is vendored in `vendor/luajit` and linked statically. So is libghostty-vt, which `scripts/build.sh` downloads (`curl`): prebuilt for 64-bit Linux where there is such a build of the version, else as source that is built with [Zig](https://ziglang.org/download/) 0.17 (in `PATH`, or `ZIG=/path/to/zig`).

```sh
scripts/build.sh            # once: builds LuaJIT, the Tree-sitter grammars and libghostty-vt
c3c build                   # -> build/cub
scripts/test.sh             # fast parallel C3 + Lua test suite
c3c test                    # full suite with leak checks
```

### Running

```sh
./build/cub [files-or-dirs...]           # open files; directories open in Dired
./build/cub +12 a.lua b.lua:30:5         # jump to line[:col]
git diff | ./build/cub -                 # open piped text
./build/cub --clean                      # skip ~/.config/cub/init.lua
./build/cub --init try.lua               # load an alternate config
./build/cub --batch script.lua [args...] # run a Lua script headlessly
```

## Configuration

cub loads `~/.config/cub/init.lua` on startup (user modules and packages live alongside it in `~/.config/cub/` and `~/.config/cub/pkgs/`):

```lua
local c = cub.config
c.keys = "emacs"                 -- "emacs" (default) | "cua"
c.font_family = "monospace"
c.font_px = 18
c.indent_width = 4
c.ui.line_numbers = "absolute"   -- "none" | "absolute" | "relative"

-- Load bundled or user packages:
cub.use("meow")
cub.use("projectile", { group_buffers = true, search_paths = { "~/personal" } })
cub.use("avy")
cub.use("ace-window")

-- Define commands, bindings, and hooks:
cub.command("insert_date", function()
  local v = cub.view.current()
  cub.edit.insert(v.buf, v:point(), os.date("%Y-%m-%d"))
end, "Insert today's date")
cub.bind("C-c d", "insert_date")
```

Lua, Markdown, JSON, TOML and YAML have syntax highlighting built in. More grammars are fetched and compiled once, in the background, which needs `git` and a C compiler:

```lua
cub.use("treesit", {
  grammars = {
    "c", "c3", "go", "python", "rust", -- cub knows these
    bash = {                           -- any other one
      url = "https://github.com/tree-sitter/tree-sitter-bash",
      rev = "v0.25.0",
      mode = { auto_mode = { "%.sh$" }, comment_start = "#" },
    },
  },
})
```

Run `C-h t` inside cub for the interactive tutorial, or `M-x` / `C-h k` / `C-h v` to explore commands, keybindings, and settings.

## License

See [LICENSE](LICENSE).
