# cub

A spiritual successor to Emacs built around **simplicity**, **performance**, and **extensibility**.

**cub** pairs a small, fast **C3 core** (text storage, files, window, rendering) with a hackable **LuaJIT layer** that owns everything with a name: keymaps, commands, undo, the kill ring, prompts, hooks and configuration.

> **Status:** `v0.2.0`: a single-buffer editor whose every command is Lua, with Emacs-style word, line and indentation editing, incremental search and query-replace, a kill ring, a mark ring, autosave with recovery, and a user `init.lua`.

See [DESIGN.md](DESIGN.md) for the architecture, the C3 ↔ Lua boundary and the roadmap.

## Build & Test
Requires the C3 compiler (`c3c`), a C compiler and `make`. LuaJIT is vendored in `vendor/luajit` and linked statically.

```sh
scripts/build_luajit.sh                       # once: builds vendor/luajit/src/libluajit.a
c3c build                                     # -> build/cub
c3c test                                      # C3 unit, oracle and stress tests
for f in test/lua/test_*.lua; do ./build/cub --batch "$f" || echo "FAIL $f"; done
```

```sh
./build/cub [path/to/file]                    # a missing file opens empty and is created on save
./build/cub --batch script.lua [args...]      # headless: run a Lua script, exit 0 or 1
```

The font comes from `cub.config.font_path`, else the first match of `fc-match monospace`.

## Keybindings
`C-` is Ctrl, `M-` is Alt (left Alt; AltGr types characters), `S-` is Shift. Every motion extends the selection when Shift is held.

| Action | Key |
| :--- | :--- |
| Move by character / line | `Arrows` |
| Line start / end, page up / down | `Home` / `End`, `PgUp` / `PgDn` |
| Buffer start / end | `C-Home` / `C-End` |
| Word forward / backward | `C-Right` / `C-Left` |
| Paragraph forward / backward | `C-Down` / `C-Up` |
| Select all / clear selection | `C-a` / `C-g` or `Esc` |
| Copy / cut / paste | `C-c` / `C-x` / `C-v` |
| Cycle the pasted text through the kill ring | `M-y` (right after a paste) |
| Undo / redo | `C-z` / `C-S-z` or `C-y` |
| Kill word forward / backward | `C-Delete` / `C-Backspace` |
| Upcase / downcase / capitalize word | `M-u` / `M-l` / `M-c` |
| Kill to end of line (repeats append) / kill whole line | `C-k` / `C-S-k` |
| Duplicate line or selection | `C-S-d` |
| Move line or selection up / down | `M-Up` / `M-Down` |
| Join with next line | `C-j` |
| Open line below / above | `C-Enter` / `C-S-Enter` |
| Indent (line or selection) / dedent | `Tab` / `S-Tab` |
| Newline keeping the indentation | `Enter` |
| Search | `C-f`; in the prompt `Enter` or `C-f` next, `S-Enter` previous, `Esc` done |
| Query-replace | `C-h`; then `y` replace, `n` skip, `!` replace all, `q` or `Esc` stop |
| Go to line | `M-g` |
| Matching bracket | `C-]` |
| Jump back (mark ring) | `M-,` |
| Recenter on the cursor | `C-l` |
| Open file (`Tab` completes paths) | `C-o` |
| Save / save as | `C-s` / `C-S-s` |
| Revert from disk | `C-S-r` |
| Quit (asks twice when there are unsaved changes) | `C-q` or window close |
| Scroll | Mouse wheel |

Prompts keep a history per prompt: `Up` / `Down` cycle through it.

## Configuration
cub loads `~/.config/cub/init.lua` after its defaults. An error in it, or a setting with a bad value, is shown on the echo line and the defaults stay in effect.

```lua
local c = cub.config
c.font_path = "/usr/share/fonts/TTF/JetBrainsMono-Regular.ttf"
c.font_px = 18
c.indent_width = 4
c.trim_trailing_whitespace = true
c.ensure_final_newline = true
c.ui.line_numbers = "absolute"     -- "none" | "absolute" | "relative"
c.ui.cursor_style = "block"        -- "bar" | "block"
c.ui.colors.bg = 0x101014

-- Commands are Lua functions. Keys use the notation above; a sequence such as "C-c d" makes
-- its first key a prefix (here it would replace copy), so prefer free keys.
cub.command("insert_date", function()
  local v = cub.view.current()
  cub.edit.insert(v.buf, v:point(), os.date("%Y-%m-%d"))
end, "Insert today's date")
cub.bind("M-d", "insert_date")

cub.hook("after_save", function(buf) cub.echo.show("wrote " .. buf.path) end)
```

| Setting | Default | Meaning |
| :--- | :--- | :--- |
| `font_path` / `font_px` | `fc-match monospace` / `20` | Font file and pixel size |
| `indent_width` / `indent_with_tabs` | `2` / `false` | Indent unit for `Tab`, `S-Tab` and `Enter` |
| `trim_trailing_whitespace` / `ensure_final_newline` | `false` / `false` | Applied on save |
| `word_char(ch)` | letters, digits, `_`, non-ASCII | What word commands treat as a word character |
| `kill_ring_size` | `60` | Entries kept in the kill ring |
| `autosave_idle_ms` / `autosave_keystrokes` | `2000` / `300` | Autosave after this idle time or this many edits (`0` = off) |
| `ui.pad_x` / `ui.pad_y` | `16` / `12` | Text padding in pixels |
| `ui.tab_width` | `2` | Columns per tab stop |
| `ui.line_numbers`, `ui.cursor_style` | `"relative"`, `"bar"` | Gutter and cursor |
| `ui.highlight_current_line`, `ui.show_scrollbar` | `true`, `true` | |
| `ui.colors.*` | see `lua/core.lua` | `0xRRGGBB` colors |

Hooks: `before_change`, `after_change`, `pre_command`, `post_command`, `before_save`, `after_save`, `buffer_opened`. The full Lua API is documented at the top of each file in [`lua/`](lua).

## Files and autosave
- Saving writes a temp file, syncs it and renames it over the original: a crash never leaves a half-written file. Symlinks and file permissions are kept.
- If the file changed on disk since it was opened or saved, saving asks before overwriting.
- Unsaved changes are autosaved to `#name#` next to the file, readable only by you. Opening a file with a newer autosave offers to recover it; declining keeps the autosave untouched until you save, revert or open again. Saving deletes it.

## Limitations in `0.2`
One buffer and one window; no mouse selection, `M-x`, modes, syntax highlighting or regex search. Very long lines (100k+ characters) make each keystroke on them slow.
