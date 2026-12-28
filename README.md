# cub

A spiritual successor to Emacs built around **simplicity**, **performance**, and **extensibility**.

**cub** pairs a small, fast **C3 core** (text storage, files, window, multi-view rendering, faces/spans) with a hackable **LuaJIT layer** that owns everything with a name: buffers, windows, modes, keymaps, commands, the minibuffer, undo, the kill ring, hooks, variables, faces and configuration.

> **Status:** `v0.7.7`: structural editing of brackets and expressions, and changing or deleting a pair; merge conflicts resolved in the buffer; a compile command; next and previous place in search results; TODO highlighting; Dired narrows as you type; back to the last change; fuller help pages; a Wayland clipboard that works at once and in full; soft wrapping at a column; Org text shown indented under its heading; Org and Markdown show text without its markers, with bullets and pictures; quick capture; todo states of your own; headings that move between files and into an archive; tables in Org and Markdown that align themselves as you move through them; an agenda of the coming days and all open todos (`C-c a`); notes with a journal, search, links and renaming (`C-c n`); todos in Org with priorities, tags, scheduled dates, deadlines, repeating dates and the time they were done; writing in Org and Markdown (folding, moving sections, lists, checkboxes, links, heading list); Git and jj (`C-x g`, `C-x v`): stage or choose single changes and lines, commit, pull, push, history, branches and bookmarks, blame, changed lines marked beside the text; language servers, several per file (completion, errors, documentation, definitions, symbols, rename, formatting); searching files with `rg` and `fd` as you type; projects (`C-x p`); files changed outside are merged into your edits; Dired runs shell commands, compares, compresses and replaces across files; actions on any candidate (`C-.`); completions at the cursor while you type; search lines, switch buffers and go to a line with a preview; every prompt lists its candidates while you type, words in any order, with notes; syntax highlighting with Tree-sitter for Lua, C3, C, JSON, TOML, YAML, Markdown, Python, Rust and Go, with folding and selection by syntax; sharp text at any display scale, keyboard layouts and dead keys, emoji and wide characters, `F11` fullscreen, file drops; prose mode with proportional fonts, larger headings and monospace code; smooth scrolling, soft wrap, code folding, narrowing, follow and scroll-all modes, fill-column ruler and visible whitespace; themes (Gruber Darker, Doom One, Catppuccin, Gruvbox and your own), font families with bold, italic and fallback fonts, tabs, window layout undo, header lines, full mouse support; keyboard macros, registers, bookmarks, rectangles, themes, safe saving and quitting, auto-revert, `.editorconfig`, remembered positions and history; auto pairs, indentation, comments, bracket motion, `occur`, live Lua eval and which-key; classic minibuffer completion with `*Completions*`, `dabbrev` (`M-/`), native **Dired** and **wdired** (`C-x d`, `C-x C-j`, `C-x C-q` inline batch file renaming), true multi-buffer `find-file` (`C-x C-f`, `C-x 4 f/b/d`), live font zoom (`C-x C-+`/`C--`/`C-0`), basic mouse support (click-to-focus/place point, drag-to-select, shift-click, wheel scroll on hovered window), Wayland + X11 windowing, plus all `0.3` Emacs fundamentals (splits, nestable minibuffer, major/minor modes, faces & decorations, `M-x`, `C-h` introspection, isearch/query-replace, autosave/recovery).

See [DESIGN.md](DESIGN.md) for the architecture, the C3 ↔ Lua boundary and the roadmap.

## Install
The newest release for 64-bit Linux (glibc 2.34 or newer, with the usual Wayland, X11 and OpenGL libraries of a desktop):

```sh
mkdir -p ~/.local/bin
curl -fsSL https://github.com/sudhanv09/cub/releases/latest/download/cub-linux-x86_64.tar.gz | tar -xz -C ~/.local/bin --strip-components=1 cub-linux-x86_64/cub
```

For one version, replace `latest/download` with `download/v0.7.7`. `scripts/build_grammars.sh` builds the tree-sitter
grammars for more languages.

## Build & Test
Requires the C3 compiler (`c3c`), a C compiler, `make`, and Wayland/X11 client dev libraries (`wayland-client`, `wayland-cursor`, `wayland-egl`, `xkbcommon`, `X11`). LuaJIT is vendored in `vendor/luajit` and linked statically.

```sh
scripts/build_luajit.sh                       # once: builds vendor/luajit/src/libluajit.a
scripts/build_grammars.sh                     # optional: builds c3, markdown, markdown-inline grammars
c3c build                                     # -> build/cub
scripts/test.sh                               # quick tests: C3, and the Lua files side by side
scripts/test.sh vcs org                       # only the Lua files with "vcs" or "org" in their name
c3c test                                      # everything one after another, with leak checks: before a release
```

```sh
./build/cub [files-or-dirs...]                # every argument opens; directories open in Dired
./build/cub +12 a.lua b.lua:30:5              # positions: +LINE[:COL] before a file, or FILE:LINE[:COL]
git diff | ./build/cub -                      # open piped text, once all of it is there
./build/cub -- --odd-name                     # after "--" everything is a file
./build/cub --clean                           # without your init.lua and themes: is it cub or your configuration?
./build/cub --init try.lua                    # with another file instead of ~/.config/cub/init.lua
./build/cub --version                         # and --help
./build/cub --batch script.lua [args...]      # headless: run a Lua script, exit 0 or 1 (no init.lua; see cub.load_init)
```

The font is `cub.config.font_family` (default `monospace`, resolved with `fc-match`), or the file
`cub.config.font_path`; `M-x set_font` picks an installed family. Bold and italic faces use the
family's real variants (without an italic one the letters are slanted), and glyphs the font lacks come from fallback fonts. Faces take `bold`,
`italic`, `family` and `scale` (a number; the face's glyphs are that many times the base size),
where extra families are defined with
`require("fonts").define("serif", { family = "Noto Serif" })`. In a monospace view every grapheme
cluster keeps the display cells below, scaled by the face's `scale` when set, with kerning only
between single-codepoint clusters. Control characters show as `^L`, `^?` in the `escape` face.

**Variable pitch.** `M-x variable_pitch_mode` (or the buffer-local `cub.config.variable_pitch`)
switches a buffer to the proportional `prose` family, named by `cub.config.prose_font_family`
(default `sans`): glyphs then use their own font's advances and kerning, and a row is as tall as
its tallest span, with one shared baseline. The gutter, mode line, tabs, echo area and prompt
stay in the main font. `heading` is bold at scale 1.25, `emphasis` is italic, and `code` uses
the `mono` family with a background, so code inside prose keeps monospace cells. Vertical motion
keeps the pixel x in a proportional view and the display column in a monospace view.
A grapheme cluster is as wide as its base glyph's own advance and its marks add nothing; kerning
applies only between single-codepoint clusters. A face's `scale` scales the run's font and
advance, while a run boundary inside a cluster takes effect at the next cluster.

Text moves and edits by **grapheme cluster** (UAX #29): `C-f`, `C-b`, `C-d` and Backspace step
over one visible character, so a family emoji, a flag, a decomposed accent, a Hangul syllable or
an Indic conjunct is never split. Display width follows Unicode: ASCII, Latin and most marks are
one cell, East Asian wide and fullwidth characters and emoji presentation are two cells, and
combining marks, joiners, variation selectors and skin-tone modifiers take no cell of their own;
tabs advance to the next tab stop. One generated table
(`src/unicode_tables.c3`, from the Unicode 17.0.0 UCD, ASCII on a fast path) is the single source
for both the C3 renderer and the Lua layer; regenerate it with
`python3 scripts/gen_unicode.py [UCD_DIR]`. There is no shaping, no right-to-left layout and no
colour emoji: a ZWJ sequence shows its first glyph in its two cells, but still moves and deletes
as one character.

## Keybindings
`C-` is Ctrl, `M-` is Alt (left Alt; AltGr types characters), `S-` is Shift. Emacs bindings are the default; set `cub.config.keys = "cua"` in `init.lua` to use the `0.2` CUA bindings instead. Arrow keys and Shift-selection work in both schemes. Characters, shifted symbols, AltGr, dead keys and Compose come from the active XKB layout on Wayland and X11; switching layout while running takes effect immediately. On a non-Latin layout, `C-` and `M-` chords still resolve to the Latin key in the same position, so `C-/`, `M-<` or `C-x (` work on German, French and Russian layouts.

| Action | Emacs Key |
| :--- | :--- |
| Move by character / line | `C-f` / `C-b`, `C-n` / `C-p` (or `Arrows`) |
| Line start / end, page down / up | `C-a` / `C-e`, `C-v` / `M-v` (or `Home`/`End`, `PgDn`/`PgUp`) |
| Buffer start / end | `M-<` / `M->` (or `C-Home` / `C-End`) |
| Word forward / backward | `M-f` / `M-b` (or `C-Right` / `C-Left`) |
| Paragraph backward / forward | `M-{` / `M-}` |
| Jump back (from `M-.` / `M-?`, then the mark ring) / recenter | `M-,` / `C-l` |
| Forward again after jumping back from a reference | `C-M-,` |
| Jump to matching bracket | `C-]` |
| Expand / contract selection by syntax node | `C-=` / `C--` |
| Go to line | `M-g g` or `M-g M-g` |
| Go to the last change, then older ones / back | `C-x C-/` or `M-g ;` / `C-x C-?` or `M-g :` |
| Set mark (active region; `C-u C-SPC` pops mark; `C-SPC C-SPC` toggles off) | `C-SPC` |
| Jump through the global mark ring (marks in other buffers) | `C-x C-SPC` |
| Exchange point and mark / select all | `C-x C-x` / `C-x h` |
| Cancel prefix, region, minibuffer or search; stop a running macro (`C-g` only) | `C-g` or `Esc` |
| Kill region / copy region (none: the symbol at the cursor, more each time) / yank / yank-pop | `C-w` / `M-w` / `C-y` / `M-y` |
| Undo / redo | `C-/` or `C-_` or `C-x u` / `C-?` or `M-_` |
| Delete char forward / backward | `C-d` or `Delete` / `Backspace` |
| Kill word forward / backward | `M-d` / `M-Backspace` |
| Upcase / downcase / capitalize word | `M-u` / `M-l` / `M-c` |
| Kill to end of line / kill whole line | `C-k` / `C-S-Backspace` |
| Open line at point / join line / move line up & down | `C-o` / `M-^` / `M-Up` & `M-Down` |
| CUA keys: indented new line below / above | `C-Enter` / `C-S-Enter` |
| Indent / dedent / newline with auto-indent | `Tab` / `S-Tab` / `Enter` or `C-j` |
| Indent region / shift region | `C-M-\` / `C-x Tab` |
| Comment region or line end / comment line | `M-;` / `C-x C-;` |
| First non-blank (again: column 0) / one space, none, original / delete spaces / delete blank lines | `M-m` / `M-SPC` / `M-\` / `C-x C-o` |
| Transpose characters / words / lines | `C-t` / `M-t` / `C-x C-t` |
| Kill up to and including a character | `M-z` |
| Fill paragraph / upcase, downcase region | `M-q` / `C-x C-u`, `C-x C-l` |
| Bracket expressions: forward, back, up, down, kill, mark | `C-M-f` / `C-M-b` / `C-M-u` / `C-M-d` / `C-M-k` / `C-M-SPC` |
| Matching bracket / mark word, paragraph | `C-]` / `M-@`, `M-h` |
| Insert next key literally / repeat last command | `C-q` / `C-x z` (then `z`) |
| Position info / count words | `C-x =` / `M-=` |
| Incremental search forward / backward | `C-s` / `C-r` (`C-s`/`C-r` repeat, `Enter` accept, `C-g` restore) |
| Query-replace | `M-%` (`y` replace, `n` skip, `!` all, `q`/`Esc`/`C-g` stop) |
| Search with a Lua pattern / replace with a pattern | `C-M-s`, `C-M-r` / `C-M-%` |
| List matching lines (`C-u`: Lua pattern) / search symbol at point | `M-s o` / `M-s .` |
| Pick a line with preview, in this buffer / in all open buffers | `M-s l` / `M-s L` |
| Search the files of the project (`rg`) with preview / find a file in the project (fd) | `M-s r` / `M-s f` |
| Recent files / insert file / replace buffer by another file | `C-x C-r` / `C-x i` / `C-x C-v` |
| Actions on the selected candidate or thing at point | `C-.` (`w` copy, `i` insert; Escape / `C-g` goes back) |
| Project: switch / buffer / Dired / kill buffers | `C-x p p` / `C-x p b` / `C-x p d` / `C-x p k` |
| Next / previous buffer; buffer or file list actions | `C-x Right` / `C-x Left`; `C-x C-b` then `s` `d` `x` `o` `g` |
| Window left, right, up, down / swap / turn the layout | `C-x C-arrow` / `C-x 4 s` / `C-x 4 t` |
| Resize window / fit to text / equal sizes | `C-x ^` `C-x }` `C-x {` / `C-x -` / `C-x +` |
| Tab: new / close / close others / rename | `C-x t 2` / `C-x t 0` / `C-x t 1` / `C-x t r` |
| Next / previous tab; buffer or file in a new tab | `C-x t o` / `C-x t O`; `C-x t b` / `C-x t f` |
| Undo / redo a change of the window layout | `C-c Left` / `C-c Right` |
| Next command in another window / kill buffer and window | `C-x 4 4` / `C-x 4 0` |
| Highlight symbol (again: off) / text / remove | `M-s h .` / `M-s h r` / `M-s h u` |
| Compile: run a shell command in the project root (remembered per project); in *Compile* stop / run again | `C-c c` (also `M-x recompile`, `compile_stop`); `C-c C-k` / `g` |
| Next / previous place of the last *Grep* / *Occur* / *Compile* list | `M-g M-n` or ``C-x ` `` / `M-g M-p` |
| Merge conflicts: next / previous; keep ours / theirs / both / base | `C-c ^ n` / `C-c ^ p`; `C-c ^ m` / `o` / `a` / `b` (in files with markers) |
| Next / previous occurrence of the symbol at point | `M-s h n` / `M-s h p` |
| Edit the lines of `*Occur*`: start / apply / discard | `e` / `C-c C-c` / `C-c C-k` |
| Top, middle, bottom of the window | `M-r` |
| Change / delete the brackets or quotes around the cursor | `C-c s c` / `C-c s d` (`M-2` first for the next ones out) |
| Select the word, string, brackets ... around the cursor, more each time | `C-=` |
| Put brackets or quotes around the selection or word | `C-c s w` |
| Take the next / previous expression into the brackets | `C-)` / `C-(` (`C-c s )` / `C-c s (`) |
| Put the last / first expression out of the brackets | `C-}` / `C-{` (`C-c s }` / `C-c s {`) |
| Replace the brackets with the expression at the cursor | `C-c s r` |
| Split / join brackets or strings | `M-S-s` / `M-S-j` (`C-c s s` / `C-c s j`) |
| Transpose expressions | `C-M-t` |
| Wrap in parentheses / insert character by code | `M-(` / `C-x 8 Enter` |
| Join next kill to the last one | `C-M-w` |
| Fold at point: toggle / close / open | `C-c f f` or `C-c Tab` / `C-c f c` / `C-c f o` |
| Close / open every fold | `C-c f M` / `C-c f R` |
| Narrow to the region / show the whole buffer again | `C-x n n` / `C-x n w` |
| Tutorial | `C-h t` |
| Find file / other window / save / save as | `C-x C-f` / `C-x 4 f` / `C-x C-s` / `C-x C-w` |
| Switch buffer / other window / kill / buffer list / read-only | `C-x b` / `C-x 4 b` / `C-x k` / `C-x C-b` / `C-x C-q` |
| Dired / jump to current dir / Dired other window | `C-x d` / `C-x C-j` / `C-x 4 d` |
| Git / jj status | `C-x g` |
| Split below / split right / other window | `C-x 2` / `C-x 3` / `C-x o` |
| Delete window / delete other windows / scroll other window | `C-x 0` / `C-x 1` / `C-M-v` |
| Font zoom in / out / reset | `C-x C-+` or `C-x C-=` / `C-x C--` / `C-x C-0` |
| Prefix argument (`C-u`, `C-u 4`, `C-u -`; digits and `-` with Meta) | `C-u`, `M-0`..`M-9`, `M--` |
| Expand word from open buffers / complete it in a prompt | `M-/` / `C-M-/` |
| Complete at point (the popup, at any length) | `C-M-i` |
| Execute named command | `M-x` |
| Evaluate Lua: expression / before point or region | `M-:` / `C-x C-e` |
| Describe key / command / variable / bindings / mode | `C-h k` / `C-h f` / `C-h v` / `C-h b` / `C-h m` |
| In `*Help*`: previous page, forward again, redraw | `l` / `r` / `g` |
| Where-is / apropos / lossage / `*Messages*` | `C-h w` / `C-h a` / `C-h l` / `C-h e` |
| Save modified buffers, asking about each | `C-x s` |
| Toggle fullscreen (leaving restores the previous size) | `F11` |
| Quit (asks about each modified buffer) | `C-x C-c` or window close |
| Focus window, place point, drag select, shift-click, wheel scroll | Mouse left click / drag / Shift+click / wheel |
| Select word / line (drag extends by it) | Double / triple click |
| Paste the primary selection | Middle click |
| Resize a split, scroll by the scrollbar, switch tabs | Drag the divider / drag or click the scrollbar / click the tab |
| Follow a `*Help*` link, pick a completion | Click it |
| Scroll sideways | Shift+wheel |

### Syntax highlighting
Lua, C3, C, JSON, TOML, YAML, Markdown, Python, Rust and Go are coloured from a syntax tree that follows every edit, in Markdown also the code inside fences. The colours come from the [theme](#themes). The tree also drives folding (`C-c f`), `C-M-f` and its relatives, and `C-=` / `C--`, which grow and shrink the selection by syntax.

Each language needs its grammar, a library named `libtree-sitter-<language>.so`. Distributions package most of them; `scripts/build_grammars.sh` builds C3 and Markdown, or the languages you name, into `~/.local/share/cub/grammars`. Without its grammar a file is shown as plain text. `M-x treesit_inspect` shows what is loaded and the node at point.

- `cub.config.treesit_max_bytes`: larger files stay plain text (2 MB); `0` turns highlighting off.
- `cub.config.treesit_extra_load_path`: one more directory to look for grammars, searched first.

### Org and Markdown (`org-mode`, `markdown-mode`)
`.org` files open in `org-mode`; `.md` / `.markdown` / `.mdown` files open in `markdown-mode`. Both share the same document editing commands and keys (command names `doc_*`); Org syntax is coloured from the document model for the visible lines: headings by level, emphasis, code, links, keywords, blocks, drawers, comments and checkboxes. Markdown keeps its tree-sitter colours when the grammars are installed and otherwise falls back to the document model (headings, emphasis, code/inline code, links, fences and checkboxes).

| Key | Action |
| :--- | :--- |
| `Tab` | Cycle a heading (folded, children, subtree); fold a block or drawer at its first line; elsewhere indent |
| `S-Tab` | Cycle overview, contents, all |
| `M-Ret` / `C-Ret` | New heading of the same level (or list item) / new heading after the current subtree |
| `M-Left` / `M-Right` | Promote / demote the heading, or outdent / indent a list item with its children |
| `M-S-Left` / `M-S-Right` | Promote / demote every heading in the subtree |
| `M-Up` / `M-Down` | Move the subtree or list item past its sibling |
| `C-c C-c` | Toggle a checkbox and update parent checkboxes and `[2/5]` / `[40%]` cookies |
| `C-c C-l` / `C-c C-o` | Insert or edit a link / follow the link at point |
| `C-c C-x C-f` | Follow with `*`, `/`, `_`, `=`, `~` or `+` to wrap or unwrap the selection |
| `C-c C-j`, `M-g i` | Pick a heading with preview |
| `C-c C-t` | Change the todo state: none, `TODO`, `DONE`, or the file's own (below); `C-u` asks for one; update parent `[2/5]` / `[40%]` cookies. `DONE` records the time as `CLOSED` (`org_log_done`). A heading with a repeating date stays open and its dates move on instead: `+1w` by one week, `++1w` to the next one in the future, `.+1w` to a week from today |
| `C-c ,` | Set the priority `[#A]`-`[#C]`, or remove it with `Space` |
| `C-c C-q` | Edit the heading tags, with completion from the file and `#+TAGS` |
| `C-c C-s` / `C-c C-d` | Set or edit `SCHEDULED` / `DEADLINE`; the prompt takes `2027-01-05`, `5`, `jan 5`, `fri`, `+3d`, `+2w`, `+1m`, `tomorrow` and an optional `14:30`, `14:30-16:00` or `14:30+1:30`. It shows the month; `S-Left` / `S-Right` move a day, `S-Up` / `S-Down` a week, `M-S-Left` / `M-S-Right` a month |
| `S-Left` / `S-Right` | On a date: a day earlier / later. Elsewhere they select, as everywhere |
| `S-Up` / `S-Down` | On a date: change the year, month, day, hour or minutes at point |
| `C-c C-w` | Move the heading and everything below it under another heading of this file or of the agenda files |
| `C-c $`, `C-c C-x C-s` | Move it to the archive, `FILE_archive` (or a file named by `#+ARCHIVE: %s_old::`), with where it came from as properties, as Org does |

**Own todo states.** `#+TODO: TODO(t) NEXT(n) | DONE(d) GONE(g)` in a file gives it states of its own; those after `|` (else the
last one) mean done. Several lines are separate sequences. With keys in brackets `C-c C-t` asks for one key, `Space` for none;
without them it goes to the next state. Notes and times for single states (`@`, `!`) are not recorded.

**Moving to another file** writes the other file first and takes the heading out here only when that worked. A file with unsaved
changes of its own is changed in its buffer and left for you to save.

#### How text is shown
Org and Markdown hide `*`, `/`, `` ` ``, `#`, link addresses and other markers and show stars and list signs as bullets, except on the
line of the cursor, where the text is as it is in the file. Tables and code are left as they are. A link to a PNG, JPEG, GIF or BMP
file without a description (`[[file:plan.png]]`), or `![text](plan.png)`, shows the picture below its line; web addresses are never loaded.
In Org, text shows indented to the title of its heading, and wrapped list items go on below their text; the file stays as it
is (`M-x org_indent_mode`, `cub.config.org_indent = false` to turn it off).

`M-x doc_toggle_markers` and `M-x doc_toggle_pictures` switch this for a buffer, `cub.config.doc_hide_markers = false` and
`cub.config.doc_show_pictures = false` for all.

Headings fold through the `doc` fold provider (`cub.config.fold_provider = "doc"` selects it explicitly); Markdown headings fold on their underline for setext headings, and fenced code blocks fold on their first line. Markdown structure commands check the heading structure they would produce before changing any text: if a move, indent or insertion would create, remove or alter headings by accident (for example an unclosed fence swallowing a heading), nothing is changed and the echo area says why; a heading requested inside a closed code block is placed after the block. Ordered lists renumber after list commands; Org respects `[@N]` counters, and Markdown continuation lines and fenced code bodies follow the marker width when `9.` becomes `10.`. Org links follow web links with `cub.config.org_link_opener` (default `xdg-open`), file links with `::line` and `::*Heading` inside cub, and internal heading, `CUSTOM_ID` and `<<target>>` links; `shell:` and `elisp:` links are refused. Markdown links use `[text](url)` (URLs with spaces or parentheses are written `<...>`), follow file links relative to the file and GitHub-style `#heading` anchors, and resolve reference links through the document model; `C-c C-x C-f` accepts `b`, `i`, `c`, `s` for bold, italic, code and strike, and raw `~` / `` ` `` where unambiguous. Markdown headings are levels 1-6 (promoting/demoting changes the setext underline or `#` run and its closing sequence; demoting past 6 does nothing and says so). `Tab`, `S-Tab`, `M-Up`, `M-Down` and `M-g i` keep their global meanings outside these buffers.

#### Tables (Org and Markdown)
Type `| name | price` and press `Tab`: every key below leaves the whole table aligned. Org aligns columns of numbers to the right,
or as `<l>`, `<r>`, `<c>` in a cell says; Markdown as its `| :--- | ---: |` line says, which a new table gets by itself.

| Key | Action |
| :--- | :--- |
| `Tab` / `S-Tab` | Next / previous cell; after the last one a new row |
| `Enter` | The cell below, with a new row at the end; before the first or after the last bar an ordinary newline |
| `M-Up` / `M-Down`, `M-Left` / `M-Right` | Move the row / the column |
| `M-S-Down` / `M-S-Up` | Insert a row above / delete the row (`C-y` brings it back) |
| `M-S-Right` / `M-S-Left` | Insert a column / delete the column |
| `C-c -` | A horizontal line below the row (Org) |
| `C-c C-c` | Align |

Org tables with `#+TBLFM` formulas can be filled in and aligned, but their rows and columns stay where they are, because cub cannot
adjust the formulas.

### Agenda (`C-c a`)
What the Org files in `org_agenda_files` hold for the coming days: a list of files and directories (their `.org` files), or, when
empty, `notes_directory`. Late scheduled dates and deadlines show today until they are done, deadlines from 14 days before (or
their own `-3d`), repeating dates on every day they fall on. `SCHEDULED: <2027-01-05 Tue -2d>` shows two days later. Tags include
those of the headings above and of `#+filetags`.

| Key | Action |
| :--- | :--- |
| `C-c a a` | Today and the next six days |
| `C-c a t` | Every open todo, by priority, with its deadline or scheduled date |
| `Enter` | Visit the heading in another window |
| `t` | Change the todo state, as `C-c C-t` does. The file is saved, unless its buffer already had unsaved changes. |
| `f` / `b` / `.` | Following days / days before / today |
| `d` / `w` | One day / seven days |
| `g` / `q` | Read the files again / close |

### Notes (`C-c n`)
Denote-style notes in `notes_directory` (default `~/notes`), named
`YYYYMMDDTHHMMSS--title__tag1_tag2.org` (or `.md`; `notes_format` is `org` or `markdown`).
`notes_journal_title` and `notes_inbox_title` set the titles of a new journal and inbox note. Dired colours the title and tags in note names. Front matter follows Denote: Org
`#+title:`, `#+date:`, `#+filetags:`, `#+identifier:`; Markdown YAML `title`, `date`, `tags`,
`identifier`.

| Key | Action |
| :--- | :--- |
| `C-c n n` | New note: prompts for title and tags (completion from existing names); `C-u` asks for the format. Opens an unsaved buffer with front matter; nothing is written until you save. Asks before creating a missing directory. |
| `C-c n j` | Open today's journal note (tag `journal`), creating it if needed; another call the same day adds a time heading. |
| `C-c n c` | Capture: type a line, and it is added to your inbox note (tag `inbox`, created when missing) and saved, without leaving where you are. Start it with `TODO` for a todo. |
| `C-c n f` | Find a note over titles, tags and dates from the file names, newest first, with preview. |
| `C-c n s` | Search note contents with `rg`, using the same search UI as `search_files`. |
| `C-c n l` | Insert a link to a note at point: `[[denote:ID][title]]` in Org, `[title](denote:ID)` in Markdown. |
| `C-c n r` | Rename the current note: the file name and the title inside change together and the note is saved. If either cannot change, neither does. Links to it keep working; their text stays as written. |
| `C-c n u` | After editing the title or tags inside a note: show the file name they give and, once you confirm, rename the file. |
| `C-c n b` | List the lines of other notes that link to this one, with preview. |
| `C-c C-o` | Follow a `denote:` link at point (also with `::*Heading` or `::#custom_id`); the identifier is looked up in the note names, so links survive renaming. |

### Typing aids
On by default; turn one off with `M-x electric_pair_mode`, or in `init.lua` with `cub.modes.disable_minor(nil, "electric_pair_mode")`.

- `electric_pair_mode`: typing `(` inserts `()`, typing `)` steps over it, and an opener wraps the active region.
- `merge_mode`: on by itself in an opened file with `<<<<<<<` conflict markers; colours the sides and gives the `C-c ^` keys. jj's own markers are coloured but not resolved.
- `hl_todo_mode` (off until `M-x hl_todo_mode`, or `require("modes").enable_minor(nil, "hl_todo_mode")` in init.lua): TODO, FIXME, HACK, NOTE and XXX stand out, in comments where a grammar knows them, elsewhere as whole words. Words and faces: `hl_todo_words`, faces `hl_todo`, `hl_fixme`, `hl_note`.
- `electric_indent_mode`: `Enter` indents after an opener or a block keyword, and closers return to their opener's level.
- `show_paren_mode`: highlights the bracket matching the one at point.
- which-key: pausing after a prefix such as `C-x` lists the keys that can follow (`which_key_delay`, `false` turns it off).

Soft wrap (`M-x visual_line_mode`) breaks long lines at word boundaries, and `C-n` `C-p` `C-a` `C-e` `C-k` then work on the lines you see. It is on in Markdown, `*Help*` and `*Messages*`.

More modes, off by default: `M-x follow_mode` (windows on one buffer show consecutive parts), `scroll_all_mode` (all windows scroll together), `display_fill_column_indicator_mode` (line at `fill_column`), `whitespace_mode` (show tabs and trailing spaces), `subword_mode` (stop inside `camelCase`), `auto_fill_mode` (break long lines while typing), `view_mode` (read with `SPC` / `DEL`, leave with `q`). `M-x load_theme` switches [color themes](#themes).

### Completion while typing
The third letter of a word opens a list under the cursor, and every further letter narrows it: the words of all open buffers, those of the current one first, and, when the text before point contains `/`, the files of that directory (relative to the buffer's file).

Where a [language server](#language-servers) serves the buffer, what it offers joins the list as soon as it answers (the words are there at once, and a slow server never delays typing), with its kind and type beside each; deprecated names are dimmed. `.`, `->` and `::`, as the server asks for them, open the list with nothing typed. Taking such a candidate applies the server's edit and adds what it needs, such as an `#include` or `import`, all in one undo step. A moment after you select one, its documentation shows beside the list when there is room.

The best match comes first: what starts with what you typed (in the same case, then in any), then the parts of a name (`gC`, `gc` or `get_c` for `getCount` and `get_count`), then what contains it, then its letters in order from the first one. Among equals the server's choice wins, then words used recently, then the nearest in the buffer, then the shortest.

| Key, while the list is open | Action |
| :--- | :--- |
| `Down` / `Up` (`C-n` / `C-p`) | Select; nothing is selected at first |
| `Enter` | Take the selected candidate; with none selected, a new line as usual |
| `Tab` | Take the selected candidate, else the first |
| `Escape` / `C-g` | Close it until the next word |
| Click / wheel | Take a row / scroll |

`C-M-i` (`M-x complete_at_point`) opens it at any length. One undo after taking a candidate brings back what you typed. It stays away in read-only and special buffers (`*scratch*` has it), prompts, Text and Markdown modes, rectangle mark mode and while a keyboard macro is defined or run. `cub.config.completion_popup = false` stops it opening by itself (`C-M-i` still works), and `cub.config.completion_popup_min_length` sets the length (3); both can be set per buffer. Its background is the face `completion_popup`.

### Choosing from a list
`M-x`, `C-h f/v/w`, `C-x b`, `C-x C-f`, `C-x C-w`, the Dired prompts and every other prompt that knows the possible answers show them above the prompt and filter them while you type. Notes beside them show key bindings and descriptions of commands, values of variables, sizes and dates of files.

| Key | Action |
| :--- | :--- |
| `Up` / `Down` (`C-p` / `C-n`) | Select; above the first candidate is the text you typed |
| `Enter` | Take the selected candidate |
| `M-Enter` | Take the text as typed, for example a new file whose name is part of an existing one |
| `Tab` | Put the selected candidate into the prompt and go on typing: enters a directory |
| `C-v` / `M-v` (`PageDown` / `PageUp`), `M-<` / `M->` | Page through the list; first / last candidate |
| `M-p` / `M-n` | History of the prompt |
| `M-Backspace` | File names only: delete back to the previous `/` |

`C-.` opens a which-key style action menu for the selected (else first) candidate, or for
the thing at point outside prompts: the selected region, the file name or URL at point, the
symbol at point, or the Dired / buffer-list entry of the line. `w` copies the text and `i`
inserts it at point everywhere. Other actions: command `d` describe, `k` where-is, `b` set
key; buffer `o` other window, `k` kill (keeps the prompt, asks when modified), `s` save,
`r` rename, `p` copy path; file `o` other window, `a` absolute path, `l` relative path,
`r` rename, `d` delete, `j` Dired at its directory; variable `d` describe, `s` set; line
and URL `w` copy; symbol `d` definition, `r` references, `h` highlight. Escape or `C-g` returns to the prompt unchanged. An action with a prompt
of its own cancels the completion prompt first unless it keeps it open (`kill_buffer` from
`C-x b` keeps the list, so several buffers can be killed in a row). `actions.define(category,
key, name, fn, opts?)` adds actions; see `lua/actions.lua`.

The first match is selected as soon as you type. Prompts that name something to write (save as, rename, copy, new directory) take the typed text unless you select a candidate.

Type words in any order: `buf sw` finds `switch_to_buffer`. Upper case is ignored unless you type some. The first character of a word can change how it matches:

| Word | Finds |
| :--- | :--- |
| `buf` | names containing `buf` |
| `^buf` | names starting with `buf` |
| `!buf` | names without `buf` |
| `,stb` | words starting with these letters: `switch_to_buffer` |
| `~swbf` | these letters in this order, with gaps |
| `=!x` | the text `!x` itself |

`\ ` is a space inside a word. When nothing matches this way, names can be typed by the starts of their parts: `e_c` finds `execute_extended_command`, `l/c/d.l` finds `lua/cmd/dired.lua`.

In file names `~/` is your home directory, and typing `//` or `/~/` starts over from there. Names ending in `cub.config.completion_ignored_extensions` are hidden while other files match. `cub.config.completion_count` sets the number of rows (10), `cub.config.completion_annotations = false` turns the notes off.

### Projects (`C-x p`)
`project.root(path_or_buf?)` finds the nearest parent holding `.jj`, `.git`, `.hg` or a
name in `project_markers` (default none); it stops at `$HOME` and resolves symlinks.
Known projects are remembered in the state table `projects`, most recent first, when a file
in them is opened; vanished ones are dropped. `C-x p p` chooses a project and opens its
directory in Dired, `C-x p b` switches to a buffer of the current project with preview like
`C-x b`, `C-x p d` opens Dired at the root, `C-x p k` kills the project's buffers (asking
once when some are modified). `M-s f` (also `C-x p f`) finds a file by name in the project:
it lists with `fd` when installed (following ignore files, so a tracked `build` directory is
found) and otherwise walks the tree in short timer slices, skipping `.git`, `.jj`,
`node_modules`, `target` and `build`; the prompt opens at once and the list grows without
moving the selection. Outside a project these commands ask for the project root. See
`lua/project.lua` and `lua/cmd/project.lua`.

### Dired & wdired (`dired-mode`)
Opening a directory via `C-x d`, `C-x C-j`, `C-x 4 d`, `C-x C-f`, or `./build/cub DIR` opens a customizable Dired buffer (built directly via C3 `lstat`, no `ls` subprocess):
- **Navigate & open:** `n`/`p`/`SPC`/`S-SPC`, `<`/`>` (prev/next dir), `j` (goto file), `^`/`-` (up), `RET`/`e`/`f` (open), `a` (open & kill Dired buffer), `o`/`C-o` (other window), `v` (read-only view, restored on `q`), `F` (open all marked), `g` (refresh), `q` (quit window).
- **Mark & flag:** `m`/`u`/`DEL`, `U` (unmark all), `t` (toggle), `* /` (dirs), `* *` (executables), `* @` (symlinks), `* .` (extension), `% m` (Lua pattern), `* c` (change marks), `d`/`~`/`#` (flag delete/backup/autosave).
- **Operate & view:** `x` (delete flagged), `D` (delete marked/point), `C` (copy), `R` (rename/move — defaults to other Dired window if open), `% R` (pattern rename), `% u`/`% l` (upcase/downcase), `+` (mkdir), `M` (chmod), `S` (symlink), `T` (touch), `w`/`C-u w` (copy names/paths), `k` (hide lines), `y` (file type), `s` (cycle sort), `(` (hide details), `.` (toggle hidden), `/` (narrow the listing to the names matching what you type; Enter keeps it, `C-g` restores, `/` then erasing it shows all), `M-x dired_create_empty_file`.
- **Run, compare, pack, replace:** these work on the marked files, the next N with a count, or the file at point; what runs long stays in the background and `C-c C-k` stops it.
  - `!` / `&` run a shell command in the directory (`&` shows the window only once there is output): a lone `*` stands for all files, a lone `?` runs it once per file, otherwise the files are appended. Output and exit status go to `*Shell Output*` (`C-c C-k` there stops it).
  - `=` diffs the file at point with the marked file, the file at the mark, its backup or its namesake in the other Dired window (`n`/`p` hunks, `RET` visits).
  - `Z` unpacks compressed files and archives (into a directory of their own), otherwise makes `.gz`, or `.tar.gz` for a directory; a single file is replaced, archives and directories are kept. `c` packs the marked files into `.tar.gz`, `.tar.xz`, `.tar.zst`, `.zip` or `.7z`. Nothing is overwritten without a question.
  - `A` lists matching lines of the files, `Q` query-replaces through them (`!` rest of this file, `Y` all files, `C-g` stop; files are saved only if you say so). `C-u` before either takes a Lua pattern.
- **wdired (`C-x C-q`):** edit filenames (and symlink targets) directly in the buffer while metadata stays read-only via protected ranges; `C-c C-c` / `C-x C-s` / `C-x C-q` validates conflicts, previews the plan in `*Dired Plan*`, applies cycle-safe renames, and updates open buffer paths; `C-c C-k` aborts.

Prompts run in a real editable minibuffer (motion, kill/yank, undo, `M-p`/`M-n` per-prompt history, also `Up`/`Down` where there is no list) and can nest. In `*Help*`, `Tab`/`S-Tab` cycle links, `Enter` follows them (including jumping to Lua source files), and `q` closes the help window. Mode-line strings accept C3-expanded format tokens: `%l` (1-based line), `%c` (column, tabs expanded), `%L` (line count), `%p` (`Top`, `Bot`, `All` or `NN%`), `%%` (literal `%`). Modules add their own parts with `cub.modes.define_segment(name, side, order, fn)`.

### Git and jj (`vcs-mode`)
`C-x g` shows the status of the repository around the current file or Dired directory (else around the working directory) in `*vcs: NAME*`; a directory with `.jj` is a jj repository, even with `.git` beside it. The head line names the branch with its upstream and how far ahead and behind it is, or jj's working copy and parent. Below it are the changed files by group.
- **Look:** `TAB` shows or hides a file's diff, `RET` visits the file (on a diff line, at that line), `n`/`p` next and previous file, a group lists 500 files and `TAB` on "N more" lists more, `g` reads again, `q` quits. The view is also read again after its own actions, after saving a file of the repository and when the window gets the focus; on focus jj's working copy is not snapshotted, `g` does that.
- **Stage (Git):** `s` / `u` stage and unstage the file at point, the files of the region, or on a group title the whole group; `S` / `U` everything. On a diff line `s` / `u` stage or unstage the hunk at point, or with a region inside one file's diff only the selected added and removed lines; the patch is built from the shown diff and applied to the index all or nothing, and loses its place only if the file or index changed meanwhile. Conflicts are left out of `S`: `s` on a conflicted file marks it resolved. Untracked files, binary parts, conflicts, submodules and cut hunks are refused; a renamed file is unstaged by lines at its new path.
- **Choose parts (jj):** `s` marks the hunk at point, the selected lines in one diff, or a whole file (and a group title its files) for the next commit; `u` takes the mark back. Chosen parts have a face and the header shows how many are chosen. With nothing chosen `c` commits everything as today; with a choice it commits only those parts and leaves the rest in the working copy. The choice is refused if the working copy changed since it was made, and stays visible so it can be cleared or made again. Binary parts, conflicts, symlinks by parts, renamed files by parts, submodules and cut hunks are refused.
- **Commit:** `c` opens the message with the list of what will be committed below it (Git: what is staged; with nothing staged it asks whether to commit all changes to tracked files; jj: `jj commit`, starting from the current description). `C-c C-c` commits, `C-c C-k` gives up. If the commit fails the message stays. If what would be committed is no longer what the list shows (something was staged, a file changed, jj's `@` moved), the list is updated and nothing is committed until `C-c C-c` again; a description `@` got meanwhile is added to the message. jj's chosen parts are committed without a terminal through `jj commit -i` and a diff editor that makes the right tree the parent's plus only the chosen parts; its temporary directory is private and removed on every path.
- **Pull and push:** `F` is `git pull --ff-only` or `jj git fetch`; `P` pushes where plain `git push` would (`push.default`, `pushRemote`, `pushDefault`); with no upstream, or one of another name, it first asks, naming remote and branch, and sets that as the upstream. In jj it pushes tracked jj bookmarks that only moved forward. Nothing is forced, rewritten or deleted. They run in the background, one after another; `k` cancels, `$` shows what they printed.
- **History and commits:** `l` (or `C-x v l` anywhere) opens `*vcs-history: NAME*`: one line per commit with its short id, refs (branches, tags, bookmarks, `@`, `HEAD`), subject, author and relative date. `n`/`p` move, `RET` opens the commit, `g` reads again, `w` copies the id, `o` toggles showing the commit in the other window while moving, `f` filters by text in message or author (empty clears), `q` quits. `C-x v f` is the history of the current file, following renames in Git. A page is read at a time, rendered as it arrives, and more are read on scrolling near the end; `C-g` or leaving the view stops the program. The commit view shows the full message, author, committer when different, dates, parents (a merge says its diff is against the first parent), changed files with added/removed counts and the diff with the usual faces, cut with a note when very large; `RET` on a diff line visits that line of the file when it exists. Binary files, root and empty commits work.
- **Branches and bookmarks:** `b` (or `C-x v b`) lists local and remote branches (bookmarks) in a prompt with the last commits of the selected one as preview. In Git `git switch` switches; a remote branch creates the local tracking branch. In jj it runs `jj new` on the bookmark (the prompt says so); a conflicted bookmark is refused. `C-x v c` asks for a name and creates a branch (bookmark in jj) at the current commit. Modified buffers use the usual save/merge handling and open files that changed are read again; when Git refuses because of local changes its message is shown and nothing changes. Nothing is deleted, renamed, moved or forced.

In Dired a repository's files have a column of two characters: `+` staged, then `~` changed, `?` untracked or `!` conflicted, and `·` for ignored ones; a directory shows what is below it. It is filled in the background, moves nothing when it arrives, and is not part of the text (wdired does not see it). jj has no staging, and its ignored files are marked only in a colocated repository. `dired_vcs_status` turns it off. To stage from Dired, `C-x g` opens the status with the file at point selected.

A program cannot stop to ask for a password on a terminal: without `SSH_ASKPASS` ssh runs in batch mode, and the failure is shown. In the CUA preset use `M-x vcs_status`.

In a file buffer, added, changed and removed lines compared with the base (Git's index; jj's parent of the working copy) are marked with a small bar left of the text; `vcs_marks` turns them on or off (on in a window, off in `--batch`). `C-x v n` / `C-x v p` move between changes, `C-x v d` shows the old text of the change at point in a scrollable popup, and `C-x v r` puts it back as one undoable edit (not saved). The comparison runs after a pause in typing in short slices; binary, untracked, ignored and very large files have no marks.

`C-x v g` (Emacs `vc-annotate`) toggles a blame column for the current file: short commit id, author and date per line, equal neighbours shown once, coloured by age (`vcs_blame_recent`, `vcs_blame_mid`, `vcs_blame_old`, `vcs_blame_uncommitted`). Git blames the buffer's current contents (`--contents -`), so unsaved lines show as not committed; jj annotates the parent of the working copy and marks lines that differ as not committed. Results appear as they arrive; an edit ends blame with a message. `RET` opens the commit of the line at point (for now it shows the id), `C-x v m` shows its whole message in the same popup, `C-x v <` blames again as of before that commit and `C-x v >` goes back.

### Macros, registers and rectangles

| Action | Emacs Key |
| :--- | :--- |
| Record a macro / finish / run it | `F3` / `F4` (or `C-x (` / `C-x )` / `C-x e`, then `e`) |
| Insert the macro counter while recording | `F3` |
| Name the last macro / run it on each line of the region | `C-x C-k n` / `C-x C-k r` |
| Point, window layout to a register; jump | `C-x r SPC` / `C-x r w`; `C-x r j` |
| Text / number to a register; insert; add | `C-x r s` / `C-x r n`; `C-x r i`; `C-x r +` |
| Set / jump to / list bookmarks | `C-x r m` / `C-x r b` / `C-x r l` |
| Rectangle mark mode | `C-x SPC`, then `C-w`, `M-w`, `C-y`, `C-t` |
| Kill / delete / yank / copy a rectangle | `C-x r k` / `d` / `y` / `M-w` |
| Fill / open / clear / number a rectangle | `C-x r t` / `o` / `c` / `N` |
| Append the next kill / yank with point before | `C-M-w` / `C-u C-y` |

`C-u N` before running a macro repeats it, `C-u 0` until an error or a failing search. After `C-x o`, `C-x u`, `C-x Right` / `Left` or `C-x C-=` the last key alone repeats the command (`repeat_mode`).

## Themes
`M-x load_theme` previews each theme as you type or move through the list; `C-g` goes back. Built in: `dark` (default), `light`, `high-contrast`, `gruber-darker`, `doom-one`, `doom-one-light`, `catppuccin-latte` / `-frappe` / `-macchiato` / `-mocha`, `gruvbox-dark` / `-light` (each also `-hard` and `-soft`). The choice lasts for the session; to keep it, put `cub.config.theme = "gruvbox-dark"` in `init.lua`.

### Writing a theme
A theme file goes in `~/.config/cub/themes/`, with any name ending in `.lua`, and returns a table of themes by name. This is a complete one, `~/.config/cub/themes/midnight.lua`:

```lua
return {
  ["midnight"] = {
    kind = "dark",                  -- "dark" or "light"
    palette = {                     -- colors are 0xRRGGBB
      bg = 0x101218, fg = 0xd8dee9,
      accent = 0xffcc66,
      red = 0xf07178, orange = 0xff9955, yellow = 0xe6c07b, green = 0xaad94c,
      cyan = 0x95e6cb, blue = 0x59c2ff, magenta = 0xd2a6ff,
    },
    syntax = {                      -- optional; `function` is a Lua word, so write ["function"]
      comment = { fg = "fg_dim", italic = true },
      ["function"] = "blue",
    },
  },
}
```

**Trying it:** start cub, run `M-x load_theme` and pick `midnight`. Then open the file in cub (`C-x C-f`): every time you save it, the theme is applied again. Mistakes are shown on the echo line and listed in `*Messages*` (`C-h e`) with the file, theme and key; the rest of the theme still works. A Lua syntax error (a missing comma, say) names only the file and line, and that file's themes keep what they were before. To start with it, put `cub.config.theme = "midnight"` in `init.lua`.

**Palette.** Everything on screen is derived from these. Only give what you care about; the rest is worked out from the others.

| Name | Used for |
| :--- | :--- |
| `bg`, `fg` | the text area |
| `bg_dim` | mode line, echo line and other bars |
| `bg_line` | current line, code blocks |
| `bg_selection` | region and rectangle |
| `bg_match` | search matches, completion highlight |
| `fg_dim` | line numbers, hidden files, inactive mode line |
| `fg_bar` | mode line and echo text |
| `border` | mode line border, dividers, scrollbar |
| `accent` | cursor, prompt, active line number |
| `red`, `orange`, `yellow`, `green`, `cyan`, `blue`, `magenta` | errors, warnings, links, Dired, highlights, syntax |

A palette value is `0xRRGGBB` or the name of another palette entry (`bg_dim = "bg"`, in any order). A palette may hold more colors under names of your own (`teal = 0x008080`) for use below.

**Changing single things.** Three optional tables override what was derived. In each, a color is a palette name (`"blue"`) or `0xRRGGBB`. A value in `syntax` or `faces` is a color (the text color) or a table with any of `fg`, `bg`, `bold`, `italic`, `underline` (`true`, `false` or `"wavy"`), `ul_color`, `inverse`, `extend`, `inherit` (another face) and `family`; only what you name changes.

```lua
    syntax = { comment = { fg = "fg_dim", italic = true }, keyword = "magenta" },
    faces  = { isearch = { fg = "bg", bg = "yellow", bold = true }, dired_directory = "cyan" },
    colors = { cursor = "green", mode_line_border = 0x333333 },
```

- `syntax` names: `comment`, `doc_comment`, `keyword`, `string`, `escape`, `number`, `constant`, `function`, `builtin`, `type`, `variable`, `parameter`, `property`, `operator`, `punctuation`, `module`, `attribute`, `tag`, `label`. Each is the face `syntax_<name>`.
- `faces` names (`M-x list_faces` shows them all): `default`, `mode_line`, `mode_line_inactive`, `minibuffer_prompt`, `match`, `isearch`, `link`, `heading`, `error`, `warning`, `code`, `shadow`, `completions_highlight`, `completion_match`, `completion_annotation`, `completion_key`, `rectangle`, `escape`, `show_paren_match`, `show_paren_mismatch`, `hi_lock_1` to `hi_lock_4`, `header_line`, `tab_bar`, `tab_bar_tab`, `dired_header`, `dired_directory`, `dired_symlink`, `dired_broken_symlink`, `dired_executable`, `dired_hidden`, `dired_marked`, `dired_flagged`, `dired_details`, `wdired_edited`.
- `colors` names: `bg`, `fg`, `cursor`, `selection`, `current_line_bg`, `gutter_fg`, `gutter_active_fg`, `mode_line_bg`, `mode_line_fg`, `mode_line_border`, `echo_bg`, `echo_fg`, `echo_error_fg`, `scrollbar_fg`, `match_bg`.

A color you state is used exactly as written. Text colors that cub derives for you read at a contrast of at least 3:1 against their background (except faces meant to be dim), also when you give a face only a background. `M-x check_theme` lists the faces of the current theme that read below 3:1, dim ones marked, in a `*Theme Check*` window (`q` closes it); when there are none it only says so.

**Adjusting or starting from another theme.** `base` names a theme whose entries you keep unless you give your own. This is the way to change one theme and leave the others alone:

```lua
return {
  ["gruvbox-black"] = { base = "gruvbox-dark", palette = { bg = 0x000000 } },
}
```

A theme with neither `base` nor `palette` starts from `dark`.

A `kind` other than the base's (a light variant of a dark theme) keeps the base's hues, but not its backgrounds, text shades (`bg`, `fg`, `bg_*`, `fg_*`, `border`) or `colors`: give your own `bg` and `fg`, and the rest is derived from them.

```lua
  ["midnight-day"] = { base = "midnight", kind = "light", palette = { bg = 0xf5f5f0, fg = 0x202430 } },
```

**From `init.lua`.** The same tables work without a file:

```lua
cub.themes.define("gruvbox-black", { base = "gruvbox-dark", palette = { bg = 0x000000 } })
cub.config.theme = "gruvbox-black"

local t = cub.themes.get("gruvbox-dark")   -- { kind, palette, colors, syntax, faces }
-- t.palette.bg_dim is a palette name's color; t.colors.mode_line_bg is a ui color (see `colors` above)
cub.hook("theme_changed", function(name) cub.echo.show("theme " .. name) end)
```

`cub.themes.list()` and `cub.themes.current()` name the themes; `cub.themes.reload()` rereads your files. `get` also works inside a theme file, for a theme of another file.

**Over every theme.** `cub.faces.define(name, spec)` and `cub.config.ui.colors.*` win over any theme, so use them for what should stay the same everywhere (inside a `theme_changed` hook too: it stays after the next switch; use `base` for one theme). `cub.faces.reset(name)` and `cub.vars.reset("ui.colors.cursor")` hand a value back to the theme.

**Checking from a script.** `--batch` skips your files; `cub.load_init()` runs `init.lua` and reads your themes, so a script can test them (`./build/cub --batch check.lua`):

```lua
local problems = cub.load_init()           -- { { file, line, theme, key, message }, ... }
for _, p in ipairs(problems) do print(p.file, p.line, p.theme, p.key, p.message) end
cub.config.theme = "midnight"
print(cub.themes.current(), cub.echo.last) -- the last message on the echo line
for _, low in ipairs(cub.themes.check()) do -- or check("name"), without switching
  print(low.face, low.ratio, low.dim and "dim" or "")
end
local look = cub.faces.resolve("match")    -- { fg, bg, bold, italic, underline } as drawn
print(string.format("0x%06x on 0x%06x", look.fg, look.bg))
cub.commands.run("check_theme")            -- any M-x command
```

`cub.themes.reload()` returns the same list of problems after you change a file.

## Configuration
cub loads `~/.config/cub/init.lua` after its defaults. An error in it, or a setting with a bad value, is shown on the echo line (and logged to `*Messages*`) while the defaults stay in effect. User bindings (`cub.bind`) live above the keymap preset, so switching `cub.config.keys` never wipes your custom keys.

```lua
local c = cub.config
c.keys = "emacs"                   -- "emacs" (default) | "cua"
c.font_path = "/usr/share/fonts/TTF/JetBrainsMono-Regular.ttf"
c.font_px = 18
c.indent_width = 4
c.trim_trailing_whitespace = true
c.ensure_final_newline = true
c.ui.line_numbers = "absolute"     -- "none" | "absolute" | "relative"
c.ui.cursor_style = "block"        -- "bar" | "block"
c.ui.colors.bg = 0x101014

-- Commands are Lua functions with docstrings (discoverable via M-x and C-h f).
cub.command("insert_date", function()
  local v = cub.view.current()
  cub.edit.insert(v.buf, v:point(), os.date("%Y-%m-%d"))
end, "Insert today's date")
cub.bind("M-d", "insert_date")

-- Buffer-local variables and major-mode hooks:
cub.hook("c3-mode_hook", function(buf)
  cub.vars.set_local(buf, "indent_width", 2)
end)

cub.hook("after_save", function(buf) cub.echo.show("wrote " .. buf.path) end)
```

### Packages
A package is a folder in `~/.config/cub/pkgs/` with an `init.lua`. Load it from your own `init.lua`, or try it with `M-x load_package`:

```lua
cub.use("hello", { who = "you" })
```

```lua
-- ~/.config/cub/pkgs/hello/init.lua
return {
  setup = function(pkg, opts)        -- pkg.name, pkg.dir
    cub.command("hello", function() cub.echo.show("hello " .. opts.who) end, "Say hello")
  end,
}
```

`require "hello.words"` loads `words.lua` from the same folder, and `require "my_keys"` loads `~/.config/cub/my_keys.lua`. A package that fails shows its error, and the rest of `init.lua` still runs. A loaded package cannot be unloaded yet: restart cub after changing it.

cub comes with seven packages, all off until you load them. Each one's `init.lua` in `pkgs/` describes its options.

- **`avy`**, jumping to any text on screen by its label, after [avy](https://github.com/abo-abo/avy): `M-g c`, `M-g C`, `M-g w`, `M-g l`.
- **`ace-window`**, going to a window by its label, after [ace-window](https://github.com/abo-abo/ace-window): `M-o`.
- **`diff-hl`**, changed lines beside the text in Git and jj, after [diff-hl](https://github.com/dgutov/diff-hl), in place of cub's own marks: `C-x v n` `p` `d` `r`.
- **`apheleia`**, formatters on save or on idle, after [apheleia](https://github.com/radian-software/apheleia): `M-x format_buffer`.
- **`indent-outline`**, a line at each level of indentation, the current block's brighter: `M-x indent_outline_mode`.
- **`projectile`**, project switching with per-project workspace sessions, project-grouped buffers, and Harpoon-style bookmarks: `C-c p` (`p` `f` `g` `b` `c` `d` `k` `m` `j` `1`-`9`).
- **`meow`**, modal editing after [meow](https://github.com/meow-edit/meow) with its QWERTY keys: select first, then act.

| Keys | What they do |
| :--- | :--- |
| `w` `e` `b` `x` `f` `t` `v` `n` | Select a word, the next or previous one, a line, up to a character, a text, its next match |
| `,` `.` `[` `]` + a letter | Select inside, all of, back to the start or on to the end of a thing: `r` `s` `c` brackets, `g` string, `d` function, `p` paragraph, `l` line, `b` buffer ... |
| `1` ... `0` | Extend the selection; the numbers on screen show how far |
| `i` `a` `c`, `s` `y` `p` `r` | Insert, append, change; kill, copy, yank, replace. `Escape` goes back |
| `SPC` | Keypad: `SPC x s` is `C-x C-s`, `SPC m x` is `M-x`, `SPC g f` is `C-M-f`. Wait a moment for a list |
| `G`, then select inside | BEACON: `i` `a` `c` `s` `r` act on every match, word or line in the grab. `F3` ... `F4` records any keys for all of them |

```lua
cub.use("meow", {
  leader = { f = "find_file" },                 -- SPC f
  normal = { ["S-z"] = "redo", q = false },     -- your own keys; false removes one
  cursor = { normal = "block", insert = "bar" },
  hints = 10,                                   -- 0: no numbers
  motion = true,                                -- false: leave Dired and other lists alone
})
```

Lists such as Dired keep their keys, with `j`, `k` and `SPC` from meow; `SPC j` is then the list's own `j`.

A folder with the same name in `~/.config/cub/pkgs/` is used instead of cub's own.

| Setting | Default | Meaning |
| :--- | :--- | :--- |
| `keys` | `"emacs"` | Keybinding preset (`"emacs"` or `"cua"`) |
| `source_dir` | `nil` | Optional root directory to resolve built-in Lua source links in `*Help*` |
| `font_family` / `font_px` | `"monospace"` / `20` | Font family and logical pixel size (float allowed); scale `font_px` with `display_scale` only for physical pixels |
| `font_path`, `font_bold`, `font_italic` | `nil` | Explicit regular / bold / italic font files |
| `fallback_fonts` | `nil` (`fc-match` candidates) | Font files tried for missing glyphs |
| `prose_font_family` | `"sans"` | Font family of the proportional (`variable_pitch_mode`) font |
| `variable_pitch` | `false` | Buffer-local: draw the buffer in the proportional prose family |
| `ui.line_spacing` | `0` | Extra pixels below every line |
| `ui.gamma_correct` | `true` | Blend glyph edges in linear light |
| `indent_width` / `indent_with_tabs` | `2` / `false` | Buffer-local indent unit for `Tab`, `S-Tab` and `Enter` |
| `trim_trailing_whitespace` / `ensure_final_newline` | `false` / `false` | Buffer-local; applied on save. `"changed"` trims only the lines changed since the last commit (no repository: since opened) |
| `word_char(ch)` | letters, digits, `_`, non-ASCII | Buffer-local predicate for word commands |
| `kill_ring_size` | `60` | Entries kept in the kill ring |
| `theme` | `"dark"` | Color theme, see [Themes](#themes) |
| `theme_dir` | `nil` | Directory of your theme files (`nil`: `~/.config/cub/themes`) |
| `repeat_mode` | `true` | Repeat keys after multi-key commands |
| `bookmark_file` | `nil` | Bookmarks file; `nil` = `$XDG_STATE_HOME/cub/bookmarks` or `~/.local/state/cub/bookmarks` |
| `kbd_macro_max_repeat` | `100000` | Cap on `C-u 0` macro repetitions |
| `autosave_idle_ms` / `autosave_keystrokes` | `2000` / `300` | Autosave after idle time or edit count (`0` = off) |
| `autosave_dir` | `nil` | Directory for autosaves (`nil`: next to the file) |
| `auto_revert_mode` / `auto_revert_interval_ms` | `true` / `5000` | Reload unmodified buffers whose files changed on disk |
| `revert_conflict` | `"merge"` | Modified buffer and changed file: `"merge"` combines one-sided changes and reports clashes, `"diff"` combines only through the side-by-side view, `"ask"` keeps the old prompts |
| `revert_conflict_max_bytes` | `8388608` | Larger buffers keep no base text for merging and ask before overwriting as before |
| `large_file_warning_bytes` | `52428800` | Ask before opening a larger file (`0` = never) |
| `find_file_at_point` | `false` | Start `C-x C-f` with the file named at point (otherwise `M-n` inserts it) |
| `editorconfig` / `dir_locals` | `true` / `true` | Apply `.editorconfig` / `.dir-locals.lua` files |
| `tab_width` | `nil` | Buffer-local: columns per tab stop, for display and indenting (`nil`: `ui.tab_width`) |
| `smooth_scroll` / `smooth_scroll_lines` | `true` / `3` | Animate wheel and touchpad scrolling / lines per wheel notch |
| `scroll_margin` | `0` | Rows kept visible above and below point |
| `scroll_conservatively` | `10000` | Scroll just far enough when point leaves the window by at most this many rows (`0`: always recenter) |
| `fill_column` | `80` | Column for `fill_paragraph`, the ruler and `wrap_at_fill_column` |
| `wrap_at_fill_column` | `false` | `visual_line_mode` wraps at `fill_column` instead of the window's edge; the file does not change. `M-x toggle_wrap_at_fill_column` for one buffer |
| `whitespace_style` | `{ "tabs", "trailing" }` | What `whitespace_mode` shows; also `"spaces"` |
| `fold_provider` | `nil` | How folds are found: `"marker"`, `"delimiter"`, `"indent"`, `"doc"` or `"treesit"` (`nil`: try providers by priority) |
| `org_link_opener` | `nil` | Program that opens web links (`nil`: `xdg-open`) |
| `org_tags_column` | `-77` | Column Org tags are aligned to (negative: right edge) |
| `org_log_done` | `true` | Record `CLOSED: [time]` when an Org heading is marked done; opening it again removes it |
| `doc_hide_markers` | `true` | Hide Org and Markdown markers and show bullets, except on the cursor's line |
| `org_indent` | `true` | Show Org text indented under its heading, also where lines wrap; the file does not change. `M-x org_indent_mode` for one buffer |
| `doc_show_pictures` | `true` | Show linked picture files below their line in Org and Markdown |
| `org_agenda_files` | `{}` | Org files and directories the agenda reads; empty: `notes_directory` |
| `ui.pad_x` / `ui.pad_y` | `16` / `12` | Text padding in pixels |
| `ui.tab_width` | `2` | Columns per tab stop |
| `ui.line_numbers`, `ui.cursor_style` | `"relative"`, `"bar"` | Gutter and cursor |
| `ui.highlight_current_line`, `ui.show_scrollbar` | `true`, `true` | |
| `ui.colors.*` | from the theme | `0xRRGGBB` colors; setting one overrides every theme |

All variables are registered in `cub.vars` and inspectable with `C-h v` (including Dired vars `dired_columns`, `dired_hide_details`, `dired_sort`, `dired_dirs_first`, `dired_show_hidden`, `dired_size_format`, `dired_time_format`, `dired_confirm_renames`, `dired_recursive_delete`, `dired_kill_on_open`). Hooks: `before_change`, `after_change`, `pre_command`, `post_command`, `before_save`, `after_save`, `buffer_opened`, `buffer_killed`, `theme_changed`, `dired_after_readin`, `dired_before_apply`, `dired_after_apply`, `<major-mode>_hook`, `lsp_attach`, `lsp_sync`, `lsp_detach`, `lsp_exit`, `lsp_notification`, `lsp_diagnostic_refresh`, `exit`. The full Lua API is documented at the top of each file in [`lua/`](lua).

### Language servers

A file opened in a window gets the language servers of its major mode, when their programs are installed; a missing one is noted once in `*lsp-log*`.

| Mode | Servers |
| :--- | :--- |
| C | `clangd` |
| C3 | `c3lsp` or `c3-lsp` |
| Lua | `lua-language-server` |
| Python | `basedpyright-langserver` or `pyright-langserver`, and `ruff server` |
| Rust, Go | `rust-analyzer`, `gopls` |
| JSON, YAML, TOML | `vscode-json-language-server`, `yaml-language-server`, `taplo` |

Every command is under `C-c l` (which-key lists them); the frequent ones have a key of their own too (Emacs preset).

| Command | `C-c l` | Also | |
| :--- | :--- | :--- | :--- |
| `lsp_definition` / `lsp_references` | `d` / `x` | `M-.` / `M-?` | `M-,` comes back |
| `lsp_declaration` / `lsp_implementation` / `lsp_type_definition` | `S-d` / `i` / `t` | | |
| `lsp_hover` | `h` | | Documentation in a popup; `C-v` / `M-v` or the wheel scroll it, the next command closes it |
| `lsp_symbols` / `lsp_workspace_symbols` | `s` / `S-s` | `M-g i` / | Symbols of the file / workspace, with preview |
| `lsp_rename` / `lsp_code_action` / `lsp_format` | `r` / `a` / `f` | | Format: the region or the buffer |
| `lsp_next_diagnostic` / `lsp_previous_diagnostic` | `n` / `p` | `M-g n` / `M-g p` | |
| `lsp_search_diagnostics` | `g` | `M-g d` | Pick one with preview (`C-u`: of the project) |
| `lsp_diagnostics` / `lsp_project_diagnostics` | `e` / `S-e` | | List in `*Diagnostics*`; `enter` visits |
| `lsp_info` / `lsp_restart` / `lsp_stop` | `S-i` / `S-r` / `q` | | The servers of the buffer |
| `lsp_answer` | `y` | | Answer a server's question |

The CUA preset has `M-.`, `M-?`, `M-,`, `F4` / `S-F4` (next / previous error), `F12` / `S-F12` (definition / references), `F8` / `S-F8` (diagnostics) and `F2` (rename).

Without a language server for the buffer, `M-.` searches the project for the symbol at point with `rg`: lines that look like its definition come first, and a single one is gone to.

Diagnostics underline the text and are counted in the mode line; the worst message of point's line stands at its end (`lsp_inline_diagnostics = "all"`: of every line), and the whole of it shows in the echo area after a short rest. While arguments are typed the signature shows there too. One result jumps at once; several open a list with preview. Files a rename or code action changes that were not open are left unsaved (`C-x s`). Edits from servers keep bytes that are not valid UTF-8; an edit that changes such a byte is refused. A server's question, including one about creating, renaming or deleting files, waits in the echo area and is answered with `lsp_answer`. A server that stops reading its input is stopped and restarted when 8 MiB are queued. The hover popup shows the diagnostics at point, in their severity color with source and code, above the documentation; with a diagnostic and no documentation it shows just the diagnostic.

cub does not watch files for servers.

```lua
cub.config.lsp = false                       -- off; per buffer with cub.vars.set_local(buf, "lsp", false)
cub.config.lsp_servers = {
  -- A list replaces the mode's defaults; an entry named like a default only changes what it sets.
  ["python-mode"] = { { name = "pyright", settings = { python = { analysis = { typeCheckingMode = "strict" } } } } },
  ["c-mode"] = { { name = "clangd", cmd = { "clangd", "--background-index" } } },
  ["text-mode"] = { { name = "harper", cmd = { "harper-ls", "--stdio" }, root_markers = { ".git" },
    features = { "diagnostics" } } },
  ["rust-mode"] = false,                     -- none
}
```

A server entry is `name`, `cmd`, `root_markers`, `settings`, `init_options`, `features` (see [`lua/lsp/servers.lua`](lua/lsp/servers.lua)).

| Setting | Default | Meaning |
| :--- | :--- | :--- |
| `lsp` | `true` (`false` without a window) | Use language servers; also buffer-local |
| `lsp_servers` | `{}` | Servers per major mode |
| `lsp_sync_delay_ms` | `150` | Pause after which edits are sent |
| `lsp_timeout_ms` | `10000` | Time a request may take |
| `lsp_linger_ms` | `30000` | How long a server outlives its last buffer |
| `lsp_max_file_bytes` | `4194304` | Larger buffers are not sent to servers |
| `lsp_inline_diagnostics` | `"line"` | Messages at line ends: `"all"`, `"line"` (point's) or `false`; buffer-local |
| `lsp_diagnostic_delay_ms` | `300` | Rest before the echo area shows a line's diagnostic (`0`: never) and before a line just typed on gets its message back |
| `lsp_signature_help` | `true` | Signature of a call in the echo area while typing it; buffer-local |

The faces are `diagnostic_error`, `diagnostic_warning`, `diagnostic_info` and `diagnostic_hint` (underlines), each with a `_text` one for the message.

## Window, display scale and drops
- The window remembers its normal size and maximized or fullscreen state across runs in the state files (`lua/state.lua`); a size larger than the screen is limited to the screen, and `--batch` runs never read or write this state. Wayland does not let clients place windows, so position is not saved.
- On Wayland, `display_scale` follows `wp_fractional_scale_v1` with `wp_viewporter` (1.25, 1.5, 2, ...) or the output's integer scale; on X11 it follows `Xft.dpi` (96 dpi = 1x). Moving to another display or changing the scale while running rescales fonts, padding, scrollbar, dividers and mouse coordinates live. At 1x nothing changes. Lua pixel constants use `core.ui.scale_px` / `core.ui.scale_coord`.
- Dropping files on the window opens them through the same path as the command line (including the large-file question); a directory opens in Dired, and several files open at once. During a prompt the drop is queued until the prompt finishes.
- Saving writes a temp file, syncs it and renames it over the original: a crash never leaves a half-written file. Symlinks and an existing file's permissions are kept; a new file follows the umask. Because the file is replaced, its other hard links keep the old content, and its owner (and possibly group) becomes yours.
- If the file changed on disk since it was opened or saved, saving merges the disk changes into a modified buffer and writes the combined text; unseen changes are never overwritten without a choice.
- Files whose lines all end in `\r\n` are edited with `\n` and written back as CRLF (the mode line says `CRLF`); files with mixed endings stay byte-exact.
- Unsaved changes are autosaved to `#name#` next to the file (in `autosave_dir` when set, or in `~/.local/state/cub/autosave/` when the file's directory is not writable), readable only by you (`0600`). Opening a file with a newer autosave offers to recover it; declining keeps the autosave untouched until you save, revert or open again. Saving deletes it.
- `C-x s` and quitting ask about each modified file buffer: `y` save, `n` skip, `!` save all, `d` show the differences, `q` stop asking, `C-g` cancel. A failed save stops the quit.
- Unmodified buffers follow their files on disk (undoably). Changing a clean buffer whose file has changed asks first: edit anyway, revert or cancel.
- A modified buffer whose file changed on disk keeps both sides. When the changes do not clash they are combined into the buffer as one undo step (point, marks and scroll stay with their text), on focus or on the timer once you have paused. When they clash nothing changes: a message says so and the mode line shows `Disk-changed`. `M-x resolve_revert_conflict`, or saving, shows the clashes side by side, yours on the left and the disk on the right, each among its numbered lines: `y` takes yours, `t` theirs, `b` both, `n`/`p` move between clashes, `f` applies the choices, `c`/`C-g` cancels and leaves the buffer as it was. The view never opens by itself. Changes of the two sides that touch count as clashing, as in `git merge`. To keep typing smooth, only files up to 1 MiB are reloaded by themselves and only files up to 256 KiB and 4000 lines are merged by themselves; larger ones are reported and merged by `M-x resolve_revert_conflict` or on save. Undoing a merge or reload makes the change on disk unseen again, so the next save merges or asks. Line endings follow the disk when only the disk changed them, and the message says so; with mixed CRLF/LF every line keeps its own bytes. After a merge only the disk's text counts as saved, so undoing does not make the buffer look unchanged. `revert_conflict` is `"merge"` (default), `"diff"` (combine only through that view) or `"ask"` (the old prompts).
- A file you cannot write opens read-only (`C-x C-q` overrides). A file with NUL bytes opens read-only, is never autosaved, and is saved byte for byte.
- A symlink and its target share one buffer.
- `M-x write_region` writes the region (or the buffer) to another file without changing what the buffer visits.
- `.editorconfig` sets `indent_style`, `indent_size`, `tab_width`, `trim_trailing_whitespace`, `insert_final_newline` and `end_of_line` per file. `.dir-locals.lua`, a table such as `{ indent_width = 4 }`, sets buffer-local variables for the files below it; it is read as data and never run. It may turn `lsp` off but not on, and cannot name or start a program.

## Limitations in `0.6`
No regular expressions (Lua patterns instead) yet.
