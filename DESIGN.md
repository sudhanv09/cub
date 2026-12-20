# `cub` — Design & Goals

A spiritual successor to Emacs: **simple, fast, and extensible** by principle.

`cub` separates a small **C3 core** (engine & mechanism) from a **LuaJIT layer** (editing policy & extensibility). This document records the architecture, the rules of the boundary between the two, and where the editor is going.

---

## 1. Principles & Intent

- **Emacs spirit:** hackable, introspective, and built around simple composable primitives: *buffers, point/mark, commands, keymaps, hooks*, later modes.
- **Performance by default:** fast startup, low keystroke-to-pixel latency, and smooth behavior on large files.
- **Simplicity first:** keep the codebase small, readable, and free of unnecessary abstractions.
- **Learn from first principles:** build core pieces cleanly so every invariant and performance cost is understood.

### Non-Goals (for now)
- Elisp compatibility or replicating GNU Emacs's legacy internals.
- Bundled IDE bloat (LSP, DAP, package manager) in the core.
- Premature GPU/multithreading/toolkit complexity before editing feels great.

---

## 2. The C3 ↔ Lua Boundary

> If it has a name a user might rebind or replace, it is Lua. If it is a data structure, an OS handle or a pixel, it is C3.

**Every edit starts in Lua.** Keys, mouse and commands reach the text through Lua, so Lua runs its own hooks around its own core calls. C3 never calls back into Lua while Lua is calling it.

```text
OS events ─▶ C3: drain + normalize ─(one pcall per event)─▶ Lua: everything with a name
                                                                │ FFI calls (cub_*)
render ◀── C3: draws from state Lua has set ◀── C3: text · files · platform · pixels
```

| C3 owns four things | Lua owns everything else |
| :--- | :--- |
| **Text:** the tree, insert/delete, line/column/char queries, `find`, reading byte ranges | Command loop, keymaps, dispatch, all commands |
| **Files:** load, atomic write, stat, directory listing | Undo (log, grouping, dirty tracking), kill ring, mark ring |
| **Platform:** window, normalized events, clipboard, timer, title, quit | Point, mark, goal column, scroll, motions, word/line/indent logic |
| **Pixels:** fonts, glyph cache, drawing from view state + settings, pixel → position | Prompts (coroutines), hooks, settings, `init.lua` |

### ABI rules
1. **One entry:** C3 calls Lua only at startup and through one `lua_pcall` of the global `cub_dispatch(ev)` per event. A Lua error goes to the echo line; the editor keeps running. If startup fails so that `cub_dispatch` is missing, closing the window still quits.
2. **Strings:** Lua → C3 is a borrowed `(ptr, len)` valid for the call only. C3 → Lua copies into a buffer Lua provides: `cub_buf_read` fills exactly `len` bytes; variable-size results (clipboard, directory listing) take `(out, cap)` and return the full size, so Lua grows its buffer and calls again until it fits. Neither side holds or frees the other's memory.
3. **Handles and status:** buffers and views are integer ids; positions are `int64_t` UTF-8 byte offsets; functions return status codes (`CUB_OK = 0`, negative `CUB_E_*`). No C3 fault or Lua error crosses the ABI.
4. **No Lua while rendering:** C3 draws only from state Lua has set (view state, settings, echo and mode-line text, highlight ranges).

The ABI types and the full function list live in [src/api_types.c3](src/api_types.c3). The `ffi.cdef` is hand-written in [lua/core.lua](lua/core.lua); [test/lua/test_abi.lua](test/lua/test_abi.lua) calls every declared function and checks struct sizes, so a signature mismatch fails loudly. `core.lua` is the only Lua file that touches `ffi.C`; it converts `int64_t` with `tonumber()` and turns status codes into `nil, err`.

### Decisions
| Topic | Decision |
| :--- | :--- |
| Embedding | One `cub` binary; LuaJIT vendored and statically linked. `lua/*.lua` compiled in with `$embed`; `~/.config/cub/init.lua` loaded on top. Exported C3 functions resolve through `ffi.C` (`-Wl,--export-dynamic`). |
| View state | Lua owns point, mark, goal column and scroll per view and pushes them to C3 (`cub_view_set`) when they change. The API is multi-buffer shaped (ids everywhere) although `0.2` has one buffer and one view. |
| Undo | Entirely Lua: one step per command, typed runs merged (up to 20 characters, split at whitespace changes), dirty = undo position ≠ saved position. |
| Prompts | Lua coroutines (`local path = prompt.read("open")`) with an exclusive keymap pushed on the keymap stack; no nested C loops. Every command runs in a pooled coroutine so it may prompt. |
| Keymaps | Nested tables, so prefix keys (`C-x C-s`) work. `0.1` CUA bindings stay the defaults; each command module binds its own keys (`lua/bindings.lua` lists the modules). |
| Key events | A keystroke may arrive as a KEY and a TEXT event in either order (X11 vs Wayland); `keymap` de-duplicates them. AltGr is not Alt: it produces text and never Meta bindings. |
| Words | A word is a run of letters, digits, `_` and any non-ASCII character (`config.word_char`). |
| Clipboard + kill ring | Copy and kills push to the ring and the system clipboard; paste prefers the system clipboard when it changed outside cub. |
| Font | `config.font_path`, else `fc-match monospace`. A file that is not a valid font is rejected before parsing and the previous font keeps drawing. |

---

## 3. Text Representation

- **Data structure:** mutable **B-tree SumTree** ([src/rope.c3](src/rope.c3)).
  - Separate `LeafNode` (`MAX_LEAF_BYTES = 1024`) and `InternalNode` (`MAX_CHILDREN = 16`) structs sharing a compact `inline Node` header.
  - Bottom-up bulk loading (`load_bytes`), incremental delta leaf summary updates, and adjacent-sibling merging on delete.
  - Cached `TextSummary` (`bytes`, `lines`, `chars`) at every node for `O(log N)` offset, line, and UTF-8 character lookups; newline counting uses 8-byte SWAR.
- **Canonical coordinates:** UTF-8 byte offsets internally, with shared UTF-8 helpers ([src/utf8.c3](src/utf8.c3)) and `CharIter` handling sequences across leaf boundaries.
- **Read path:** zero-allocation `ChunkIter` (`iter` / `iter_from`) yields leaf slices in order for rendering, saving, and chunk-aware search (forward KMP; backward search scans growing windows before the start position).

---

## 4. Source Map

**C3 core** ([src/](src))

| File | Role |
| :--- | :--- |
| `app.c3` | `main`: window mode and `--batch` headless mode, event loop, render |
| `events.c3` | Drains and normalizes gfx events into `CubEvent` (KEY/TEXT/mouse/scroll/resize/close/timer/focus) |
| `lua.c3`, `lua_embed.c3` | `LuaRt`: LuaJIT state, embedded module loader, startup, one `pcall` per event |
| `api_types.c3` | ABI types, status codes, rules and the full function list |
| `api_text.c3`, `api_sys.c3`, `api_ui.c3` | The `cub_*` exports: text and files, platform, pixels and views |
| `rope.c3`, `utf8.c3` | `TextBuf` SumTree and UTF-8 helpers |
| `fileio.c3` | Atomic write (`mkstemp` + `fsync` + `rename` + dir `fsync`, symlinks resolved, mode kept or set) |
| `render.c3`, `fonts.c3`, `ui.c3` | Software renderer (BGRA8, glyph cache, tab stops, gutter, highlights, mode and echo lines), fonts, `UiConfig` |

**Lua layer** ([lua/](lua)); each file documents its API in its header.

| Module | Role |
| :--- | :--- |
| `core` | `ffi.cdef` and thin wrappers (`core.buf`, `core.file`, `core.sys`, `core.ui`) |
| `main`, `init`, `config` | `cub_dispatch`, startup order, settings |
| `buffer`, `view`, `edit`, `undo` | Buffers, per-view point/mark/scroll, the only mutation path (markers, change hooks), undo |
| `keymap`, `commands`, `prompt`, `hooks`, `timer`, `echo` | Key notation and keymap stack, command loop (coroutines), prompts, hooks, timers, echo line |
| `cmd/*` | Commands: `basic`, `indent`, `kill`, `word`, `line`, `search`, `nav`, `files` |

---

## 5. Testing & Performance

- `c3c test`: tree oracle and model tests, UTF-8, renderer, ABI and stress tests (atomic save, symlinks, permissions).
- `./build/cub --batch test/lua/test_*.lua`: headless Lua tests drive the real `cub_dispatch` with synthetic events; they cover every command and the `0.1` behaviors. The suite also passes with tiny tree nodes (16-byte leaves, 4 children) to exercise splits and merges.
- [bench/bench.c3](bench/bench.c3) measures the core; [bench/dispatch.lua](bench/dispatch.lua) the keystroke path.

Measured for `0.2` (10 MB document, JIT on): one keystroke costs 3–5 µs through Lua, against 0.5–1.1 µs in the pure-C3 `0.1`. The C3 core itself got faster (typing 847 → 279 ns, line lookups ~40% faster) and frame time is unchanged (0.1–1.6 ms per frame), so the Lua cost is well under 1% of keystroke-to-pixel latency. Lua startup adds about 10 ms; `fc-match` 20–30 ms when no `font_path` is set.

---

## 6. History

- **`0.1` (`v0.1.0`):** a pure-C3 single-buffer editor: SumTree text, full UTF-8, undo/redo, crash-safe atomic save, selection and system clipboard, forward search, configurable minimal UI (gutter, current line, scrollbar, mode and echo lines).
- **`0.2` (`v0.2.0`):** the same editor rebuilt as a C3 core plus LuaJIT. All `0.1` features moved to Lua with the bindings unchanged, plus word editing, indentation (real tab stops, auto-indent, indent/dedent, trim on save), line editing, backward and smart-case search with highlights, query-replace, go to line, brackets, paragraphs, a mark ring, recenter, open file with completion, revert, disk-change detection, autosave and recovery, a kill ring, and a user `init.lua`.

---

## 7. Next

- **`0.3`:** mouse click, drag and selection (the ABI already carries mouse events and pixel → position); multiple buffers; `M-x` over the command registry.
- **Later:** splits, major/minor modes, syntax highlighting, regex search, soft wrap, a cache for cursor x on very long lines, faster gfx startup (lazy standard cursors).
