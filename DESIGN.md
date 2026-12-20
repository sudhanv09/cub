# `cub` — Design & Goals

A spiritual successor to Emacs: **simple, fast, and extensible** by principle.

`cub` separates a small **C3 core** (engine & mechanism) from a **LuaJIT layer** (editing policy & extensibility). This document captures what we intend to build and a tight, achievable **`0.1` scope**—it will evolve as the editor grows.

---

## 1. Principles & Intent

- **Emacs spirit:** hackable, introspective, and built around simple composable primitives—*buffers, point/mark, commands, keymaps, modes, and hooks*.
- **Performance by default:** fast startup, low keystroke-to-pixel latency, and smooth behavior on large files and long lines.
- **Simplicity first:** keep the codebase small, readable, and free of unnecessary abstractions.
- **Clear C3 / LuaJIT split:**
  - **C3 core** owns data structures, memory, IO, window/event loop, search, and rendering.
  - **LuaJIT** owns keymaps, chords, interactive commands, modes, hooks, config, and user extensions.
- **Learn from first principles:** build core pieces cleanly so every invariant and performance cost is understood.

### Non-Goals (for now)
- Elisp compatibility or replicating GNU Emacs's legacy internals.
- Bundled IDE bloat (LSP, DAP, package manager) in the core.
- Premature GPU/multithreading/toolkit complexity before editing feels great.

---

## 2. Two-Layer Architecture

```text
+---------------------------------------------------------------+
|  LuaJIT Layer (Policy & Extensibility)                        |
|  - Keymaps & chords        - Major / minor modes & hooks      |
|  - Editing commands        - Kill ring, macros, workflows     |
|  - Config (init.lua)       - Statusline / echo / UI policy    |
+------------------------------+--------------------------------+
                               |  Narrow, flat C ABI (cub_*)
                               |  Opaque handles, explicit errors
+------------------------------v--------------------------------+
|  C3 Core (Engine & Mechanism)                                 |
|  - TextBuf (B-tree SumTree) - Buffer state, undo, anchors     |
|  - Window, events, IO       - Chunk-aware search              |
|  - Font/glyph cache         - Frame rendering                 |
+---------------------------------------------------------------+
```

**Boundary rules:**
- **Coarse-grained calls:** e.g. `cub_buf_insert(id, pos, ptr, len)` or `cub_buf_line_to_byte(id, line)`—never cross FFI per character or per pixel.
- **Opaque handles:** LuaJIT holds integer IDs for buffers/views; C3 owns all allocations and validates handles.
- **Explicit ownership & errors:** pass `(ptr, len)` slices and return status codes (never throw faults across FFI).
- **C3 owns the loop & render pass:** C3 dispatches events to LuaJIT, LuaJIT calls `cub_*`, and C3 renders directly from core state.

---

## 3. Text Representation

- **Data structure:** mutable **B-tree SumTree** ([src/rope.c3](src/rope.c3)).
  - Separate `LeafNode` (`MAX_LEAF_BYTES = 1024`) and `InternalNode` (`MAX_CHILDREN = 16`) structs sharing a compact `inline Node` header.
  - Bottom-up bulk loading (`load_bytes`), incremental delta leaf summary updates, and adjacent-sibling merging on delete.
  - Cached `TextSummary` (`bytes`, `lines`, `chars`) at every node for `O(log N)` offset, line, and UTF-8 character lookups.
- **Canonical coordinates:** UTF-8 byte offsets internally, with shared UTF-8 helpers ([src/utf8.c3](src/utf8.c3)) and `CharIter` handling sequences across leaf boundaries.
- **Read path:** zero-allocation `ChunkIter` (`iter` / `iter_from`) yields leaf slices in order for rendering, saving, and chunk-aware KMP search.

---

## 4. `0.1` Scope — First Usable Editor

The goal of **`0.1`** is simple: **a pure-C3 editor you can actually open a text file in, edit safely, search, and save**—with a minimal, Emacs-like UI.

### Minimal UI (`0.1`)
- One clean window showing the active text buffer (no tabs, sidebars, icons, or toolbar clutter).
- Crisp monospace text with comfortable padding and a clear visible cursor.
- One-line status/mode line at the bottom (`filename`, dirty `*`, `line:col`, total lines).
- One-line echo area below it for transient messages (`"Saved"`, `"Not found"`, errors) and simple prompts (open/save/find).

### Status for `0.1` (`v0.1.0`)
- [x] **Text editing:** general `insert` at `point`, `Backspace`, `Delete`, `Enter`, `Tab`, full UTF-8 input/navigation/decoding/rendering, multiline rendering + configurable `BAR`/`BLOCK` cursor.
- [x] **Cursor & navigation:** `Left`/`Right`/`Up`/`Down` (with character-based `preferred_col`), `Home`/`End`, `PageUp`/`PageDown`, `Ctrl+Home`/`Ctrl+End`.
- [x] **Loading & saving:** `cub path/to/file` (including new non-existent files), `save`, `save_as`, crash-safe atomic save (symlink resolution, permission preservation, `mkstemp` + `fsync` + `rename` + dir `fsync`), dirty `*`, confirm-on-quit (`Ctrl+Q` / window close).
- [x] **Viewport & scrolling:** vertical (`line_to_byte` + `iter_from`) & horizontal scrolling, mouse wheel, horizontal off-screen skip, dynamic window resize.
- [x] **Selection & clipboard:** `Shift+Move`, `Ctrl+A`, `Ctrl+G`, `Ctrl+C`/`Ctrl+X`/`Ctrl+V` (with system clipboard + internal fallback).
- [x] **Undo / redo:** grouped `EditStack` (`Ctrl+Z` / `Ctrl+Shift+Z` / `Ctrl+Y`) with accurate `dirty` tracking across save points.
- [x] **Basic search:** chunk-aware KMP forward literal find (`Ctrl+F`) with echo-line prompt.
- [x] **Minimal configurable UI:** `UiConfig` / `UiLayout`, gutter (`NONE`/`ABSOLUTE`/`RELATIVE`), current-line highlight, scrollbar, mode line, reserved echo/minibuffer line.
- [x] **Core reliability & speed:** `BGRA8` surface, glyph cache, drained event loop (`gfx::poll`), Wayland Ctrl guard, `O1` default build, oracle + model + stress tests + standalone benchmark.

### Explicitly Out of Scope for `0.1`
- Multiple splits / windows and complex buffer management UI.
- Soft line wrapping, folding, and overlays.
- Syntax highlighting, Tree-sitter, and LSP.
- Regex and project-wide search.
- Multiple cursors.
- Full plugin ecosystem.

---

## 5. After `0.1` (Direction)

- **`0.2` — C3 ↔ LuaJIT boundary:** once `0.1` editing essentials are solid, embed LuaJIT, expose `cub_*` C ABI (`src/api.c3`), add `lua/init.lua`, and move keymaps/commands into LuaJIT.
- **Emacs core in LuaJIT:** `M-x` command registry, layered keymaps & chords, kill ring, multiple buffers & splits, minibuffer, hooks, major/minor modes, live reload.
- **Performance & richer editing:** regex search, overlays/highlights/folds (reusing SumTree ideas), anchors & multi-cursor, optional CoW snapshots for background tasks, GPU renderer if needed.

---

## 6. Current State (`v0.1.0`)

- [src/rope.c3](src/rope.c3): B-tree SumTree (`1024`/`16`, separate `LeafNode`/`InternalNode`, `load_bytes`, incremental summaries, delete merging, `line_to_byte`, `byte_to_line_col`, `char_index`, `char_to_byte`, `slice_alloc`, KMP `find`, `ChunkIter`).
- [src/utf8.c3](src/utf8.c3): UTF-8 encode/decode/validation and chunk-spanning `CharIter`.
- [src/buffer.c3](src/buffer.c3): `Buffer` (open/load/save/save_as, atomic POSIX save, undo/redo, selection, clipboard, search, UTF-8 cursor movement).
- [src/ui.c3](src/ui.c3): `UiConfig`, `default_ui_config()`, and `UiLayout`.
- [src/render.c3](src/render.c3): `BGRA8` software framebuffer, glyph cache, viewport clipping, horizontal skip, gutter, cursor, scrollbar, mode line, echo line.
- [src/fonts.c3](src/fonts.c3) + [csource/stb_truetype.h](csource/stb_truetype.h) + [csource/cub_fs.c](csource/cub_fs.c): font loading and POSIX file-mode/dir-fsync helpers.
- [src/main.c3](src/main.c3): `Editor` state, drained event loop, Wayland Ctrl guard, confirm-on-quit, prompts.
- [project.json](project.json): executable target `cub` (`opt: O1`).
- [test/](test) & [bench/](bench): unit, oracle, UTF-8, UI, input, and stress tests plus standalone benchmark.

---

## 7. Open Decisions
1. **Embedding model (`0.2`):** C3 executable embedding LuaJIT *(single Emacs-like binary)* vs. shared library loaded by `luajit`.
2. **Default keybindings:** classic Emacs (`C-x`, `C-s`, `M-x`), modal, or minimal defaults customized in Lua.
