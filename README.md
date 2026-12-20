# cub

A spiritual successor to Emacs built around **simplicity**, **performance**, and **extensibility**.

**cub** pairs a small, fast **C3 core** (text storage, windowing, rendering, IO, search) with a hackable **LuaJIT layer** (keymaps, commands, modes, hooks, config — planned for `0.2`).

> **Status:** `v0.1.0` — usable single-buffer pure-C3 editor backed by a B-tree SumTree, full UTF-8 support, undo/redo, crash-safe atomic save, search, selection/clipboard, configurable minimal UI, and tests.

See [DESIGN.md](DESIGN.md) for the architecture, guiding principles, and roadmap.

## Core Idea
- **Mechanism in C3:** keep memory, `TextBuf` (SumTree), rendering, and hot paths small, fast, and predictable.
- **Policy in LuaJIT (`0.2`):** keep keybindings, commands, modes, and workflows easy to inspect and change without recompiling.
- **Same spirit as Emacs:** buffers, point/mark, commands, keymaps, hooks, and self-documentation—without legacy bloat.

## Build & Test
Requires the C3 compiler (`c3c`), a C compiler and `make` (LuaJIT is vendored in `vendor/luajit`):

```sh
scripts/build_luajit.sh   # once: builds vendor/luajit/src/libluajit.a
c3c test
c3c build
./build/cub [path/to/file]
./build/cub --batch script.lua [args...]   # headless: run a Lua script, exit 0 or 1
```

## Keybindings (`0.1`)
| Action | Key |
| :--- | :--- |
| Move | `Arrows`, `Home` / `End`, `PgUp` / `PgDn`, `Ctrl+Home` / `Ctrl+End` |
| Select / clear / all | `Shift + Move` / `Ctrl+G` (or `Esc`) / `Ctrl+A` |
| Copy / Cut / Paste | `Ctrl+C` / `Ctrl+X` / `Ctrl+V` |
| Undo / Redo | `Ctrl+Z` / `Ctrl+Shift+Z` (or `Ctrl+Y`) |
| Search / next / cancel | `Ctrl+F` / `Enter` (or `Ctrl+F`) / `Esc` |
| Save / Save As | `Ctrl+S` / `Ctrl+Shift+S` |
| Scroll | Mouse wheel (vertical & horizontal) |
| Quit (confirms if dirty) | `Ctrl+Q` (or window close) |
