# `zz` — Design & Architecture Outline

A spiritual successor to Emacs built with **performance** and **simplicity** in mind: a small, fast **C3 core** paired with an extensible **LuaJIT** editing layer.

---

## 1. Vision & Goals

### Goals
- **Emacs spirit:** hackable, introspective, composable around *buffers, windows, commands, keymaps, modes, and hooks*.
- **Speed by default:** fast startup, low keystroke-to-pixel latency, and graceful behavior on large files and long lines.
- **Simplicity:** small, readable codebase with few abstractions and no hidden framework magic.
- **Clean separation:** mechanisms and performance-critical state live in C3; editing policy, UX, and extensions live in LuaJIT.
- **Learn from first principles:** build core pieces (`TextBuf`, rendering, search, editor loop) directly so every invariant and cost is understood.

### Non-Goals (for now)
- Elisp compatibility or emulating all of GNU Emacs's legacy internals.
- Bundling full IDE features (LSP, DAP, package manager) into the C3 core.
- Heavy GUI toolkit abstractions.
- Premature multithreading or GPU complexity before the single-threaded core feels fast and reliable.

---

## 2. Two-Layer Architecture

```text
+---------------------------------------------------------------+
|  LuaJIT Layer (Policy & Extensibility)                        |
|  - Keymaps & chords        - Major / minor modes & hooks      |
|  - Editing commands        - Kill ring, macros, workflows     |
|  - Config (init.lua)       - Minibuffer / echo / statusline   |
|  - Window layout policy    - User extensions / plugins        |
+------------------------------+--------------------------------+
                               |  Narrow, flat C ABI (zz_*)
                               |  (LuaJIT FFI + minimal bootstrap)
+------------------------------v--------------------------------+
|  C3 Core (Engine & Mechanism)                                 |
|  - TextBuf (B-tree SumTree) - Buffer registry & handles       |
|  - Undo records / anchors   - Chunk-aware search              |
|  - OS window & event loop   - Input, clipboard, filesystem IO |
|  - Font atlas / glyph cache - Frame rendering                 |
+---------------------------------------------------------------+
```

### Responsibility Split

| Concern | Owner | Why |
| :--- | :---: | :--- |
| Text storage (`TextBuf` SumTree) | **C3** | Tight memory layout, `O(log N)` edits/queries, zero GC pressure |
| Byte/line/column conversions | **C3** | Uses SumTree subtree summaries directly |
| Buffer lifetime & memory | **C3** | Predictable allocation, safe cleanup, no dangling Lua pointers |
| Fast literal / regex search | **C3** | Scans leaf chunks directly without crossing FFI per byte |
| Windowing, events, rendering, fonts | **C3** | Direct OS/framebuffer/GPU access and steady frame times |
| Undo storage (raw edit ops / snapshots) | **C3** | Compact, fast, tightly coupled to `TextBuf` |
| Cursor movement & editing *verbs* | **LuaJIT** | Easy to compose, customize, and rebind |
| Keymaps, chords, prefix keys | **LuaJIT** | Pure policy; trivial to inspect and override at runtime |
| Modes, hooks, themes, modeline | **LuaJIT** | Extensibility is the core of the Emacs experience |
| User config & plugins | **LuaJIT** | Live-reloadable without recompiling the core |

---

## 3. The C3 ↔ LuaJIT Boundary

Keeping this boundary clean prevents the editor from turning into a tangled monolith.

### Design Rules
1. **Narrow & coarse-grained API:** expose operations like `zz_buf_insert(id, pos, ptr, len)` or `zz_buf_line_to_byte(id, line)` — never call across the boundary per character or per pixel during rendering.
2. **Opaque handles, not raw pointers:** LuaJIT references buffers/views via integer handles (e.g. `uint32` / generational IDs). C3 validates handles and owns all allocations.
3. **Explicit ownership & errors:** pass `(const char* ptr, size_t len)` slices across the boundary; return explicit status codes (plus a last-error message) instead of letting faults cross FFI.
4. **C3 owns the event loop & render pass:**
   - C3 waits for input/events and dispatches structured events to LuaJIT.
   - LuaJIT resolves keymaps/commands and mutates core state through `zz_*` calls.
   - C3 renders the frame directly from core buffer/view state so rendering stays fast and decoupled.
5. **Self-documenting core:** register core primitives and Lua commands with names and docstrings so the editor can inspect itself (in the spirit of Emacs's `describe-*`).

### Illustrative Core API Surface (`zz_*`)
- **Lifecycle / App:** `zz_quit`, `zz_set_error_handler`, `zz_tick`
- **Buffers:** `zz_buf_create`, `zz_buf_destroy`, `zz_buf_len`, `zz_buf_line_count`, `zz_buf_insert`, `zz_buf_delete`, `zz_buf_slice`, `zz_buf_line_to_byte`, `zz_buf_byte_to_line_col`, `zz_buf_open`, `zz_buf_save`
- **Views / Cursors:** `zz_view_create`, `zz_view_set_buffer`, `zz_view_get_point`, `zz_view_set_point`, `zz_view_scroll_to`
- **Search:** `zz_buf_find` (forward/backward from offset, chunk-aware)
- **Undo:** `zz_buf_undo`, `zz_buf_redo`, `zz_buf_begin_tx`, `zz_buf_end_tx`
- **UI / Display:** `zz_set_status`, `zz_request_redraw`, `zz_clipboard_get`, `zz_clipboard_set`

*(Exact signatures will be finalized when starting Phase 2.)*

---

## 4. Core Domain Model

- **Buffer:** holds a `TextBuf` (SumTree), optional file path, dirty flag, line-ending/encoding info, undo history, and anchors/marks.
- **Anchor / Mark:** a position tied to a buffer (byte offset + left/right gravity so edits before/at the mark shift it predictably). Basis for cursors, selections, and Emacs-style marks.
- **View (Window):** a viewport onto a Buffer with its own scroll offset, cursor(s)/selection(s), and display dimensions. Multiple views can display the same buffer.
- **Command:** a named, documented LuaJIT action callable by keybinding, `M-x`-style prompt, or scripts.
- **Keymap & Mode:** key-sequence-to-command maps layered by global, major mode, and minor modes.
- **Hook:** named event lists (e.g. `buffer_open`, `buffer_save`, `after_change`, `mode_change`).
- **Overlay / Span *(later)*:** byte-range annotations (syntax highlights, diagnostics, folds, search matches) — ideally built on a reusable SumTree/interval structure.

---

## 5. Text Representation Strategy

- **Data structure:** mutable **B-tree SumTree** ([rope.c3](file:///home/sudhanv/personal/zz/src/rope.c3)).
  - Leaves store inline UTF-8 byte arrays (currently `MAX_LEAF_BYTES = 16` for testing; target `512`–`1024` bytes for real use).
  - Internal nodes store inline child pointers (currently `MAX_CHILDREN = 4` for testing; target `8`–`16`).
  - Every node caches a `TextSummary` (`bytes`, `lines`, expandable later with `chars`, `longest_line`, etc.).
- **Canonical coordinates:** **UTF-8 byte offsets** internally. Higher-level char/grapheme/visual-column movement sits on top of byte offsets.
- **Read path:** zero-allocation `ChunkIter` yields leaf slices in order (used by rendering and search—never flatten the whole buffer for routine drawing).
- **Future persistence option:** copy-on-write (CoW) refcounting can be added later if `O(1)` undo snapshots or background parsing/search threads are needed.

---

## 6. Current State

As of this outline:
- [src/rope.c3](file:///home/sudhanv/personal/zz/src/rope.c3): working mutable B-tree SumTree with `append`, `delete`, `len`, `free`, and `ChunkIter` (small test constants `16` / `4`).
- [src/main.c3](file:///home/sudhanv/personal/zz/src/main.c3): `900×600` software RGBA framebuffer, `gfx` window/input loop, single-line `draw_text` iterating `TextBuf` chunks with cross-leaf kerning.
- [src/fonts.c3](file:///home/sudhanv/personal/zz/src/fonts.c3) + [csource/stb_truetype.h](file:///home/sudhanv/personal/zz/csource/stb_truetype.h): font loading and per-glyph rasterization.
- [project.json](file:///home/sudhanv/personal/zz/project.json): C3 executable target `zz` (`opt: O0` during early dev).
- [test/](file:///home/sudhanv/personal/zz/test): empty (ready for `DString` oracle tests).

---

## 7. Phased Roadmap

### Phase 0 — Solidify `TextBuf`
- Upgrade `append_node` to general `insert_node(node, offset, chars)`.
- Implement `line_to_byte(line)` and `byte_to_line_col(byte_pos)`.
- Add `DString` oracle + invariant tests in `test/` (uniform leaf depth, exact summaries, byte equality across 10k+ random ops).
- Add adjacent-node merging on delete (keep tree compact after large deletions).
- Add UTF-8-safe split boundaries (never split mid-codepoint).
- Raise `MAX_LEAF_BYTES` (`512`–`1024`) and `MAX_CHILDREN` (`8`–`16`) after tests pass.

### Phase 1 — Minimal Usable C3 Editor
- Add `point` cursor + arrow key navigation (`Left`, `Right`, `Up`, `Down`, `Home`, `End`).
- Support `Enter` (`'\n'`) and multiline rendering in `draw_text`.
- Render a visible cursor and start rendering from the first visible line via `line_to_byte`.
- Add basic glyph caching (avoid re-rasterizing every glyph every frame).
- Add file open/save and basic undo/redo transaction log.
- Verify performance with `-O` builds and a large test file (e.g. 10+ MB).

### Phase 2 — Introduce LuaJIT & Core Boundary
- Embed LuaJIT inside the C3 host executable (or link via a thin C shim).
- Introduce a clean C ABI layer (`src/api.c3` exporting `zz_*` symbols).
- Add `lua/` runtime with `ffi.cdef` bindings and a minimal `init.lua`.
- Route key events through LuaJIT keymaps → commands → `zz_*` core calls.

### Phase 3 — Emacs Fundamentals in LuaJIT
- Command registry + interactive `M-x`-style prompt.
- Layered keymaps (global, major mode, minor mode) + multi-key chords.
- Multiple buffers, splits/windows, buffer switching.
- Mark/region, kill ring, incremental search, minibuffer/echo area, statusline.
- Hooks and live config reload.

### Phase 4 — Performance & Advanced Features
- Chunk-aware literal & regex search.
- Anchors / multiple cursors.
- Overlays / text properties (syntax highlighting, diagnostics, folds).
- Optional: CoW SumTree snapshots for background search/parsing/Tree-sitter.
- Optional: GPU renderer if software rasterization becomes a bottleneck.

---

## 8. Planned Repository Layout

```text
zz/
├── DESIGN.md          # This document
├── project.json       # C3 build configuration
├── src/               # C3 core engine
│   ├── main.c3        # Entry point, window/event loop, renderer (splits as it grows)
│   ├── rope.c3        # SumTree TextBuf & ChunkIter
│   ├── fonts.c3       # stb_truetype bindings & font/glyph cache
│   └── api.c3         # (Phase 2) C ABI (zz_*) exposed to LuaJIT
├── csource/           # C dependencies (stb_truetype, etc.)
├── lua/               # (Phase 2) LuaJIT editor layer
│   ├── init.lua       # Bootstrap & user entry point
│   ├── ffi.lua        # zz_* FFI declarations & thin idiomatic wrappers
│   ├── commands.lua   # Command registry & built-in commands
│   ├── keymap.lua     # Keymaps, chords, dispatch
│   └── modes/         # Major/minor modes
├── lib/               # External libraries (e.g. LuaJIT headers/libs when added)
└── test/              # Oracle & unit tests for TextBuf and core
```

---

## 9. Open Decisions to Revisit

1. **Embedding model:** C3 executable embedding LuaJIT *(single binary, Emacs-like)* vs. C3 shared library loaded by `luajit`.
2. **FFI vs. Lua C API:** pure LuaJIT FFI for speed/simplicity with a tiny Lua C API bootstrap for hosting/error reporting.
3. **Undo model:** Emacs-style operation log / undo tree vs. copy-on-write SumTree snapshots.
4. **Renderer longevity:** how long to keep the software RGBA framebuffer before evaluating a GPU backend.
5. **Default UX paradigm:** classic Emacs chords (`C-x`, `C-c`, `M-x`), modal, or unopinionated base with presets in Lua.
