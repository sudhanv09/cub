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
| Completion | Three layers: sources (`completion_sources.lua`), matching, order and the completion step (`completion.lua`, words in any order in `orderless.lua`), and the candidate list (`completion_list.lua`) with its notes (`marginalia.lua`, one annotator per category). The list is an ordinary view drawn over the rows above the prompt (`window.add_panel`, `CUB_VIEW_OPAQUE`): windows are not split, resized or scrolled, and only the visible rows are built. Prompts opt in with `prompt.read(label, { source = src })`; `on_select` follows what `Enter` would take (theme preview). |
| Completion while typing | `completion_popup.lua`: the source registry (`popup.register`; `words`, `files` and `lsp`) and a second panel placed at the word. It is driven by `post_command` / `post_event`, so it follows a letter within its event, with no timer. Its keys are a keymap overlay that exists only while it has candidates (Enter only with a selection). A further letter filters the previous matches; only the rows looked at are sorted. Late answers leave the selected row and those above it in place, and answers for an outdated position are dropped. `completion_words.lua` holds the word counts per buffer: built in slices of at most about 1.5 ms on a timer (small buffers at once), then kept current by reading only the words an edit touches (`before_change` / `after_change`). The word's pixel position comes from the rows the view is drawn with (`cub_view_pos_rect`); the popup view has its own background face (`completion_popup`) and padding (`cub_view_set_style`). The keystroke that opens it reads every distinct word, and Backspace filters them all again, so both grow with their number: a few milliseconds at 10,000, about 25 ms for the third letter at 100,000, which is accepted. Matching and order are `completion_rank.lua` (start, parts of the name, middle, letters in order) and then the source's own order, recent use and distance. A slow source (`keep`) is asked when the popup opens and after an incomplete answer only; other letters filter its whole answer again, its pending request stays good while the word grows, and it supersedes the words it also offers. A second panel shows the selected candidate's documentation after 150 ms. |
| Completion from servers | `lsp/completion.lua`: trigger characters, items (labels, kinds, `sortText`, `filterText`), `completionItem/resolve` for the selected item, and taking (text or insert-replace edit plus `additionalTextEdits`, one undo step). An answer of more than 1,000 items is joined in the event after the one that decoded it. An import that still needs resolving is added after the text, within 500 ms and only if nothing was typed meanwhile: accepting never waits. |
| Faces & decorations | C3 stores `CubFace` (`MAX_FACES = 256`, per-attribute presence flags, underline/wavy/inverse/extend) and per-view `CubSpan` (`{start, end, face, priority}`, sorted stably, `MAX_OVERLAP = 32`, composed only at span boundaries). Region sits at fixed priority 100; current-line highlight below all spans. Lua `decor.lua` owns unlimited named namespaces (per-line buckets + multi-line list, `after_change` shift/drop/`on_invalidate`, 32-overlap cap, visible-line slicing). |
| Keymaps & modes | Layered lookup: overlay stack (minibuffer/transient) → buffer minor-mode maps → major-mode map → user `keymap.global` → preset (`emacs` default, `cua` opt-in). Key names come from XKB translation of the active layout (`src/keys.c3`), not a US table: shifted symbols, AltGr, dead keys and Compose are covered, with the Latin key in the same position as fallback for Ctrl/Alt on non-Latin layouts. Reverse lookup (`where_is`), `active_bindings`, `read_key_sequence`, and 100-entry lossage ring power `C-h` introspection. |
| Variables & config | `defcustom`-style `vars.lua` registry (types, defaults, docs, source location, buffer-local overrides). `cub.config` is a metatable proxy over `vars` so `init.lua` stays concise while every setting is validated and inspectable via `C-h v`. |
| Undo | Entirely Lua: one step per command across all modified buffers (`undo.take_touched`), typed runs merged (up to 20 characters, split at whitespace changes), runs of backspace / forward delete likewise (split at newlines and point moves), oldest steps dropped beyond `undo_limit` bytes, undone steps and their reversals stay in the history once you edit, undo in region reverts the newest step inside the region, dirty = text state ≠ saved state. |
| Files changed on disk | `diff.lines`/`diff.merge` work on exact line bytes (newlines, CRLF, NUL included) over interned line ids: the line diff is a port of git's xdiff (trimmed ends, unmatched lines set aside, Myers for the middle snake with a cost bound, changed groups slid as git slides them), and touching changes of two sides clash, so merges agree with `git merge-file` (fuzzed in `test_diff.lua`). `buf.base_text` is the last-read-or-written text: taken before the first change, dropped once a command leaves the buffer at its saved state, `false` above `revert_conflict_max_bytes`. Line endings are merged apart from the text (the disk's where only the disk changed them), or, when any version has mixed endings, as the files' bytes; the change of the buffer's line ending is part of the undo step (`undo.set_crlf`). A merge is one undo step; afterwards only a state equal to the disk text counts as saved (`undo.forget_saved`). Background checks merge only clash-free changes, after a one second pause, and never open a view; to block under 8 ms per event they reload files up to 1 MiB and merge up to 256 KiB / 4000 lines, one event's budget at a time, and only report larger ones. The disk version a merge or reload brings in is part of its undo step (`undo.on_step`): undone, the file counts as changed and unseen. The clash view (`resolve_revert_conflict` or saving) is computed when it opens; its command waits until a key, or the loss of a view window or buffer (`post_event`), ends it, and restores the windows. Saving repeats the merge while the disk keeps changing and asks before overwriting what it cannot read. |
| Key events | A keystroke may arrive as a KEY and a TEXT event in either order (X11 vs Wayland); `keymap` de-duplicates them. AltGr is not Alt: it produces text and never Meta bindings. |
| Protected ranges & Dired | `edit.protect` maintains marker-backed read-only ranges so `wdired` allows editing only filenames and symlink targets while keeping columns read-only. Dired listings are built directly in Lua from C3 `lstat` with customizable column/sorter/filter registries, single-line incremental mark/hide updates, and cycle-safe batch renames with open-buffer path updates. |
| Mouse | `mouse.lua` hit-tests tabs, the minibuffer row, scrollbars, split dividers and window rects: left click selects the window and places point (`cub_view_pos_at`), double/triple click select words/lines, drags select, resize splits or scroll, clicks follow `*Help*` links and take candidates of a prompt, middle click yanks the primary selection, the wheel scrolls the hovered window. A pointer move with no button only sets the pointer shape (no hooks, sync or redraw). `desktop.c3` supplies what `std::gfx` lacks: pointer shapes and the primary selection on Wayland and X11. |
| Windowing & font | Built with `std::gfx` Wayland + X11 fallback (`WAYLAND` feature). Fonts live in a reference-counted table and families map bold / italic to a font (`lua/fonts.lua` resolves them with `fc-match`); glyphs are cached per (font, size) and missing ones come from a per-family fallback chain. fontconfig is asked once for all fonts and their character sets, on a thread started with the window; a frame that needs the list earlier draws the replacement glyph and is redrawn when it arrives (headless runs wait). Font files are mapped, not read. All layout uses the main font's advances. Invalid fonts are rejected before `stb_truetype` parsing and the previous font keeps drawing; scaled metrics clamp to `>= 1`. Font files are mapped, not copied: overwriting one in place while cub runs can crash it, while replacing it by rename, as package managers do, is safe. |

---

## 3. Text Representation

- **Data structure:** mutable **B-tree SumTree** ([src/rope.c3](src/rope.c3)).
  - Separate `LeafNode` (`MAX_LEAF_BYTES = 1024`) and `InternalNode` (`MAX_CHILDREN = 16`) structs sharing a compact `inline Node` header.
  - Bottom-up bulk loading (`load_bytes`), incremental delta leaf summary updates, and adjacent-sibling merging on delete.
  - Cached `TextSummary` (`bytes`, `lines`, `chars`) at every node for `O(log N)` offset, line, and UTF-8 character lookups; newline counting uses 8-byte SWAR.
- **Canonical coordinates:** UTF-8 byte offsets internally. Stepping, deletion and word motion use **grapheme clusters** (UAX #29) via [src/grapheme.c3](src/grapheme.c3): `TextBuf.next_char_boundary` / `prev_char_boundary` / `cluster_start` walk clusters with bounded context, `ClusterIter` yields each cluster (first codepoint, byte range, display cells) and `CharIter` handles sequences across leaf boundaries. A malformed sequence is one unit per byte, so invalid UTF-8 stays navigable.
- **Display width:** one generated table, [src/unicode_tables.c3](src/unicode_tables.c3), packs the Grapheme_Cluster_Break class, InCB state, Extended_Pictographic and the display cells of every codepoint above ASCII; ASCII answers from a constant fast path and never touches the table. Width is 2 for East Asian Wide/Fullwidth and emoji presentation, 0 for combining marks, joiners, variation selectors and skin-tone modifiers, 1 otherwise; a flag pair is 2 cells and a ZWJ emoji sequence is its first glyph's 2 cells. The table is generated by [scripts/gen_unicode.py](scripts/gen_unicode.py) from the official UCD (currently Unicode 17.0.0), which also copies `GraphemeBreakTest.txt` into `test/data/`; regenerate with `python3 scripts/gen_unicode.py [UCD_DIR]`. The same cells drive drawing, cursor and selection width, `point_x`, `pos_at`, wrapping, `display_column`, `View:column` / `View:pos_at_column`, rectangles, tab stops and the fill column, so C3 and Lua cannot disagree. Not supported: shaping, right-to-left text and colour emoji; a ZWJ sequence draws its first glyph in two cells but still moves and deletes as one.
- **Clusters in runs (0.4.7):** in a cell run (monospace views and default-family runs) a cluster takes its display cells times the cell width at the run's size; in a natural (proportional) run it is as wide as its base glyph's own advance, marks add nothing, and kerning applies only between single-codepoint clusters. `LineIter` resolves the run at a cluster's first byte, so a run boundary inside a cluster takes effect at the next cluster; drawing and mark placement use that same run and its advance.
- **Read path:** zero-allocation `ChunkIter` (`iter` / `iter_from`) yields leaf slices in order for rendering, saving, and chunk-aware search (forward KMP; backward search scans growing windows before the start position).

---

## 4. Source Map

**C3 core** ([src/](src))

| File | Role |
| :--- | :--- |
| `app.c3` | `main`: window mode and `--batch` headless mode, event loop, render |
| `cli.c3` | Command-line options; `--version` and `--help` end before a window opens. The version is the one in `project.json` |
| `events.c3` | Drains and normalizes gfx events into `CubEvent` (KEY/TEXT/mouse/scroll/resize/close/timer/focus) |
| `desktop.c3` | Pointer shapes, the Wayland clipboard, primary selection, X11 `Xft.dpi`, and hooks into `platform.c3`, inside the `std::gfx` Wayland and X11 backends |
| `platform.c3` | Wayland/X11 platform layer: fractional-scale/viewporter, display-scale live updates, XKB/Compose key translation, client-side key repeat, fullscreen and drop data sources |
| `keys.c3`, `scale.c3`, `uri.c3` | Pure helpers: key translation from `(keysym, modifiers, layout)`, scale/rounding conversion (`scale/120`, `Xft.dpi`), and `text/uri-list` parsing with percent decoding |
| `lua.c3`, `lua_embed.c3` | `LuaRt`: LuaJIT state, embedded module loader, startup, one `pcall` per event |
| `api_types.c3` | ABI types, generational handle tables, status codes, rules and the full function list |
| `api_text.c3`, `api_sys.c3`, `api_ui.c3` | The `cub_*` exports: text and filesystem operations, platform, pixels/views/faces/spans |
| `csource/cub_fs.c` | Portable POSIX filesystem helpers (`lstat`, `readlink`, `renameat2`/no-overwrite rename, streamed copy, `mkdir`/`rmdir`, `chmod`, `symlink`, `touch`, `getpwuid`/`getgrgid`) |
| `api_proc.c3`, `csource/cub_proc.c` | Background programs (§12): reader thread, bounded output, stdin queue, kills; spawn, pipes, reaping and signals |
| `api_term.c3`, `ghostty_c.c3` | Terminals (§20): the grid, drawing it, its rows as text, input; bindings to libghostty-vt |
| `rope.c3`, `utf8.c3`, `grapheme.c3`, `unicode_tables.c3` | `TextBuf` SumTree, UTF-8 helpers, grapheme clusters and display width, generated Unicode tables |
| `spans.c3` | `SpanSet`, overlap validation (`<= 32`), `SpanCursor` boundary-only face composition |
| `inline.c3` | `InlineSet`: a view's text that is not in the buffer, hidden ranges, pictures (§19); measured and drawn by `render.c3` |
| `image.c3`, `csource/stb_image.h` | Picture files: read, decoded and shrunk on a thread each; handles, limits, EXIF orientation |
| `fileio.c3` | Atomic write (`mkstemp` + `fsync` + `rename` + dir `fsync`, symlinks resolved, mode kept or set) |
| `render.c3`, `fonts.c3`, `ui.c3` | Software renderer (BGRA8, glyph cache, rect-clipped multi-view drawing, spans, underlines, dividers, prompts, per-view mode lines), SFNT-validated fonts, `UiConfig` & `UiLayout` |

**Lua layer** ([lua/](lua)); each file documents its API in its header.

| Module | Role |
| :--- | :--- |
| `core` | `ffi.cdef` and thin wrappers (`core.buf`, `core.file`, `core.sys`, `core.ui`) |
| `main`, `init`, `mouse`, `smooth_scroll`, `vars`, `config` | `cub_dispatch`, startup order (`cub DIR` support), dropped-file opening, mouse hit-testing/drag/scroll, frame-paced smooth scrolling, variable registry, `cub.config` proxy |
| `state`, `window_state` | State files in `~/.local/state/cub`; remembered window size and maximized/fullscreen state (never read or written in `--batch`) |
| `buffer`, `window`, `view`, `edit`, `undo` | Multi-buffer MRU registry, window split tree, per-view state, read-only & protected-range mutation funnel, multi-buffer undo |
| `diff`, `autorevert` | Line differences (git's xdiff: interned lines, bounded Myers) and three-way merge pieces/conflicts; auto-revert, base text kept once at the first change, merge into modified buffers as one undo step, and the `revert-conflict-mode` clash view |
| `fold`, `narrow` | Per-view code folding (provider registry, marker/delimiter/indent providers, search reveal) and per-buffer marker-tracked narrowing (`C-x n n`/`w`) |
| `dired`, `fileops` | Directory listing core (columns/sorters/filters, single-line mark/hide updates, faces) and recursive/EXDEV-safe file operations |
| `faces`, `decor` | Named faces & theme sync, priority-based decoration namespaces & visible-range slicing |
| `modes`, `keymap`, `commands`, `minibuffer`, `prompt`, `hooks`, `timer`, `echo` | Major/minor modes, layered keymaps & introspection, coroutine command loop & `C-u` prefix arg, real nestable minibuffer, hooks (`run` + `run_filter`), timers, echo + `*Messages*` |
| `bindings`, `keys/{emacs,cua}` | Swappable Emacs (default) and CUA (opt-in) keymap presets |
| `json`, `lsp/text` | Pure-LuaJIT JSON; LSP positions and records of edits (§11) |
| `actions` | Actions on a completion candidate and on the thing at point (§15) |
| `project`, `cmd/project` | Project roots, remembered projects, background file source; `C-x p` commands (§14) |
| `vcs`, `vcs/{git,jj}` | Git and jj (§16) |
| `lsp`, `lsp/client`, `lsp/servers` | Language server client (§18) |
| `lsp/{diagnostics,navigate,hover,refactor}`, `xref`, `popup_place` | What the user sees of it; jump stack and place lists; popup placing (§18) |
| `cmd/*` | Commands: `basic`, `indent`, `kill`, `word`, `line`, `search`, `nav`, `files`, `buffers`, `windows`, `help`, `dired`, `wdired`, `wrap`, `scroll_modes` |
| `cmd/*` | Commands: `basic`, `indent`, `kill`, `word`, `line`, `search`, `nav`, `files`, `buffers`, `windows`, `help`, `dired`, `wdired`, `wrap`, `scroll_modes`, `grep` (`rg` search, `fd` files, `*Grep*`) |

---

## 5. Testing & Performance

- `c3c test`: SumTree oracle and stress tests, UTF-8 and grapheme-cluster tests (the official `test/data/GraphemeBreakTest.txt` checked forward and backward from every byte position, width/column/wrap tests, a random-edit oracle against a plain cluster reference), proportional cluster round-trip/wrap/ink tests for prose and scaled headings, span composition/overlap tests, multi-view/clipping/prompt/face renderer tests, Unicode and prose golden images with pixel-level mark/cluster ink tests, ABI coverage and all embedded headless Lua tests.
- `./build/cub --batch test/lua/test_*.lua`: 88 headless Lua test suites driving the real `cub_dispatch` with synthetic events across every module and command, including a screen-driver session with Chinese, accents, bold and a scaled heading in `variable_pitch_mode`.
- [bench/bench.c3](bench/bench.c3) measures the C3 core; [bench/dispatch.lua](bench/dispatch.lua) measures the full Lua keystroke path on a 10 MB document.

Measured for `0.4` (10 MB document, JIT on): `Right` **1.5 µs/op**, `Down` **2.4 µs/op**, normal typing **2.5 µs/key**, typing 100k chars onto one line **2.3 µs/op**, `Backspace` 50k chars on that line **4.1 µs/op**; Dired on a **10,000-entry directory**: `open` **43 ms**, `refresh` **41 ms**, `set_mark` **0.16 ms**.

---

## 6. History

- **`0.1` (`v0.1.0`):** a pure-C3 single-buffer editor: SumTree text, full UTF-8, undo/redo, crash-safe atomic save, selection and system clipboard, forward search, configurable minimal UI.
- **`0.2` (`v0.2.0`):** rebuilt as a C3 core plus LuaJIT. All `0.1` features moved to Lua with word/line/indent editing, backward & smart-case search, query-replace, mark/kill rings, autosave/recovery, and user `init.lua`.
- **`0.3` (`v0.3.0`):** multi-buffer registry (`*scratch*`, `*Messages*`, `*Help*`, `*Buffer List*`, Emacs uniquify naming, read-only), binary split windows with rect-clipped multi-view rendering, real nestable minibuffer, priority-based faces & decorations (`spans.c3`, `faces.lua`, `decor.lua`), major/minor modes, layered keymaps with shifted Ctrl/Alt resolution, `defcustom`-style `vars.lua` registry, Emacs default bindings (CUA opt-in), Emacs `C-s`/`C-r` isearch, `C-u` prefix arguments, `M-x`, and full `C-h` introspection.
- **`0.4` (`v0.4.0`):** C3 filesystem ABI (`lstat`, `readlink`, no-overwrite `rename`, streamed `copy`, `mkdir`/`rmdir`, `chmod`, `symlink`, `touch`, user/group names) + `CUB_VIEW_HIDE_CURSOR`, native customizable **Dired** (`dired-mode`, 48 commands, DWIM other-window copy/rename, single-line incremental marks/hide, 10k-entry listings in ~43 ms), **wdired** (`C-x C-q` inline batch renaming backed by `edit.protect` read-only ranges, conflict detection, `*Dired Plan*` preview, cycle-safe temp renames), true multi-buffer `find-file` (`C-x C-f`, `C-x 4 f/b/d`), live font zoom (`C-x C-+`/`C--`/`C-0`), basic mouse support (`mouse.lua`), and native Wayland + X11 windowing.
- **`0.4.8` (platform):** Wayland fractional scaling with viewporter (or integer buffer scale) and X11 `Xft.dpi`, live rescaling separated from face `scale` as `display_scale`; XKB layout-aware key translation with AltGr, Compose and Latin fallback on non-Latin layouts; `F11` fullscreen; remembered window size and maximized/fullscreen state; file drops through the command-line open path.
- **`0.5.2` (`v0.5.2`):** completion popup at the cursor with a background word index; line search over one or all buffers, buffer switching and `goto_line` with a preview in a view of its own, so that nothing has to be restored; fallback fonts looked up from one fontconfig list read on a thread; about 900 lines of code removed without a change in behaviour.
- **`0.5.3` (`v0.5.3`):** data loss fixes: rename onto a directory or another name of the same file, save as over an existing file, outside changes that keep size and time (inode, ctime, content hash), autosave and saving through links, the umask for new files.
- **`0.6` (`v0.6.2`, one release for `0.6.0` to `0.6.2`):** background programs in the C3 main loop; `rg` and `fd` lists as results arrive, projects, actions on a candidate; three-way merging of files changed on disk, Git and jj status, commit, pull and push, Dired shell commands, diff, compression and replacing across files; language servers, several per buffer, with JSON in LuaJIT, a record of edits and UTF-16 positions; inline text. A server edit is applied only to the text the server had when it was asked.
- **`0.6.3` (`v0.6.3`):** Git and jj: patches for single hunks and lines (`lua/vcs/patch.lua`), parts of a jj commit through a scripted diff editor that starts from the parent and adds only what was chosen, history and commit views, switching and creating branches and bookmarks, blame, line marks in C3 (`cub_view_set_marks`).
- **`0.7.0` (`v0.7.0`):** Org and Markdown: one document model for both (`lua/doc.lua`), split into sections that are parsed when needed and updated per edit, checked against Emacs Org 9.7 and the CommonMark examples; shared editing commands (`lua/cmd/doc_edit.lua`) for folding, headings, lists, checkboxes, links and emphasis; Markdown changes that would alter which lines are headings are refused before the text is touched.
- **`0.7.1` (`v0.7.1`):** notes as plain files named like Denote's (`lua/notes.lua`, `lua/cmd/notes.lua`), found through their names and `rg`, without a database; Org todo states, priorities, tags, SCHEDULED and DEADLINE with typed dates (`lua/cmd/org_todo.lua`, `lua/org_date.lua`), compared with Emacs Org 9.7. Repeating dates are kept but not advanced: marking such a heading done is refused.
- **`0.7.2` (`v0.7.2`):** repeating dates move on when a heading is marked done, with Org's rules for `+`, `++` and `.+` (`org_date.repeat_stamp`), but without Org's log of past repetitions; `CLOSED` (`org_log_done`, on by default, unlike in Org); renaming a note changes the file name first and the title after it, and takes the name back when saving fails; tags in any script. The comparison with Emacs runs both sides at the same fixed time.
- **`0.7.3` (`v0.7.3`):** the agenda: `lua/org_agenda.lua` turns documents into entries and entries into days, without files or a clock, compared with Emacs' agenda (`scripts/org_agenda_compare.lua`: the same headings on the same days); `lua/cmd/org_agenda.lua` reads the files (open buffers as they are, others again only when they changed), draws the list and changes states in the files through `org_todo.cycle`. It never writes at a heading that is not where the list saw it, nor to a file with a newer autosave.
- **`0.7.4` (`v0.7.4`):** tables: `lua/doc/table.lua` reads the lines of a table into rows of cells, changes them and draws them aligned, for Org and Markdown alike; `lua/cmd/doc_table.lua` finds the table through the document model, writes back only what differs and shares the keys of `doc_edit`. Text and point after each command are compared with Emacs (`scripts/org_table_compare.lua`). The Markdown parser reads tables with spaces around the dashes and without outer bars; the document model follows a change of major mode.
- **`0.7.5` (`v0.7.5`):** looks: hidden ranges and pictures as inline items (§19), a slant for italic text without an italic font, `lua/cmd/doc_looks.lua` keeps the items of each section of the document model, so an edit makes only its own again. Notes: capture, backlinks, names after the front matter. Todos: `org_agenda.parse_states` reads `#+TODO` lines; time ranges, a month beside the prompt, `org_date.shift_stamp`; refile and archive (`lua/cmd/org_refile.lua`). `lua/background.lua` is the one way to change a file that is not on screen: it saves the other file before anything is taken out of this one. States, dates and agenda are compared with Emacs (`scripts/org_todo_compare.lua`, `scripts/org_agenda_compare.lua`).
- **`0.7.6` (`v0.7.6`):** the Wayland clipboard is cub's own (`desktop.c3`), like the primary selection: `std::gfx` announced copied text only at the next focus and read 1024 bytes. `CubViewState.wrap_column` limits wrapped rows (`wrap_at_fill_column`). `HANG` inline items indent the further rows of a wrapped line; with blank `AT` text for the first row they show Org text under its heading (`org_indent`, in `doc_looks.lua`).
- **`0.7.7` (`v0.7.7`):** small extensions and the pieces they share: `lua/things.lua` finds words, symbols, strings and brackets, `buf:bounds()` gives the narrowed part, `lua/view_spans.lua` highlights the visible lines, `lua/places.lua` is the list of places behind `*Grep*`, `*Occur*` and `*Compile*`.
- **`0.8.0` (`v0.8.0`):** packages: `cub.use` loads one from `~/.config/cub/pkgs/` or from those compiled in (`pkgs/`), and what one needs beyond `cub.*` is listed in its `needs.lua`. Five Tree-sitter grammars are linked in; `pkgs/treesit` installs others at a pinned revision. Projects can be plain folders (`project.add`), and `pkgs/projectile` has named sessions (§10). Git's repository variables are cleared at startup, so cub never acts on the repository of the program that started it.
- **`0.8.1` (`v0.8.1`):** `SPC` of `meow` shows and runs the global `C-c` keys, lists every key under a prefix and stays open; `which_key.name` names a prefix. With `project_auto_remember` false only added projects are listed. Backspace after a `/` in a file prompt goes up a directory.
- **`0.9.0` (`v0.9.0`):** terminals (§20): shells, REPLs and full-screen programs in a buffer, on libghostty-vt, whose built library is in the repository. `scripts/build.sh` builds everything cub links statically.

---

## 7. Next

- **`0.5.0` (tree-sitter):** vendored `tree-sitter` `v0.27.3` runtime statically linked; grammars loaded at run time (`dlopen`, ABI 13-15); per-buffer incremental syntax tree updated on every edit (`TextBuf.insert_bytes`/`delete`/`load_bytes`); 4 ms sliced parsing with 2 s total budget and `treesit_max_bytes` (default 2 MB); embedded highlight queries compiled pattern-by-pattern for 10 languages plus one-level Markdown inline and fenced code injections; node-based `C-M-f/b/u/d`, `expand_region`/`contract_region`, `treesit_inspect`, and `treesit` fold provider.
- **`0.7`:** PDF export, agenda, tables.
- **`0.5.2` (Consult, Corfu, Embark):** search with preview (built on `on_select`), completion while typing, actions on a candidate; inline virtual text in C3.
- **`0.6.1` (files changed outside):** line differences and three-way merging (`lua/diff.lua`), base text from the first change, merging changed files into modified buffers and before saving, side-by-side clash resolution (`revert-conflict-mode`) and `revert_conflict`.
- **Grammars:** Lua, Markdown, JSON, TOML and YAML are compiled into cub from `vendor/grammars` (`libgrammars.a`, hidden symbols). A shared library in `treesit_extra_load_path` or `~/.local/share/cub/grammars` comes before those, `/usr/lib64` after them. `pkgs/treesit` builds libraries into the second place, at a fixed revision. A language without an embedded query uses `LANG.scm` beside its library; its patterns with `#match?` are left out, as cub has no regular expressions.
- **Tree-sitter invariants:** no parse runs inside a draw. The draw queries only visible bytes (closed folds and the parts of long lines outside the view are left out) and registers the injections it meets; `treesit_step` parses the buffer first, then those, in the same 4 ms slices. An injection keeps its tree across edits: moved when the edit is outside, parsed again when it is inside, given up after 0.5 s until it is edited. A paused parser holds a tree that must not be edited: every edit resets it first. Tests that draw injected code must settle (draw, step, draw).
- **Later:** regex search.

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
- **Unwrapped fast path & `scroll_x` skipping:** when `wrap == 0`, row construction does not scan characters (`line_to_byte` only, O(visible lines)). When scrolled horizontally (`scroll_x > 0`), off-left text in `draw_view` is skipped via checkpoints so scrolling deep into a 10 MB unwrapped line stays fast.
- **Per-view folds (`CubFoldRange`):** sorted, coalesced (overlapping/nested ranges merged) `[start_line, end_line]` intervals per view. Lines `start_line + 1 .. end_line` are hidden; `start_line` remains visible and renders `" ..."` after the end of its last visual row in `CUB_FACE_FOLD` (fallback `gutter_fg`).
- **Per-view narrowing (`[narrow_start, narrow_end]`):** byte range limiting what a view exposes. Viewport rows, gutter/line visibility, `pos_at`, scrollbar, and mode-line `%p`/`%L` are all clamped to the narrowed range.
- **O(1) scrollbar:** thumb height and position are computed from logical (unfolded, narrowed) lines in O(1), independent of wrapping or file size.
- **Clusters and cells everywhere:** rows, drawing, `point_x`, `pos_at`, cursor and selection geometry, `display_column` and mode-line `%c`, `View:column` / `View:pos_at_column`, fill and tab stops, and rectangle slicing all step by grapheme cluster and measure with the display cells above in cell runs (or the base glyph's own advance in a natural proportional run). A tab or a wide character crossing a rectangle edge becomes the spaces of its columns outside the edge. Combining marks are drawn over their base glyph (at the pen after the base when the font's ink sits left of the origin, centred over the base's cells otherwise), using the base's advance in the run that drew it.
- **Visual guides:** optional 1 px vertical fill-column ruler (`fill_column > 0`) and whitespace indicators (`CUB_WS_TABS`, `CUB_WS_TRAILING`, `CUB_WS_SPACES`) drawn in `CUB_FACE_WHITESPACE` (fallback `mode_line_border` for the ruler and `gutter_fg` for indicators).

---

## 9. Variable Pitch and Face Scale (0.4.7)

Per-view base font family (`CubViewState.family`, `0` = the default `mono` family), per-face `scale`
(`CubFace.scale`, `0` = unset) and proportional advances. The main font still owns the gutter, mode
line, tabs, echo, prompt and all monospace views; only a view whose base family is a proportional
family draws text with per-run fonts.

- **Run metrics.** `LineIter` walks a byte range as runs of one composed `(family, style, scale)`:
  the paint `SpanSet` (draw) and the layout `SpanSet` (geometry only) both compose through
  `SpanCursor`, but a layout run carries just the highest-priority `scale` that sets one and the
  `family` of the first covering span, each resolved through `inherit` in Lua. A run's family is the
  base family when the view is proportional and the face sets no family, the face's family when it
  sets one, and the default family in a monospace view (so a `code` face inside prose still
  measures with the main font's cells). A run's scale defaults to `1.0`.
- **Advances and kerning.** In a monospace view every run takes the main font's advance scaled by
  the run's scale (rounded, so scaled text is not cramped), kerning from the main font scaled the
  same way. In a proportional view a run takes its own font's advance at the base pixel size times
  the scale, rounded, and kerning between two glyphs of the same run and family only. A `family` of
  the default family always takes the main font's cells, whatever the view. Tab stops are measured
  in pixels from the line origin against the main font's space advance; a tab inside a scaled run
  keeps that stop. Control characters render as `^X` in the run's font, both when measuring and when
  drawing, so they agree.
- **Clusters in runs.** Clusters follow the rules of §3: a cell run's cluster takes its display
  cells times the cell width at the run's size; a natural run's cluster takes its base glyph's
  own advance, marks add nothing, and kerning applies only between single-codepoint clusters.
  `LineIter` resolves the run at a cluster's first byte, so a run boundary inside a cluster takes
  effect at the next cluster; drawing and mark placement use that same run and its advance.
  A wide character in a natural run takes its font's own advance, and the face's `scale` scales
  the run's font and advance.
- **Row height and baseline.** `ensure_rows` gives each `VisualRow` the height of its tallest run
  (each run's ascent, descent and line gap at its scaled size, `line_spacing` once per row) and
  `baseline` = the row's ascent, the maximum ascent of its runs. Every glyph on the row is drawn on
  that baseline; the row's `height` and `baseline` are what drawing, hit-testing, scrolling and
  cursor placement use. A row with no layout span takes the base family's line height, so the
  unwrapped fast path still does not scan characters. The glyph cache is keyed by the actual
  pixel size and a natural-vs-cell flag, so a scale or a family never reuses the wrong bitmap.
- **Chrome stays monospace.** Gutter numbers, mode lines, the prompt, fold markers, echo and tabs
  keep `line_h` and the main font. Selection and span backgrounds fill the full row height; the
  cursor takes the box of the run it sits in; underlines and whitespace marks are measured from the
  row's baseline or the run's own height. A fold marker, like the gutter, is drawn on the row
  baseline in the main font.
- **Vertical motion.** `cub_view_visual_move` keeps pixel `goal_x` in a proportional view and the
  display column in a monospace view (measured in unscaled cells, so a scaled span never moves the
  goal). Paging steps rows whose cumulative height fills the viewport, so a tall heading never
  scrolls past a line; `visible_lines` stays the base count for uniform rows. `ensure_visible`,
  `scroll_by_px`, `scroll_by_rows` and `recenter` all work off `RowCursor.height`, never `line_h`.
- **Prose.** `variable_pitch_mode` (buffer-local minor mode, lighter ` Variable Pitch`) switches a
  buffer to the `prose` family, named by `prose_font_family` (default `sans`); a buffer-local
  `variable_pitch` boolean (major modes set it in `init` via a local) is the source of truth the
  mode mirrors. The mode is off for chrome buffers; `prose` is loaded lazily on first use and the
  view's family is pushed through `CubViewState.family`.
- **Faces.** `heading` (bold, scale `1.25`), `emphasis` (italic), `code` (family `mono`, background)
  are built-in faces. `scale` and `family` are structural: themes state them only through the face
  defaults (a palette theme does not carry them), while colours, underline, bold and italic stay
  theme-derived.
- **Performance.** Layout geometry is driven by the layout `SpanSet`, pushed in full by Lua on
  every sync (memoized on the view's generation, so an unchanged view pushes nothing). A monospace
  view with no scaled spans runs the same code as before: one predictable branch per character,
  no allocation, no span walk. A scaled run changes only where `LineIter` branches.

---

## 10. Platform (0.4.8)

- **`display_scale` vs face `scale`:** `display_scale` is whole-UI pixel scaling and is separate from the face attribute `scale`. On Wayland `wp_fractional_scale_manager_v1` + `wp_viewporter` supply fractional scales (integer buffer scale when absent); on X11 `Xft.dpi` does (`96 dpi = 1x`). The scale is applied once where font pixel sizes and C3 pixel constants (padding, scrollbar, dividers, cursor) are computed; the framebuffer and pointer coordinates stay in physical pixels while Lua sees logical coordinates (`core.ui.scale_px` / `scale_coord`). Changes are applied live without a restart.
- **Keys:** backends feed `(keycode, base keysym, effective keysym, Latin-group keysym, mods)` to the shared XKB/Compose translation. `keys.c3` resolves key names and text from the active layout; Control/Meta chords use the Latin-group keysym on non-Latin layouts. Wayland repeats via a client timer driven by `repeat_info`; X11 uses server repeat through translated KeyPress events. Focus loss releases modifier state.
- **Window state and fullscreen:** normal size, maximized and fullscreen are saved via `window_state.lua` in the state files, limited to the monitor work area, never touched in batch mode. Fullscreen uses the backend toplevel state; leaving fullscreen restores the saved normal size.
- **Sessions (`pkgs/projectile/session.lua`):** what is open is what is saved; a session has no list of projects of its own. Each session is its own state table, and the cub that has it open holds an `flock` on it (`state.lock`), so there is one writer and saving never merges with the disk. The kernel drops the lock when the process ends, however it ends. The other state tables are shared by all running cubs and merged on save; there a removal applies once, so what another cub adds later stays.
- **Drops:** Wayland `wl_data_device.drop` and X11 XDND feed `CUB_EV_DROP` with raw `text/uri-list` through the shared `cub_sys_drop_put` entry (also callable headlessly); `uri.c3` parses and percent-decodes paths. `init.open_dropped` opens them through `cmd.files.visit` as a command (so prompts such as the large-file question work), queuing them while another prompt is active. A stalled or exiting drag source is bounded by a 100 ms read poll and never blocks the loop.

---

## 11. JSON, LSP Positions and Records of Edits (0.6.2)

- **JSON** (`lua/json.lua`): strict, pure LuaJIT, scanning bytes through FFI. Errors name byte, line and column; nesting stops at 512 levels; lone surrogates and malformed UTF-8 (on encoding) become U+FFFD; `json.null` and `json.array` keep `null`, `[]` and `{}` apart.
- **Positions** (`TextBuf.lsp_position` / `lsp_offset`): line and UTF-16 units (or UTF-8 bytes), counted in C3 on the rope from the line start, so long lines are not copied to Lua. A byte of malformed UTF-8 is one unit, as everywhere in cub. The `"\r\n"` of a mixed-ending file is one terminator, as in LSP (a lone `"\r"` does not end a line here).
- **Record of edits** (`TextBuf.watches`, `lsp.text.watch`): `insert_bytes` and `delete` are the only ways text changes besides `load_bytes`, so undo, redo and C-side edits are all seen. Each watcher keeps its own list, with positions taken before the edit; nothing is done while the list is empty. Typed letters between two takes join into one change. The record is dropped (`take()` returns nil: send the whole text) past 1024 changes or 1 MiB of inserted text, on a load, and when an edit cannot be told in characters: it splits a character or `"\r\n"`, or joins malformed bytes into a character.

---

## 12. Background Programs (0.6.0)

`lua/proc.lua` (API in its header) over `src/api_proc.c3`; grep, Git and LSP build on it.

- **Start** is `posix_spawnp` (never `fork` by hand in a process with threads): argv without a shell, own process group, chosen cwd and environment, default signal handlers and empty mask, `closefrom(3)`, stdin a pipe or `/dev/null` (or all three a pseudo-terminal, §20). A missing program or directory is the result of the start, not an exit code. Our ends are close-on-exec and non-blocking; a `pidfd` per program reports its end, so there is no `SIGCHLD` handler.
- **One reader thread**, started with the first program, polls every pipe and pidfd plus a control pipe. It alone closes descriptors after the start. It has no periodic wakeup: the only timeouts are a pending grace or `KILL` deadline, so silent programs cost nothing.
- **Bounded memory:** each output stream has a 256 KB ring; a full ring is not polled, the pipe fills and the program waits. `EPIPE` closes stdin (`SIGPIPE` is caught in cub and default in programs). Unbounded by design, because nothing may be lost: the queue for stdin (as large as what Lua writes), the output `proc.run` collects, and with `lines = true` a line that has no newline yet.
- **Delivery:** the thread wakes the loop with `gfx::wake`, repeated until the loop has looked (on Wayland a wake from another thread can be lost). The loop dispatches `CUB_EV_PROC` at most every 8 ms; `proc.pump` takes pieces of at most 64 KB, at most 256 KB per event and none after 2 ms in callbacks, going round the programs, so keys are handled between pieces. When output is already due the loop polls the display instead of waiting. `--batch`, `--screen` and `proc.wait` use `cub_proc_wait` and the same event.
- **End:** the exit is delivered once, after all output. After the program ended its pipes stay open for 100 ms for others that hold them (grandchildren); what was in them at the end is always delivered, however late Lua takes it.
- **Kill** sends `TERM` to the group and `KILL` 2 s later if the group still has members; output is discarded from then on. Leaving cub (`cub_sys_quit`, window closed, script finished or failed) sends `TERM`, waits up to 200 ms, sends `KILL`, reaps and joins the thread; `os.exit` still kills the groups. A signal that ends cub itself does not.
- **`proc.run`** suspends the command like a prompt. Keys and clicks that arrive meanwhile are held and handled afterwards, so the command acts on the state it started with and typing is not lost; `C-g` kills the program and ends the command with `commands.QUIT`. A keyboard macro replay that runs such a command is a coroutine: it is left while the run is pending and goes on with the next key when the command has, within the same undo step and with the same stop on errors; `C-g` ends both.

---

## 13. Grep and finding files (0.6.0)

`lua/cmd/grep.lua` builds on `lua/proc.lua`: `search_files` (`M-s r`) runs
`rg --json --smart-case --max-columns 500 --max-columns-preview -- <regex>` in the project root from `project.root`, after 2 characters and an 80 ms pause; parsing is bounded to 50 records / 0.5 ms per event, with the rest picked up by timer events, so a burst of 10,000 results never holds up typing. JSON submatches give exact highlight spans; JSON `path.bytes`/`lines.bytes` are base64-decoded, so colons, spaces, newlines and non-UTF-8 bytes survive (the older `--null` line format is also understood). At most 10,000 results are kept and the program is stopped. A space then `#` switches to orderless filtering of the results already found. Candidates show the line, a `file:line` note and highlighted matches; the preview uses `preview.show_file` to load unopened files into a hidden buffer (no registry, recent files or saved places) and throws it away unless accepted. `M-o` exports the results to `*Grep*` (grep-mode: `n`/`p`, `RET`, `g`, `q`; the `occur_*` commands delegate to it). `find_file_in_project` (`M-s f`, also `C-x p f`) uses `project.file_source` (fd, timer-walk fallback) and filters names with the ordinary matcher. `C-u` asks for the directory first.

---

## 14. Projects (0.6.0)

`lua/project.lua` and `lua/cmd/project.lua`:

- `project.root(path_or_buf?) -> dir | nil`: nearest parent with `.jj`, `.git`, `.hg` or a
  name in `project_markers`; symlinks and paths canonical; does not look into the parent of
  `$HOME`; results are cached per starting directory and recomputed when the cached root's
  marker vanished.
- `project.list() -> { dir, ... }`: known projects from state table `projects`, most recent
  first; files opened (`buffer_opened`) remember their project; vanished projects are left
  out and forgotten. `project.buffers(root)` lists live non-special buffers visiting files
  under `root`.
- `project.file_source(root, list_files?) -> source, stop`: streamed completion source
  (`source.start`, `lua/completion.lua`) whose candidates gain `data = { path, abs }` in
  batches; `list_files(root, on_files, done) -> cancel` replaces the listing function. The
  default runs `fd --type f --strip-cwd-prefix --print0 --color never` (or `fdfind`) when it
  can be started, filtering out `.git`, `.jj`, `node_modules`, `target`, `build`, and falls
  back to a 4 ms timer-sliced `core.file.list` walk that skips the same names and does not
  follow symlinked directories. The one growing-source implementation is in the minibuffer.
- `C-x p` map (`lua/keys/emacs.lua`): `p` project_switch, `b` project_buffer (preview like
  `C-x b`), `d` project_dired, `k` project_kill_buffers (one question when modified ones
  exist), `f` find_file_in_project (the same command as `M-s f`), `t` project_open_terminal;
  outside a project the others prompt for the root (`Project root`).
- `minibuffer.refresh(source?)` recomputes the innermost prompt's candidate list keeping its
  input and selection index (used by actions and project.file_source's own listing hook).

---

## 15. Actions on a Candidate (0.6.0)

`lua/actions.lua`:

- `actions.define(category, key, name, fn, opts?)`: `fn(value, cand)`; categories are the
  completion source categories (`command`, `buffer`, `file`, `variable`, `line`, `url`, ...;
  `"*"` applies to all). `opts.keep = true` keeps the prompt open and calls
  `minibuffer.refresh()` after the action (killing several buffers in a row); otherwise the
  prompt is cancelled and the action runs through the ordinary command loop
  (`actions_run`), so undo, `C-x z` repeat and error display work as for commands.
- `actions.list(category)` returns the universal actions first, then the category's.
- In any prompt with a candidate list, `C-.` opens a sticky `which_key.show_list` menu of
  single keys and names for the selected (else first) candidate; Escape / `C-g` only closes
  the menu, leaving the prompt's input and selection untouched.
- Outside prompts, `C-.` (`actions_at_point`) acts on the selected region, the URL or file
  name at point (resolved against the buffer's directory), the symbol at point, the Dired
  entry of the line, or the `*Buffer List*` entry of the line.
- Built-ins reuse existing commands (`describe_function`, `where_is`, `set_variable`,
  `kill_buffer`, `save`, `rename_buffer`, `copy_buffer_path`, `rename_file_and_buffer`,
  `delete_file_and_buffer`, `dired`, ...), passing the target buffer or path where the
  command normally uses the current buffer; destructive actions keep those commands' own
  questions.

---

## 16. Git and jj (0.6.1)

`lua/vcs.lua` finds the repository (the nearest parent with `.jj`, else `.git`) and runs programs; `lua/vcs/git.lua` and `lua/vcs/jj.lua` are the two backends behind one interface (in the header of `vcs.lua`); `lua/cmd/vcs.lua` owns the views. Everything goes through `proc.start`; nothing waits.

- **One queue per repository** for whatever writes: stage, unstage, commit, pull, push, and jj's snapshot reads. Git's reads take no locks (`--no-optional-locks`) and run beside it; while the queue is busy jj is read with `--ignore-working-copy`. `k` kills the running action and drops the waiting ones.
- **Changed lines and blame (0.6.3).** The base is Git's index or jj's parent of the working copy, read once per file and again after `vcs.invalidate`. `lua/diff.lua` (`diff.lines_steps`, tick slices yielding from a coroutine) compares buffer text to the base after a pause in typing, in slices bounded to a couple of milliseconds; `vcs_marks.lua` keeps line runs instead of per-line marks and per-view `CubLineMark` bars drawn in the padding left of the text (no text movement, works without line numbers, with wrap, folds, prose mode and splits). Files over 8 MiB, binary, untracked and ignored files have no marks. `vcs_blame.lua` uses inline text per view pushed for visible lines; Git runs `blame --porcelain --incremental --contents -`, jj maps `file annotate` of the parent onto the buffer with `diff.lines`, and synthetic uncommitted groups cover files with no commits. Edits shift shown marks immediately and end blame with a message. The old text of a change (`vcs_show_change`) and a commit message (`vcs_blame_message`) open in the shared `lua/popup.lua` panel moved out of `lsp/hover.lua` (scrolling keys, closed by the next command), and jj blame maps unsaved edits with the same stepping diff; a jj file not named by `jj file list` has no marks.
- **Parsing** never depends on the user's configuration: `status --porcelain=v2 -z` and jj templates with NUL separators, `LC_ALL=C`, `--no-pager`, `--no-ext-diff`, `--no-color`, `--literal-pathspecs`; path lists go through stdin, commit messages too. jj has no `commit` that reads stdin, so it is `describe --stdin` and `new`.
- **The view** is one line per thing, each with a key (group, group and path, diff line), so the cursor and the unfolded files survive a new read; a file that moved away leaves the cursor on the next one of its group. Diffs are read when unfolded and cut after 5,000 lines.
- **One read for all:** `vcs.read` joins a run under way unless the repository was invalidated since it started; `vcs.invalidate` (own actions, saves, focus, a re-read listing) tells the status view and Dired, which read when visible and else when next shown. Nothing polls.
- **Dired's column** (`lua/cmd/dired_vcs.lua`) is inline text (§19): blank at once, filled when the status is read, so the listing does not move and wdired never sees it. The parsers build `model.tree` (flags by path, directories included) as the output arrives.
- **Whole groups** are staged without building them in Lua: `git add` / `git reset` on `.`. `git add` resolves a conflicted file even when a pathspec excludes it, so with conflicts the paths come from git's own lists, read in slices.
- **Hunks and selected lines (0.6.3):** `lua/vcs/patch.lua` is pure: it parses the shown diff, keeps hunk counts, CRLF bytes and no-newline markers as data, and builds a patch from selected added and removed lines. Staging omits unselected additions and turns unselected removals into context; unstaging does the opposite and applies the patch with `--reverse`. Git applies it with `git apply --cached` from stdin (all or nothing) after checking the index/HEAD/worktree fingerprints still match the diff; a stale diff is refused, and the next read leaves unfolded files unfolded with the cursor on the next hunk. New files are refused when untracked, deleted files use deleted-file headers only when all their lines are chosen, and combined diffs, binary parts, submodules and cut hunks are refused. `s`/`u` on a file line or group keep the old whole-file path.
- **Chosen parts for jj (0.6.3):** the status view keeps the chosen whole files, hunks or lines and the fingerprint (type, mode, link target or content hash) shown when chosen; faces mark them and the header counts them. `jj commit -i` runs with an argv diff editor that copies prepared files into `$right`: the helper first checks `$right` against the shown fingerprints and `$left` against the parent text, then makes `$right` equal `$left` and puts back only the chosen parts (whole files including symlinks and modes from the kept right entries, partial files from the computed target). A changed working copy makes the editor exit nonzero so jj commits and loses nothing and the choice stays; the prepared directory is 0700 and removed on success, refuse, failure and cancel. Conflicted, binary-part, symlink-part, renamed-part, submodule and cut-hunk choices are refused.
- **Asks first:** before staging a file that still has conflict markers, and before acting on files whose buffers have unsaved changes (Git and jj read the disk). A new file above jj's `snapshot.max-new-file-size` is listed as left out, and again in the commit summary: jj only warns while it takes a snapshot, so the last list is kept for the reads without one.
- **Which repository:** `main.lua` clears `GIT_DIR`, `GIT_INDEX_FILE` and the like. Git sets them for its commit editor, and they would lead every git started from cub to that repository.
- **A jj working copy with several parents** has no revision with the text below it; `parent_text` takes it from the left side jj lays out for a diff program. Blame then reads `@` itself and counts its lines as not committed.
- **Safety:** pull is `--no-rebase --ff-only --no-autostash`; push names its refspec without `+`; a jj bookmark is pushed only when the tracked remote one has no commit it lacks, and a deleted bookmark is not pushed at all.
- **Passwords:** stdin is `/dev/null`, `GIT_TERMINAL_PROMPT=0`; with an `SSH_ASKPASS` file ssh is told to use it (`SSH_ASKPASS_REQUIRE=force`), otherwise the user's ssh command gets `-o BatchMode=yes`.
- **History and commit views** (`lua/cmd/vcs_log.lua`): `history` reads a page (`PAGE = 100`, `limit + 1` to learn there is more) with NUL-separated records, emits commits as slices arrive, and asks for the next page when the cursor or scroll bottom is near the end. Git uses `--skip`/`-n` for the repository and `-n skip+limit` with client-side skipping for `--follow` (which ignores `--skip`); a filter scans and stops the job after a page. jj uses `-n` likewise and kills the job after a page. Refs are one `for-each-ref` or the log template; diff text is bounded (`MAX_DIFF_BYTES`) and lines are cut at 5,000 with a note. A view stops its job on `C-g`, `q`, hiding or killing the buffer. The commit view reuses `vcs.parse_diff` and the diff faces; files come from raw+numstat in one command (first parent for merges, `--root` for roots), diff sections are mapped by exact quoted headers, and `RET` visits the line.
- **Branches and bookmarks** (`lua/cmd/vcs_branches.lua`): the prompt completes branches/bookmarks and previews a branch through the same `history` with a backend `rev` (ref or jj revset); switching re-checks the listed commit id before `git switch` (remote: `--track`) or `jj new`, so a moved or gone branch is refused. jj refuses a conflicted bookmark before running. Creating uses `git switch -c` or `jj bookmark create -r @`. After switching, `autorevert.check_all` merges or reloads open buffers as usual and the repository is invalidated.

---

## 17. Dired Commands on File Contents (0.6.1)

`lua/cmd/dired_tools.lua` (commands in its header): shell commands, differences, compression,
search and replace.

- **Programs** run through `proc.start`. Work with several steps (list an archive, check it,
  unpack it) is a task coroutine that each program's `on_exit` resumes; prompts are all asked
  before it starts. `dired_stop_jobs` kills the programs and timers; `quit` hooks remove
  unfinished results.
- **Results** are built in `.cub-tmp-N` beside the target and renamed into place, so a failed
  or stopped run leaves nothing. A single file loses its original after success (as with
  gzip); packing and unpacking archives keep theirs.
- **Unpacking** lists the archive first and refuses absolute names, `..`, and members below
  something that is not a directory (a link leading outside).
- **Shell commands** go to `sh -c` with every name single-quoted and `./` before a leading
  dash; the `?` form is one script with a subshell per file and the last failure's status.
- **Differences** use `diff.lines`; above 8 MB together the `diff` program runs instead and
  its output is shown in the same way (cut at 4 MB). Binary files go to `cmp`.
- **Search** reads files (or their buffers) in 8 ms timer slices. Query replace is
  `cmd.search`'s loop run once per file with a match, one undo step each.

---

## 18. Language Servers (0.6.2)

`lua/lsp.lua` (API in its header) decides which servers serve a buffer and keeps them alive; `lua/lsp/client.lua` is one process and its protocol; `lua/lsp/servers.lua` is the table of servers per major mode. Diagnostics, hover, definition, symbols and completion are built on `lsp.request`, `lsp.clients`, the `lsp_attach` / `lsp_detach` / `lsp_notification` hooks and `lsp.apply_workspace_edit`.

- **Processes.** One per (name, root), shared by buffers; a buffer may have several (pyright and ruff). The root is the nearest directory holding the first root marker, else the second, and so on, else the file's. Started after a window shows the buffer (a 0 ms timer, so mode hooks and `.dir-locals.lua` can still turn LSP off, never on); ended `lsp_linger_ms` after the last buffer. Nothing `.dir-locals.lua` can set starts a program or chooses which one starts; its new 0.6 variables (`lsp`, `lsp_inline_diagnostics`, `lsp_signature_help`) only tune LSP, and `lsp_servers` is not buffer-local. A crash restarts with doubling pauses, five within five minutes give up. A protocol error (output that is not a message) ends the server without restart. Leaving cub runs the `exit` hook: `shutdown`, `exit`, at most 250 ms, then TERM/KILL as for every program.
- **Nothing blocks.** `proc.start` with callbacks only. A message body is joined once from its pieces. Sync costs a `watch` per server while typing; the send happens before a request or after `lsp_sync_delay_ms` without an edit (one timer, not one per key). Nothing is armed when nothing is pending.
- **Text.** `lsp.text.watch` gives incremental changes; full text for servers that want it, whenever `take()` says so, and for a buffer with a lone `\r` (servers count it as a line end, cub does not). utf-8 is offered first. Malformed UTF-8 reaches a utf-16 server as one U+FFFD per byte and a utf-8 server as `?`, so both count the same units as cub does. Files above `lsp_max_file_bytes` are left out. Server edits, diagnostics and navigation are refused for a buffer with a lone `\r`, with one message.
- **Files on disk are not watched.** `client/registerCapability` is accepted and ignored; servers learn of changes from `didSave` and the open buffers, so a file changed outside cub and not open is seen only when the server looks for itself.
- **Edits from servers** resolve every position against the text before the edit (inserts at a place first, in the order given), refuse overlaps, and are one undo step per buffer. Files not open are opened without being shown and left unsaved. Each request takes a snapshot of the buffers the client held and their gens (`open_docs`): for the first edit of a buffer not in it, the buffer must be unmodified and the same as on disk or the edit is refused naming the file; one in it whose gen moved is refused too. Only then is a buffer given to the server, so it sees it before any later request. A running command's snapshot is advanced after its own edit lands, so a series of `workspace/applyEdit` works, and typing in between still refuses. A file-operation question keeps the snapshot taken when the edit arrived and checks it at Yes; an unasked unversioned server edit is refused while the target has changes not yet sent to that server. Creating, renaming and deleting files is asked about first. An answer that would edit text changed since its request is dropped with a message: a resolved code action, an unversioned workspace edit sent while an executeCommand is pending, and a completion's later additional edits.
- **Questions** (`window/showMessageRequest` and creating, renaming or deleting files) do not take the keyboard or open a prompt by themselves: they are announced in the echo area and `M-x lsp_answer` answers; a pending question is dropped when its client stops, crashes or restarts. A file operation question says when a delete is recursive or a target is overwritten, and marks paths outside the server's root as outside the project.
- **Features.** `lsp/diagnostics` keeps what each server reports per path (pushed and pulled apart), moves the offsets with every edit and draws them in one function (`decorate`): underlines through `decor`, messages at line ends through `inline`, which moves no text and is set only when it differs; a report for a text that has changed since it was sent is dropped. Diagnostics and symbol lists of tens of thousands are converted, placed, sorted, decorated or built in timer slices of at most 4 ms; only decoding one message may take longer. `lsp/navigate`, `lsp/hover` and `lsp/refactor` ask with `lsp.gather` and drop answers once point or text have moved on; a command only opens a prompt when nothing else is waiting for keys. The hover popup puts the diagnostics at point above the server's documentation, or alone when there is none. `xref` holds the per-window jump stack (`M-,` uses it before the mark ring) and the list with preview; files that are not open are previewed in throw-away buffers no server hears of. Hover and completion popups share `popup_place`. Signature help goes to the echo area: a popup would fight with the completion popup. The core offers no gutter marks, so there are none.
- **Edits keep point.** An edit is narrowed to what differs from the text the server saw, line by line, before it is applied, so a formatter that sends the whole file moves nothing it did not change and malformed UTF-8 bytes the server saw as `?` or U+FFFD stay as they were; a changed range that holds malformed bytes is refused.
- **Limits.** A server that stops reading its input has its outgoing queue bounded at 8 MiB: the next message is not queued, the server is stopped with a message and restarted by the crash rule, which reopens its buffers. A full-sync server costs one encoding of the whole text per pause (about 30 ms for 1 MB).

---

## 19. Inline Text (0.6.2)

Text a view shows but the buffer does not have: type hints and messages. Point, mark, selection, copying, search, mode line columns and byte positions know nothing of it.

- **Core** (`src/inline.c3`, `cub_view_set_inline`): a view holds a copy of `{ pos, text, face, kind }` items sorted by pos; line breaks and control characters become a space. `AT` text is drawn before the character at pos; `END` text after the last character of pos's line.
- **One walk**: `LineIter` adds the `AT` items before a cluster to the line's width, so drawing, the cursor, clicks, horizontal scrolling, wrapping and tab stops (measured from what is seen) agree. The cursor at pos is at the character, after the inline text, as in VS Code; moving by character skips the text, a click on it gives pos, the selection does not paint it.
- **Wrapping**: the text goes with the character after it. At a line's end it goes with the last character and moves down with that word when it does not fit (a line of one word too long for that is split before its last character, as a long word is). Before one character it takes at most the row's width less two cells and is cut with an ellipsis.
- **`END` text** takes no part in any measurement and never wraps: it starts one cell after the line's end (after the fold marker on a fold header) and is cut with an ellipsis at the window edge. A click on it gives the item's pos.
- **Fonts**: the view's base family with the face's family, bold and italic; the face's scale is ignored, so inline text never changes a row's height.
- **Caches**: the set has a revision, 0 when empty and never reused, in `MeasureKey` with the width cap; every measuring cache validates against it.
- **`HIDE` ranges (0.7.5)**: clusters starting in one take no width and are not drawn; `LineIter` steps over them like any other, so everything that measures agrees. A view with hidden text lays out as if the text were deleted (`test_inline_hidden_like_deleted`), except that the hidden end of a line stays on the row before it and hidden spaces are no place to wrap. An `AT` item inside shows in the text's place (bullets) and is selected with it. Line breaks are never hidden.
- **`IMAGE` items (0.7.5)**: a picture below the last row of its line; its height is part of that row's `height` and also in `below`, which text, cursor and selection leave out. Fold headers show none.
- **Lua** (`lua/inline.lua`): named groups per buffer or view, like decoration namespaces. Items of buffer groups stay with their character (an insert at pos moves them, deleting the character removes them; undo does not bring them back). Only the visible lines and a page on either side are pushed. Vertical motion keeps the column seen (`View:visual_column`), except in a rectangle, which is made of buffer columns.

---

## 20. Terminals

`lua/terminal.lua` (API in its header) over `src/api_term.c3`, on §12 for the program and libghostty-vt for what its output means.

- **The library** is linked statically and only its own functions are declared, in `ghostty_c.c3`; a test compares every struct and constant with what the library says about itself. The C ABI is stable for 1.x, the Zig version it is built with is not, so the built library for x86_64 is in the repository; `scripts/build.sh` makes it, with its version and checksums.
- **The program** gets a pseudo-terminal as all of its streams, in a session of its own, so it is spawned like any other. Closing means `HUP` instead of `TERM`, which interactive shells ignore. Output goes from the ring into the terminal without passing Lua; Lua hears that there was some, at most every 16 ms.
- **Two ways to show it.** While typing, a view draws the terminal's cells and the program's cursor. While reading, it draws its buffer like any other view, so point, search, selection and packages work; Lua keeps the text equal to scrollback and screen. Both put every character on the same pixel (tested), so going from one to the other moves nothing.
- **The text** is brought up to date by the rows below the first one that was on screen last time; those above cannot change. Two tracked references into the library's rows tell how many rows have left the top. While there is a selection nothing is updated. In the background nothing is, either.
- **Colors** of that text are not faces of the table of 255: the runs of each row are kept with the text, and the rows on screen become spans of faces that live for one frame.
- **One render state** per terminal: an update takes the changes out of the terminal, so a second one would miss them.
- **Unfinished frames** (synchronized output) leave the last one on screen, for a second at most.
- **Keys** are taken before the keymaps, but after prompts, popups and started key sequences (`keymap.capture`). A character comes as `TEXT`; its `KEY` event is dropped.
- **Lines and blocks** (U+2500 to U+259F) are carried on to the edges of their row, which fonts leave free.

---

## Headless Screen Driver (for Agents and Scripts)

`require("screen")` drives `cub` headlessly through the real event path (`cub_dispatch`), the real software renderer (`ui_draw`), and a real font, under a deterministic script-controlled clock. Nothing in normal windowed runs executes it or pays per-frame cost.

### Example

```lua
local S = require("screen").open { width = 1000, height = 640, font_px = 20 }
S.keys("C-x 3")
S.type("hello world")
S.click(400, 300)
S.drag(996, 40, 996, 500, { steps = 8, delay_ms = 16 })
S.wheel(400, 300, -3)
S.step(16)
S.resize(800, 600)
S.shot("/tmp/a.png")
print(S.dump())
```

Run with `./build/cub --batch script.lua`.

### Lua API (`require("screen")`)

- `screen.open(opts?) -> S`: opens an offscreen BGRA framebuffer with a real font and enables the deterministic virtual clock. Options: `width` (800), `height` (600), `font_px` (16), `font` / `font_path` (explicit font file), `font_family` (fontconfig family, default `"monospace"`), `load_init` (false; user `~/.config/cub/init.lua` is skipped unless true), `start_ms` (1000), `scale` (1, the display scale, 0.5..4; `width`/`height` stay physical pixels). Headless runs never read or write window state and never touch a display. Raises a clear error if the requested font file or family is missing.
- `S.keys(seq)`: dispatches space-separated key chords (`"C-x 3"`, `"M-x"`, `"enter"`).
- `S.type(text)`: dispatches UTF-8 `TEXT` events character by character.
- `S.move(x, y, mods?)`: dispatches a hover `MOUSE_MOVE` event (`button = 0`).
- `S.click(x, y, button?, mods?)`: dispatches `MOUSE_DOWN` + `MOUSE_UP` (default left button 1).
- `S.drag(x0, y0, x1, y1, opts?)`: presses, interpolates `steps` (6) motion events with optional `delay_ms` (0) clock advances, and releases (`button`, `mods`).
- `S.wheel(x, y, dy, dx?, mods?)`: dispatches `SCROLL` (positive `dy` = up, negative = down).
- `S.resize(w, h)`: reallocates the framebuffer and dispatches `RESIZE`.
- `S.set_scale(s, w?, h?)`: changes the display scale as a compositor would, with the new framebuffer size if given, in one `RESIZE` (config re-applied, pixel scroll offsets rescaled).
- `S.step(ms)`: advances the virtual clock by `ms`, firing every due timer at its exact scheduled timestamp via `EV.TIMER`, then redraws. No timers or animations run outside `step`.
- `S.shot(path, opts?)`: renders via `ui_draw` and writes a PNG (zero external dependencies). Options: `x`, `y`, `w`, `h` (crop region), `zoom` (integer pixel scale 1..16).
- `S.dump(opts?)`: returns a compact, deterministic text representation read directly from the rendered `UiView.rows`, layout rects, cursor, selection, scrollbar, expanded mode line, and echo area (respects variable row heights). Option: `faces = true` appends per-row face span ranges.
- `S.diff(path_a, path_b, opts?)`: compares two same-size PNGs and returns `{ width, height, x, y, w, h, total_pixels, diff_pixels, diff_ratio, out }`. Options: `out` (write a cropped magenta-highlighted difference PNG), `zoom` (scale factor, default 2 when pixels differ).
- `S.now()`: current virtual clock in milliseconds.
- `S.close()`: restores the real system clock.

### Live Session (`cub --screen`)

For step-by-step interactive control from an external process without restarting `cub`:

- `./build/cub --screen [files...]` — reads one command per line from stdin, writes `OK <bytes>\n<payload>\n` or `ERR <bytes>\n<msg>\n` to stdout.
- `./build/cub --screen --socket /tmp/cub.sock [files...]` — listens on a local Unix socket (`chmod 0600`, unlinked on `quit`).

Supported commands: `open [w] [h] [font_px] [font_or_family] [scale]`, `scale <s>`, `keys <seq>`, `type <text>`, `move <x> <y> [mods]`, `click <x> <y> [btn] [mods]`, `drag <x0> <y0> <x1> <y1> [steps] [delay_ms]`, `wheel <x> <y> <dy> [dx] [mods]`, `resize <w> <h>`, `step <ms>`, `shot <path> [x y w h zoom]`, `dump [faces]`, `diff <a> <b> [out] [zoom]`, `eval <lua>`, `quit`.

### Off-Screen Wayland (`scripts/offscreen.sh`)

For features that require a real compositor (keyboard layouts, HiDPI scaling, fullscreen, drag-and-drop, touchpad gestures):

```sh
scripts/offscreen.sh --out /tmp/cub.png -- README.md
scripts/offscreen.sh --driver 'python3 my_ei_driver.py' -- README.md
```

Runs `kwin_wayland --virtual` inside an isolated temporary `XDG_RUNTIME_DIR`, `HOME`, `XDG_CONFIG_HOME`, and `dbus-run-session` with `DISPLAY` unset, captures PNGs via KWin `ScreenShot2`, and cleans up processes and temporary files on exit.
## Document model (doc)

Release 0.7.0 adds `lua/doc.lua`, one document model shared by Org and
Markdown, with parsers in `lua/doc/org.lua`, `lua/doc/markdown.lua` and shared
inline helpers in `lua/doc/inline.lua`.

For Org, a document is an array of sections: the preamble (when non-empty) and
one section per line matching `^%*+[ \t]`.  Splitting is one context-free pass
over lines starting with `*`; no section body is parsed when a file is opened.
A section stores its exact source text, byte length, line count, heading fields
(level, TODO keyword, priority, title range, tags) parsed from the heading line
only, and a lazily parsed, cached `blocks` array.  Ranges inside a section
(heading title/tag ranges, body blocks and their inline trees) are relative to
the section start; `tree:start_of(section)` and the `tree:abs_start`/`abs_finish`
helpers give document positions.  Prefix sums of byte and line lengths are valid
up to `_prefix_n`; an edit lowers that to the first touched section and the sums
are extended lazily.  Heading nesting (parent, children, siblings, subtree) is
computed from the section array when asked.

`tree:apply_edit` (driven by `doc.for_buffer`'s `after_change` hook) re-splits
only the touched text plus one neighbouring section on each side, reusing old
section tables whose source is unchanged; prefix sums and cached bodies of
untouched sections stay intact.  Sections over 64 KB parse in coroutine slices
driven by a 2 ms timer, returning the previous blocks with `section.stale` set
until the new blocks are ready.  Parser errors are raised, never turned into an
unknown block.  The completeness test checks every nonblank byte of every
section against node ranges; only blank-line whitespace may be uncovered.

Inline markup is parsed on demand for one block with `doc.inline(tree, node)`:
bold, italic, underline, strike-through, code, verbatim, links, plain URLs,
images, timestamps (dates, times, ranges, repeaters and warnings), footnote
references, statistics cookies, tag/radio targets, line breaks, entities and
math.  The inline tree uses the same section-relative byte positions.

Markdown still uses the earlier flat tree for now; Stage 3 moves it onto the
same sections model.  Org follows org-syntax and Markdown implements CommonMark
0.31.2 plus GFM tables, task lists, strikethrough, extended autolinks,
footnotes and YAML front matter.  `scripts/org_oracle.el` prints
`org-element-parse-buffer` nodes for comparison, and
`test/data/doc/commonmark_examples.json` stores the spec examples; the
Markdown test renders the tree to HTML in Lua and reports the pass count.
