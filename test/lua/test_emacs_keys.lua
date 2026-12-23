-- Emacs default keybindings, persistent region, mark ring, numeric prefix,
-- unified C-g, and dynamic switching to CUA via cub.config.keys.
local H = dofile("test/lua/helpers.lua")
jit.off()
local bindings = require "bindings"
local keymap = require "keymap"
local commands = require "commands"
local config = require "config"
local core = require "core"

-- Default keymap is Emacs.
H.eq(config.keys, "emacs", "default config.keys is emacs")
H.eq(bindings.active, "emacs", "default active keymap is emacs")

-- Basic motion: C-f / C-b / C-n / C-p / C-a / C-e.
H.set_text("hello world\nsecond line\nthird", 0)
H.keys("C-f C-f C-f")
H.eq(H.point(), 3, "C-f moves forward")
H.keys("C-b")
H.eq(H.point(), 2, "C-b moves backward")
H.keys("C-e")
H.eq(H.point(), 11, "C-e moves to line end")
H.keys("C-a")
H.eq(H.point(), 0, "C-a moves to line start")
H.keys("C-n")
H.eq(H.point(), 12, "C-n moves to next line")
H.keys("C-p")
H.eq(H.point(), 0, "C-p moves to previous line")

-- Word motion: M-f / M-b.
H.keys("M-f")
H.eq(H.point(), 5, "M-f forward word")
H.keys("M-f")
H.eq(H.point(), 11, "M-f second word")
H.keys("M-b")
H.eq(H.point(), 6, "M-b backward word")

-- Buffer start/end via shifted symbols: M-S-. -> M->, M-S-, -> M-<.
H.keys("M-S-.")
H.eq(H.point(), #H.text(), "M-S-. (M->) jumps to buffer end")
H.eq(H.view().mark_active, false, "the Shift that types > does not select")
H.keys("M-S-,")
H.eq(H.point(), 0, "M-S-, (M-<) jumps to buffer start")
H.eq(H.view().mark_active, false, "the Shift that types < does not select")
H.keys("C-S-end")
H.eq(H.view().mark_active, "shift", "C-S-end still selects")
H.keys("C-home")
H.eq(H.view().mark_active, false, "a plain motion drops the shift selection")

-- Page motion: C-v / M-v.
do
  local lines = {}
  for i = 0, 199 do lines[#lines + 1] = "line " .. i end
  H.set_text(table.concat(lines, "\n"), 0)
  local n = H.view():visible_lines()
  H.keys("C-v")
  H.eq(H.buf():byte_to_line(H.point()), n, "C-v page down")
  H.keys("M-v")
  H.eq(H.buf():byte_to_line(H.point()), 0, "M-v page up")
end

-- Persistent region (C-space) survives plain motions.
local function sel()
  local s, e = H.selection()
  return s and (s .. "-" .. e) or "none"
end

H.set_text("abcdef ghijkl", 0)
H.keys("C-space")
H.eq(H.echo(), "Mark set", "C-space echoes Mark set")
H.eq(H.view().mark_active, true, "C-space sets persistent mark")
H.keys("C-f C-f C-f")
H.eq(sel(), "0-3", "plain C-f extends persistent region")
H.keys("M-f")
H.eq(sel(), "0-6", "plain M-f extends persistent region")

-- C-x C-x exchanges point and mark keeping persistent region active.
H.keys("C-x C-x")
H.eq(H.point(), 0, "C-x C-x swaps point to old mark")
H.eq(H.view():raw_mark(), 6, "C-x C-x swaps mark to old point")
H.eq(sel(), "0-6", "C-x C-x keeps region active")
H.keys("C-x C-x")
H.eq(H.point(), 6, "second C-x C-x swaps back")

-- Typing deactivates persistent mark after replacing selection.
H.set_text("abcdef", 1)
H.keys("C-space C-f C-f")
H.eq(sel(), "1-3", "region before typing")
H.type("X")
H.eq(H.text(), "aXdef", "typing replaced persistent region")
H.eq(sel(), "none", "typing deactivated persistent mark")

-- Mark ring: C-u C-space jumps to current mark first, then pops/cycles previous marks.
H.set_text("0123456789abcdefghij", 2)
H.buf().mark_ring = {}
H.buf()._mark_ever_set = nil
H.keys("C-u C-space")
H.eq(H.echo(), "No mark set in this buffer", "C-u C-space with no mark ever set")

-- Repro: C-space at 2, C-f x3 (point 5), C-u C-space -> point 2, mark inactive.
H.keys("C-space")
H.keys("C-f C-f C-f")
H.eq(H.point(), 5)
H.keys("C-u C-space")
H.eq(H.echo(), "Mark popped", "C-u C-space jumps to mark")
H.eq(H.point(), 2, "C-u C-space jumps to current mark first")
H.eq(H.view().mark_active, false, "C-u C-space deactivates mark")

-- Multi-mark cycle: mark at 2, then mark at 7, move to 10 -> C-u C-space visits 7 then 2.
H.buf().mark_ring = {}
H.buf()._mark_ever_set = nil
H.keys("C-space")
H.keys("C-f C-f C-f C-f C-f")
H.eq(H.point(), 7)
H.keys("C-space")
H.keys("C-f C-f C-f")
H.eq(H.point(), 10)
H.keys("C-u C-space")
H.eq(H.echo(), "Mark popped", "first C-u C-space pops")
H.eq(H.point(), 7, "first C-u C-space jumps to current mark (7)")
H.eq(H.view().mark_active, false, "mark inactive after first pop")
H.keys("C-u C-space")
H.eq(H.echo(), "Mark popped", "second C-u C-space pops")
H.eq(H.point(), 2, "second C-u C-space jumps to previous mark (2)")
H.eq(H.view().mark_active, false, "mark inactive after second pop")

-- C-space C-space toggles mark off without pushing a duplicate.
H.set_text("abcdef", 1)
H.keys("C-space")
H.eq(H.view().mark_active, true, "first C-space activates mark")
H.keys("C-space")
H.eq(H.view().mark_active, false, "second C-space deactivates mark")
H.eq(H.echo(), "Mark deactivated", "C-space C-space echoes Mark deactivated")

-- C-w / M-w / C-y / M-y.
H.set_text("alpha beta gamma", 0)
H.keys("C-space M-f M-w")
H.eq(sel(), "none", "M-w deactivates mark")
H.eq(H.echo(), "Copied 5 bytes", "M-w copies region")
H.eq(core.sys.clip_get(), "alpha", "clipboard has copied region")
H.keys("C-f C-space M-f C-w")
H.eq(H.text(), "alpha  gamma", "C-w kills region")
H.eq(sel(), "none", "C-w deactivates mark")
H.keys("C-e C-y")
H.eq(H.text(), "alpha  gammabeta", "C-y yanks newest kill")
H.keys("M-y")
H.eq(H.text(), "alpha  gammaalpha", "M-y cycles to older kill")

-- C-w with no active region echoes "No active region".
H.keys("C-g C-w")
H.eq(H.echo(), "No active region", "C-w without region")

-- C-k, M-d, M-backspace, C-d.
H.set_text("one two three\nfour", 0)
H.keys("C-d")
H.eq(H.text(), "ne two three\nfour", "C-d deletes forward")
H.keys("M-d")
H.eq(H.text(), " two three\nfour", "M-d kills word forward")
H.keys("C-k")
H.eq(H.text(), "\nfour", "C-k kills to end of line")
H.set_text("foo bar", 7)
H.keys("M-backspace")
H.eq(H.text(), "foo ", "M-backspace kills word backward")

-- Undo: C-/, C-_ (via C-S--), C-x u.
H.set_text("", 0)
H.type("abc")
H.keys("C-/")
H.eq(H.text(), "", "C-/ undoes")
H.type("def")
H.keys("C-S--")
H.eq(H.text(), "", "C-S-- (C-_) undoes")
H.type("ghi")
H.keys("C-x u")
H.eq(H.text(), "", "C-x u undoes")

-- C-x h selects all.
H.set_text("select me", 2)
H.keys("C-x h")
H.eq(sel(), "0-9", "C-x h selects all")

-- Key bindings check for files/buffers/windows/help placeholders.
H.eq(keymap.lookup("C-x C-f"), "open_file")
H.eq(keymap.lookup("C-x 4 f"), "find_file_other_window")
H.eq(keymap.lookup("C-x C-s"), "save")
H.eq(keymap.lookup("C-x b"), "switch_to_buffer")
H.eq(keymap.lookup("C-x 4 b"), "switch_to_buffer_other_window")
H.eq(keymap.lookup("C-x k"), "kill_buffer")
H.eq(keymap.lookup("C-x C-c"), "quit")
H.eq(keymap.lookup("C-x C-q"), "read_only_mode")
H.eq(keymap.lookup("C-x d"), "dired")
H.eq(keymap.lookup("C-x C-j"), "dired_jump")
H.eq(keymap.lookup("C-x 4 d"), "dired_other_window")
H.eq(keymap.lookup("C-x 2"), "split_window_below")
H.eq(keymap.lookup("C-x 3"), "split_window_right")
H.eq(keymap.lookup("C-x o"), "other_window")
H.eq(keymap.lookup("C-x 0"), "delete_window")
H.eq(keymap.lookup("C-x 1"), "delete_other_windows")
H.eq(keymap.lookup("C-M-v"), "scroll_other_window")
H.eq(keymap.lookup("C-x C-+"), "text_scale_increase")
H.eq(keymap.lookup("C-x C-="), "text_scale_increase")
H.eq(keymap.lookup("C-x C--"), "text_scale_decrease")
H.eq(keymap.lookup("C-x C-0"), "text_scale_reset")
H.eq(keymap.lookup("M-x"), "execute_extended_command")
H.eq(keymap.lookup("C-u"), "universal_argument")
H.eq(keymap.lookup("C-h k"), "describe_key")

-- Live font zoom commands.
do
  require "cmd.windows"
  local orig_px = config.font_px
  commands.run("text_scale_reset")
  H.eq(config.font_px, 20, "text_scale_reset restores default font_px")
  H.eq(H.echo(), "Font size: 20px")
  commands.run("text_scale_increase")
  H.eq(config.font_px, 22, "text_scale_increase adds 2px")
  H.eq(H.echo(), "Font size: 22px")
  commands.run("text_scale_decrease")
  H.eq(config.font_px, 20, "text_scale_decrease subtracts 2px")
  H.eq(H.echo(), "Font size: 20px")
  commands.prefix_arg = 50
  commands.run("text_scale_increase")
  H.eq(config.font_px, 96, "text_scale_increase clamps at 96")
  commands.prefix_arg = 50
  commands.run("text_scale_decrease")
  H.eq(config.font_px, 6, "text_scale_decrease clamps at 6")
  commands.prefix_arg = nil
  commands.run("text_scale_reset")
  H.eq(config.font_px, orig_px, "font_px reset back to default")
end

-- Numeric prefix arg: C-u 4 C-f.
H.set_text("0123456789", 0)
H.keys("C-u")
H.type("4")
H.keys("C-f")
H.eq(H.point(), 4, "C-u 4 C-f advances 4 chars")
H.eq(commands.prefix_arg, nil, "prefix_arg cleared after C-f")

-- Unified C-g: clears pending prefix, prefix_arg, active mark, echoes "Quit".
H.set_text("abcdef", 0)
H.keys("C-space C-f C-f")
H.eq(sel(), "0-2")
H.keys("C-x")
H.eq(keymap.pending(), "C-x")
H.keys("C-g")
H.eq(keymap.pending(), nil, "C-g clears pending prefix")
H.eq(H.echo(), "Quit", "C-g echoes Quit")
H.keys("C-g")
H.eq(sel(), "none", "C-g deactivates mark")
H.eq(H.echo(), "Quit", "C-g echoes Quit on deactivate")

-- C-o (open_line) inserts newline and leaves point before it; C-S-backspace kills whole line.
H.set_text("hello", 2)
H.keys("C-o")
H.eq(H.text(), "he\nllo", "C-o inserts newline at point")
H.eq(H.point(), 2, "C-o leaves point before newline")
H.eq(keymap.lookup("C-o"), "open_line", "C-o bound to open_line")
H.eq(keymap.lookup("C-k"), "kill_line", "C-k stays kill_line")
H.eq(keymap.lookup("C-S-backspace"), "kill_whole_line", "C-S-backspace bound to kill_whole_line")

-- Switching to CUA via cub.config.keys = "cua" updates keymap immediately and keeps user bindings.
cub.bind("f5", "save")
cub.config.keys = "cua"
H.eq(bindings.active, "cua", "cub.config.keys = 'cua' switches active keymap")
H.eq(keymap.lookup("C-a"), "select_all", "CUA C-a is select_all")
H.eq(keymap.lookup("C-z"), "undo", "CUA C-z is undo")
H.eq(keymap.lookup("C-x"), "cut", "CUA C-x is cut")
H.eq(keymap.lookup("C-S-o"), "dired", "CUA C-S-o is dired")
H.eq(keymap.lookup("f5"), "save", "user binding survives switch to cua")

-- Switch back to Emacs.
cub.config.keys = "emacs"
H.eq(bindings.active, "emacs", "switching back to emacs works")
H.eq(keymap.lookup("C-a"), "line_start", "Emacs C-a is line_start")
H.eq(keymap.lookup("C-f"), "forward_char", "Emacs C-f is forward_char")
H.eq(keymap.lookup("f5"), "save", "user binding survives switch back to emacs")
keymap.unbind(keymap.global, "f5")
