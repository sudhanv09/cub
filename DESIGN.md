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
  - Inline UTF-8 byte arrays in leaves (`MAX_LEAF_BYTES = 16` for testing; raise to `512`–`1024` once tested).
  - Inline child pointers in internal nodes (`MAX_CHILDREN = 4` for testing; raise to `8`–`16`).
  - Cached `TextSummary` (`bytes`, `lines`) at every node for `O(log N)` offset and line lookups.
- **Canonical coordinates:** UTF-8 byte offsets internally.
- **Read path:** zero-allocation `ChunkIter` yields leaf slices in order for rendering and search.

---

## 4. `0.1` Scope — First Usable Editor

The goal of **`0.1`** is simple: **a pure-C3 editor you can actually open a text file in, edit safely, search, and save**—with a minimal, Emacs-like UI.

### Minimal UI (`0.1`)
- One clean window showing the active text buffer (no tabs, sidebars, icons, or toolbar clutter).
- Crisp monospace text with comfortable padding and a clear visible cursor.
- One-line status/mode line at the bottom (`filename`, dirty `*`, `line:col`, total lines).
- One-line echo area below it for transient messages (`"Saved"`, `"Not found"`, errors) and simple prompts (open/save/find).

### Must-Haves for `0.1`
1. **Text editing**
   - General `insert` at `point` (not just append).
   - `Backspace`, `Delete`, `Enter` (`'\n'`), and `Tab`.
   - Basic UTF-8 decoding (so non-ASCII text renders and navigates cleanly).
   - Multiline rendering + visible cursor.
2. **Cursor & navigation**
   - `Left` / `Right` / `Up` / `Down` (with preferred column when crossing short lines).
   - `Home` / `End` (line start/end), `PageUp` / `PageDown`, jump to start/end of buffer.
3. **Loading & saving**
   - Open a file from the command line (`cub path/to/file`) or open command.
   - Save and Save As.
   - Dirty indicator (`*`) and unsaved-changes guard on quit.
4. **Viewport & scrolling**
   - Vertical scrolling that keeps `point` visible (rendering from the first visible line via `line_to_byte`).
   - Horizontal scrolling or clipping for long lines.
   - Window resize handling.
5. **Selection & clipboard**
   - Basic selection (e.g. Shift+arrows or Emacs-style mark + move).
   - Cut, copy, and paste (with system clipboard).
6. **Undo / redo**
   - Simple edit-operation stack (grouped sensibly for typing runs) so mistakes are reversible.
7. **Basic search**
   - Forward literal find (chunk-aware across leaves), jumping to the next match.
8. **Minimal status bar & echo line**
   - Filename, dirty flag, `line:col`, total lines.
   - One-line echo area for feedback (`"Saved"`, `"Not found"`, errors).
9. **Core reliability**
   - `DString` oracle + invariant tests in `test/` for `TextBuf`.
   - Raise `MAX_LEAF_BYTES` / `MAX_CHILDREN` once tests pass.
   - Basic glyph cache so frame times stay flat while typing.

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

## 6. Current State

- [src/rope.c3](src/rope.c3): working mutable B-tree SumTree (`append`, `delete`, `len`, `free`, `ChunkIter`) with test constants `16` / `4`.
- [src/main.c3](src/main.c3): `900×600` software RGBA framebuffer, `gfx` window/event loop, single-line `draw_text` iterating `TextBuf` chunks.
- [src/fonts.c3](src/fonts.c3) + [csource/stb_truetype.h](csource/stb_truetype.h): font loading and per-glyph rasterization.
- [project.json](project.json): C3 executable config (currently still named `zz`, `opt: O0`).
- [test/](test): empty (ready for `TextBuf` oracle tests).

---

## 7. Open Decisions
1. **Embedding model (`0.2`):** C3 executable embedding LuaJIT *(single Emacs-like binary)* vs. shared library loaded by `luajit`.
2. **Default keybindings:** classic Emacs (`C-x`, `C-s`, `M-x`), modal, or minimal defaults customized in Lua.
