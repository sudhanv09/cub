# `cub` — Design & Goals

A spiritual successor to Emacs: **simple, fast, and extensible** by principle.

`cub` separates a small **C3 core** (engine & mechanism) from a **LuaJIT layer** (editing policy & extensibility). This document records the architecture, the rules of the boundary between the two, and where the editor is going.

---

## 1. Principles & Intent

- **Emacs spirit:** hackable, introspective, and built around simple composable primitives: *buffers, windows, point/mark, commands, keymaps, modes, variables, faces, hooks*.
- **Performance by default:** fast startup, low keystroke-to-pixel latency, and smooth behavior on large files.
- **Simplicity first:** keep the codebase small, readable, and free of unnecessary abstractions.
- **Learn from first principles:** build core pieces cleanly so every invariant and performance cost is understood.

### Non-Goals (for now)
- Elisp compatibility or replicating GNU Emacs's legacy internals.
- Bundled IDE bloat (DAP, package manager) in the core.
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
| **Text:** the tree, insert/delete, line/column/cluster stepping, display width, `find`, reading byte ranges | Buffers, window split tree, real minibuffer, modes, variables |
| **Files:** load, atomic write, stat/lstat, readlink, NUL-separated dir listing, no-overwrite rename, streamed copy, mkdir/rmdir, chmod, symlink, touch, uid/gid lookup | Command loop, layered keymaps, `M-x`, `describe-*` introspection, Dired & wdired |
| **Platform:** window, normalized events, clipboard, timer, title, quit | Undo (log, grouping, dirty tracking), kill ring, mark ring |
| **Pixels:** fonts, glyph cache, rect-clipped multi-view drawing, faces & span composition, pixel → position | Prompts (coroutines), decoration namespaces, hooks, settings, `init.lua` |

### ABI rules
1. **One entry:** C3 calls Lua only at startup and through one `lua_pcall` of the global `cub_dispatch(ev)` per event. A Lua error goes to the echo line; the editor keeps running. If startup fails so that `cub_dispatch` is missing, closing the window still quits.
2. **Strings:** Lua → C3 is a borrowed `(ptr, len)` valid for the call only. C3 → Lua copies into a buffer Lua provides: `cub_buf_read` fills exactly `len` bytes; variable-size results (clipboard, directory listing) take `(out, cap)` and return the full size, so Lua grows its buffer and calls again until it fits. Neither side holds or frees the other's memory.
3. **Handles and status:** buffers and views are generational `int64_t` ids (`(gen << 16) | (slot + 1)`, so freed handles never alias new ones); positions are `int64_t` UTF-8 byte offsets; functions return status codes (`CUB_OK = 0`, negative `CUB_E_*`). No C3 fault or Lua error crosses the ABI.
4. **No Lua while rendering:** C3 draws only from state Lua has set (active view list, rects, view states, settings, faces, visible spans, per-view mode lines, prompts, echo text).

The ABI types and the full function list live in [src/api_types.c3](src/api_types.c3). The `ffi.cdef` is hand-written in [lua/core.lua](lua/core.lua); [test/lua/test_abi.lua](test/lua/test_abi.lua) calls every declared function and checks struct sizes, so a signature mismatch fails loudly. `core.lua` is the only Lua file that touches `ffi.C`; it converts `int64_t` with `tonumber()` and turns status codes into `nil, err`.

### Decisions
| Topic | Decision |
| :--- | :--- |
| Embedding | One `cub` binary; LuaJIT vendored and statically linked. `lua/*.lua` compiled in with `$embed`; `~/.config/cub/init.lua` loaded on top. Exported C3 functions resolve through `ffi.C` (`-Wl,--export-dynamic`). |
| Multi-buffer & naming | MRU buffer registry in Lua (`*scratch*`, `*Messages*`, `*Help*`, `*Buffer List*`), read-only enforcement in `edit.lua`, Emacs uniquify basename disambiguation (`file.lua<cmd>`). |
| Windows & layout | Lua owns the binary split tree and computes pixel rects `(x, y, w, h)` from `cub_ui_metrics`; C3 clips and renders a flat ordered list of rect-scoped views (`cub_ui_set_views`), caches `point_x` incrementally with 256-byte checkpoints, and expands `%l`/`%c`/`%L`/`%%` mode-line tokens at draw time so Lua only pushes mode-line templates when buffer metadata changes. |
| Minibuffer | Real `Buffer` + bottom `View` with a C3-rendered read-only prompt prefix (`cub_view_set_prompt`) so byte `0` is always user input. Nestable via a coroutine session stack; `prompt.lua` delegates to `minibuffer.lua`. |
| Completion | Three layers: sources (`completion_sources.lua`), matching styles and the completion step (`completion.lua`), and the `*Completions*` window (`completion_list.lua`). Prompts opt in with `prompt.read(label, { source = src })`. |
| Faces & decorations | C3 stores `CubFace` (`MAX_FACES = 256`, per-attribute presence flags, underline/wavy/inverse/extend) and per-view `CubSpan` (`{start, end, face, priority}`, sorted stably, `MAX_OVERLAP = 32`, composed only at span boundaries). Region sits at fixed priority 100; current-line highlight below all spans. Lua `decor.lua` owns unlimited named namespaces (per-line buckets + multi-line list, `after_change` shift/drop/`on_invalidate`, 32-overlap cap, visible-line slicing). |
| Keymaps & modes | Layered lookup: overlay stack (minibuffer/transient) → buffer minor-mode maps → major-mode map → user `keymap.global` → preset (`emacs` default, `cua` opt-in). US shifted Ctrl/Alt symbols (`M-<`, `M->`, `M-%`, `C-_`) resolve cleanly. Reverse lookup (`where_is`), `active_bindings`, `read_key_sequence`, and 100-entry lossage ring power `C-h` introspection. |
| Variables & config | `defcustom`-style `vars.lua` registry (types, defaults, docs, source location, buffer-local overrides). `cub.config` is a metatable proxy over `vars` so `init.lua` stays concise while every setting is validated and inspectable via `C-h v`. |
| Undo | Entirely Lua: one step per command across all modified buffers (`undo.take_touched`), typed runs merged (up to 20 characters, split at whitespace changes), runs of backspace / forward delete likewise (split at newlines and point moves), oldest steps dropped beyond `undo_limit` bytes, undone steps and their reversals stay in the history once you edit, undo in region reverts the newest step inside the region, dirty = text state ≠ saved state. |
| Key events | A keystroke may arrive as a KEY and a TEXT event in either order (X11 vs Wayland); `keymap` de-duplicates them. AltGr is not Alt: it produces text and never Meta bindings. |
| Protected ranges & Dired | `edit.protect` maintains marker-backed read-only ranges so `wdired` allows editing only filenames and symlink targets while keeping columns read-only. Dired listings are built directly in Lua from C3 `lstat` with customizable column/sorter/filter registries, single-line incremental mark/hide updates, and cycle-safe batch renames with open-buffer path updates. |
| Mouse | `mouse.lua` hit-tests tabs, the minibuffer row, scrollbars, split dividers and window rects: left click selects the window and places point (`cub_view_pos_at`), double/triple click select words/lines, drags select, resize splits or scroll, clicks follow `*Help*` links and pick completions, middle click yanks the primary selection, the wheel scrolls the hovered window. A pointer move with no button only sets the pointer shape (no hooks, sync or redraw). `desktop.c3` supplies what `std::gfx` lacks: pointer shapes and the primary selection on Wayland and X11. |
| Windowing & font | Built with `std::gfx` Wayland + X11 fallback (`WAYLAND` feature). Fonts live in a reference-counted table and families map bold / italic to a font (`lua/fonts.lua` resolves them with `fc-match`); glyphs are cached per (font, size) and missing ones come from a per-family fallback chain. All layout uses the main font's advances. Invalid fonts are rejected before `stb_truetype` parsing and the previous font keeps drawing; scaled metrics clamp to `>= 1`. |

---

## 3. Text Representation

- **Data structure:** mutable **B-tree SumTree** ([src/rope.c3](src/rope.c3)).
  - Separate `LeafNode` (`MAX_LEAF_BYTES = 1024`) and `InternalNode` (`MAX_CHILDREN = 16`) structs sharing a compact `inline Node` header.
  - Bottom-up bulk loading (`load_bytes`), incremental delta leaf summary updates, and adjacent-sibling merging on delete.
  - Cached `TextSummary` (`bytes`, `lines`, `chars`) at every node for `O(log N)` offset, line, and UTF-8 character lookups; newline counting uses 8-byte SWAR.
- **Canonical coordinates:** UTF-8 byte offsets internally. Stepping, deletion and word motion use **grapheme clusters** (UAX #29) via [src/grapheme.c3](src/grapheme.c3): `TextBuf.next_char_boundary` / `prev_char_boundary` / `cluster_start` walk clusters with bounded context, `ClusterIter` yields each cluster (first codepoint, byte range, display cells) and `CharIter` handles sequences across leaf boundaries. A malformed sequence is one unit per byte, so invalid UTF-8 stays navigable.
- **Display width:** one generated table, [src/unicode_tables.c3](src/unicode_tables.c3), packs the Grapheme_Cluster_Break class, InCB state, Extended_Pictographic and the display cells of every codepoint above ASCII; ASCII answers from a constant fast path and never touches the table. Width is 2 for East Asian Wide/Fullwidth and emoji presentation, 0 for combining marks, joiners, variation selectors and skin-tone modifiers, 1 otherwise; a flag pair is 2 cells and a ZWJ emoji sequence is its first glyph's 2 cells. The table is generated by [scripts/gen_unicode.py](scripts/gen_unicode.py) from the official UCD (currently Unicode 17.0.0), which also copies `GraphemeBreakTest.txt` into `test/data/`; regenerate with `python3 scripts/gen_unicode.py [UCD_DIR]`. The same cells drive drawing, cursor and selection width, `point_x`, `pos_at`, wrapping, `display_column`, `View:column` / `View:pos_at_column`, rectangles, tab stops and the fill column, so C3 and Lua cannot disagree. Not supported: shaping, right-to-left text and colour emoji; a ZWJ sequence draws its first glyph in two cells but still moves and deletes as one.
- **Read path:** zero-allocation `ChunkIter` (`iter` / `iter_from`) yields leaf slices in order for rendering, saving, and chunk-aware search (forward KMP; backward search scans growing windows before the start position).

---

## 4. Source Map

**C3 core** ([src/](src))

| File | Role |
| :--- | :--- |
| `app.c3` | `main`: window mode and `--batch` headless mode, event loop, render |
| `events.c3` | Drains and normalizes gfx events into `CubEvent` (KEY/TEXT/mouse/scroll/resize/close/timer/focus) |
| `desktop.c3` | Pointer shapes and the primary selection, inside the `std::gfx` Wayland and X11 backends |
| `lua.c3`, `lua_embed.c3` | `LuaRt`: LuaJIT state, embedded module loader, startup, one `pcall` per event |
| `api_types.c3` | ABI types, generational handle tables, status codes, rules and the full function list |
| `api_text.c3`, `api_sys.c3`, `api_ui.c3` | The `cub_*` exports: text and filesystem operations, platform, pixels/views/faces/spans |
| `csource/cub_fs.c` | Portable POSIX filesystem helpers (`lstat`, `readlink`, `renameat2`/no-overwrite rename, streamed copy, `mkdir`/`rmdir`, `chmod`, `symlink`, `touch`, `getpwuid`/`getgrgid`) |
| `rope.c3`, `utf8.c3`, `grapheme.c3`, `unicode_tables.c3` | `TextBuf` SumTree, UTF-8 helpers, grapheme clusters and display width, generated Unicode tables |
| `spans.c3` | `SpanSet`, overlap validation (`<= 32`), `SpanCursor` boundary-only face composition |
| `fileio.c3` | Atomic write (`mkstemp` + `fsync` + `rename` + dir `fsync`, symlinks resolved, mode kept or set) |
| `render.c3`, `fonts.c3`, `ui.c3` | Software renderer (BGRA8, glyph cache, rect-clipped multi-view drawing, spans, underlines, dividers, prompts, per-view mode lines), SFNT-validated fonts, `UiConfig` & `UiLayout` |

**Lua layer** ([lua/](lua)); each file documents its API in its header.

| Module | Role |
| :--- | :--- |
| `core` | `ffi.cdef` and thin wrappers (`core.buf`, `core.file`, `core.sys`, `core.ui`) |
| `main`, `init`, `mouse`, `smooth_scroll`, `vars`, `config` | `cub_dispatch`, startup order (`cub DIR` support), mouse hit-testing/drag/scroll, frame-paced smooth scrolling, variable registry, `cub.config` proxy |
| `buffer`, `window`, `view`, `edit`, `undo` | Multi-buffer MRU registry, window split tree, per-view state, read-only & protected-range mutation funnel, multi-buffer undo |
| `fold`, `narrow` | Per-view code folding (provider registry, marker/delimiter/indent providers, search reveal) and per-buffer marker-tracked narrowing (`C-x n n`/`w`) |
| `dired`, `fileops` | Directory listing core (columns/sorters/filters, single-line mark/hide updates, faces) and recursive/EXDEV-safe file operations |
| `faces`, `decor` | Named faces & theme sync, priority-based decoration namespaces & visible-range slicing |
| `modes`, `keymap`, `commands`, `minibuffer`, `prompt`, `hooks`, `timer`, `echo` | Major/minor modes, layered keymaps & introspection, coroutine command loop & `C-u` prefix arg, real nestable minibuffer, hooks (`run` + `run_filter`), timers, echo + `*Messages*` |
| `bindings`, `keys/{emacs,cua}` | Swappable Emacs (default) and CUA (opt-in) keymap presets |
| `cmd/*` | Commands: `basic`, `indent`, `kill`, `word`, `line`, `search`, `nav`, `files`, `buffers`, `windows`, `help`, `dired`, `wdired`, `wrap`, `scroll_modes` |

---

## 5. Testing & Performance

- `c3c test`: SumTree oracle and stress tests, UTF-8 and grapheme-cluster tests (the official `test/data/GraphemeBreakTest.txt` checked forward and backward from every byte position, width/column/wrap tests, a random-edit oracle against a plain cluster reference), span composition/overlap tests, multi-view/clipping/prompt/face renderer tests, Unicode golden images with a pixel-level mark-placement test, ABI coverage and all embedded headless Lua tests.
- `./build/cub --batch test/lua/test_*.lua`: 37 headless Lua test suites driving the real `cub_dispatch` with synthetic events across every module and command.
- [bench/bench.c3](bench/bench.c3) measures the C3 core; [bench/dispatch.lua](bench/dispatch.lua) measures the full Lua keystroke path on a 10 MB document.

Measured for `0.4` (10 MB document, JIT on): `Right` **1.5 µs/op**, `Down` **2.4 µs/op**, normal typing **2.5 µs/key**, typing 100k chars onto one line **2.3 µs/op**, `Backspace` 50k chars on that line **4.1 µs/op**; Dired on a **10,000-entry directory**: `open` **43 ms**, `refresh` **41 ms**, `set_mark` **0.16 ms**.

---

## 6. History

- **`0.1` (`v0.1.0`):** a pure-C3 single-buffer editor: SumTree text, full UTF-8, undo/redo, crash-safe atomic save, selection and system clipboard, forward search, configurable minimal UI.
- **`0.2` (`v0.2.0`):** rebuilt as a C3 core plus LuaJIT. All `0.1` features moved to Lua with word/line/indent editing, backward & smart-case search, query-replace, mark/kill rings, autosave/recovery, and user `init.lua`.
- **`0.3` (`v0.3.0`):** multi-buffer registry (`*scratch*`, `*Messages*`, `*Help*`, `*Buffer List*`, Emacs uniquify naming, read-only), binary split windows with rect-clipped multi-view rendering, real nestable minibuffer, priority-based faces & decorations (`spans.c3`, `faces.lua`, `decor.lua`), major/minor modes, layered keymaps with shifted Ctrl/Alt resolution, `defcustom`-style `vars.lua` registry, Emacs default bindings (CUA opt-in), Emacs `C-s`/`C-r` isearch, `C-u` prefix arguments, `M-x`, and full `C-h` introspection.
- **`0.4` (`v0.4.0`):** C3 filesystem ABI (`lstat`, `readlink`, no-overwrite `rename`, streamed `copy`, `mkdir`/`rmdir`, `chmod`, `symlink`, `touch`, user/group names) + `CUB_VIEW_HIDE_CURSOR`, native customizable **Dired** (`dired-mode`, 48 commands, DWIM other-window copy/rename, single-line incremental marks/hide, 10k-entry listings in ~43 ms), **wdired** (`C-x C-q` inline batch renaming backed by `edit.protect` read-only ranges, conflict detection, `*Dired Plan*` preview, cycle-safe temp renames), true multi-buffer `find-file` (`C-x C-f`, `C-x 4 f/b/d`), live font zoom (`C-x C-+`/`C--`/`C-0`), basic mouse support (`mouse.lua`), and native Wayland + X11 windowing.

---

## 7. Next

- **`0.5` (Base Completions & Subprocesses):** async subprocesses & I/O events in C3 (unlocking Dired shell commands, diff, grep).
- **`0.6+` (Vertico / Orderless / Consult / Marginalia / Corfu & LSP):** anchored row panels & inline virtual text in C3; native Vertico/Orderless/Consult/Marginalia/Corfu/Embark completion stack; vendored `lua-cjson`, edit journal, UTF-16 positions, and multi-server LSP client.
- **Later:** tree-sitter / semantic syntax highlighting, regex search, proportional font families.

---

## 8. Visual Row Model (0.4.6)

To unify rendering, hit-testing, cursor placement, visual motion, folding, narrowing, and smooth sub-row scrolling, each `UiView` caches a **viewport-only `VisualRow[]` list** that serves as the single source of truth for `draw_view`, `cub_view_pos_at`, `cub_view_point_x`, cursor/selection geometry, gutter numbering, visual motion, and scrolling.

- **`VisualRow` layout:** `line`, `byte_start`, `byte_end`, `y_top`, `height`, `baseline`, `is_first`, `is_last`, `is_folded`, `fold_end_line`. Each row carries its own `height` and `baseline` (equal to `line_h` and `ascent_px` in `0.4.6`), ready for per-face `scale` in `0.4.7` without reworking row geometry or scrolling.
- **Cache validity:** `ensure_rows` rebuilds the viewport list only when the buffer handle, buffer edit counter (`text.edits`), `layout_gen`, view rect/flags, view state, folds generation, or narrow range changes.
- **Scroll anchor `(scroll_line, scroll_row_byte, scroll_y_px)`:**
  - `scroll_line`: 0-based logical line.
  - `scroll_row_byte`: byte offset within `scroll_line` where the top visual row starts (`>= 0`).
  - `scroll_y_px`: sub-row pixel offset inside that top visual row (`>= 0`).
  - Viewport drawing and hit-testing clip smoothly at `clip_text` / `clip_gutter` / `clip_line`, so `scroll_y_px` scrolls pixel-by-pixel cleanly across row boundaries.
- **Bounded, canonical wrap on giant lines:** when `wrap == 1`, lines longer than `WRAP_SEG_BYTES = 4096` are partitioned from `line_start` into fixed canonical segments snapped to grapheme-cluster starts (using `snap_utf8_start`, which never splits a cluster and treats each byte of invalid UTF-8 as its own unit). Each segment wraps independently so row breaks depend only on `(line_start, line_end, wrap_w, layout_gen, tab_width)` and never on the query position, while keeping every frame, scroll, and motion query bounded to `<= 4 KiB`. A per-view `WrapCache` records row-start checkpoints inside the active segment and invalidates on any edit, `line_end`, width, `layout_gen`, or `tab_width` change. A row never splits a cluster or a wide character; a cluster wider than the row still advances whole. On `visual_line_bounds`, word-wrapped rows ending with whitespace stop on the trailing space (keeping `C-e` idempotent); hard-split words return the full `row_end`.
- **Per-view `tab_width`:** `CubViewState.tab_width` (`0` = global `cfg.tab_width`, `> 0` = per-view override) drives rendering, `point_x`, `pos_at`, mode-line `%c`, and wrapping independently per view, and is included in `RowCacheKey`, `WrapCache`, and `PointXCache`.
- **Unwrapped fast path & `scroll_x` skipping:** when `wrap == 0`, row construction does not scan characters (`line_to_byte` only, O(visible lines)). When scrolled horizontally (`scroll_x > 0`), off-left text in `draw_view` and `pos_in_line` is skipped via checkpoints so scrolling deep into a 10 MB unwrapped line stays fast.
- **Per-view folds (`CubFoldRange`):** sorted, coalesced (overlapping/nested ranges merged) `[start_line, end_line]` intervals per view. Lines `start_line + 1 .. end_line` are hidden; `start_line` remains visible and renders `" ..."` after the end of its last visual row in `CUB_FACE_FOLD` (fallback `gutter_fg`).
- **Per-view narrowing (`[narrow_start, narrow_end]`):** byte range limiting what a view exposes. Viewport rows, gutter/line visibility, `pos_at`, scrollbar, and mode-line `%p`/`%L` are all clamped to the narrowed range.
- **O(1) scrollbar:** thumb height and position are computed from logical (unfolded, narrowed) lines in O(1), independent of wrapping or file size.
- **Clusters and cells everywhere:** rows, drawing, `point_x`, `pos_at`, cursor and selection geometry, `display_column` and mode-line `%c`, `View:column` / `View:pos_at_column`, fill and tab stops, and rectangle slicing all step by grapheme cluster and measure with the display cells above. A tab or a wide character crossing a rectangle edge becomes the spaces of its columns outside the edge. Combining marks are drawn over their base glyph (at the pen after the base when the font's ink sits left of the origin, centred over the base's cells otherwise).
- **Visual guides:** optional 1 px vertical fill-column ruler (`fill_column > 0`) and whitespace indicators (`CUB_WS_TABS`, `CUB_WS_TRAILING`, `CUB_WS_SPACES`) drawn in `CUB_FACE_WHITESPACE` (fallback `mode_line_border` for the ruler and `gutter_fg` for indicators).
