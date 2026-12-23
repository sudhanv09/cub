-- cmd.dabbrev: M-/ cycling expansion and C-M-/ completion.
jit.off()
local H = dofile("test/lua/helpers.lua")
local buffer = require "buffer"
local edit = require "edit"
local undo = require "undo"
local vars = require "vars"
local keymap = require "keymap"

local function switch_to(b)
  H.view():set_buffer(b)
  buffer.set_current(b)
end

local function fill(b, text)
  edit.replace(b, 0, b:len(), text, { undo = false })
  undo.reset(b)
end

local home = H.buf()
local extra = {}
local function new_buf(name, text, opts)
  local b = buffer.new(name, opts)
  if text then fill(b, text) end
  extra[#extra + 1] = b
  return b
end
local function clear_extra()
  switch_to(home)
  for _, b in ipairs(extra) do
    if b.alive then buffer.kill(b) end
  end
  extra = {}
  switch_to(home)
end

-- Keys are bound to the commands without a clash.
H.eq(keymap.lookup("M-/"), "dabbrev_expand")
H.eq(keymap.lookup("C-M-/"), "dabbrev_completion")

-- 1. Backward first, then forward, cycling and wrap back to the original.
H.set_text("fooz alpha foobar beta foobaz gamma fo", #"fooz alpha foobar beta foobaz gamma fo")
H.keys("M-/")
H.eq(H.text(), "fooz alpha foobar beta foobaz gamma foobaz", "backward nearest candidate first")
H.eq(H.point(), #H.text(), "point after expansion")
H.keys("M-/")
H.ok(H.text():sub(-6) == "foobar", "second backward candidate")
H.keys("M-/")
H.ok(H.text():sub(-4) == "fooz", "third backward candidate")
H.keys("M-/")
H.eq(H.text(), "fooz alpha foobar beta foobaz gamma fo", "wrap restores original text")
H.ok(H.echo():find("No further dynamic expansion", 1, true), "wrap message")
H.eq(H.point(), #H.text(), "point after restored original")

-- Forward scan comes after the current buffer's backward scan.
H.set_text("fooz alpha fo beta foobar", #"fooz alpha fo")
H.keys("M-/")
H.eq(H.text(), "fooz alpha fooz beta foobar", "backward candidate first")
H.keys("M-/")
H.eq(H.text(), "fooz alpha foobar beta foobar", "then forward candidate")
H.keys("M-/")
H.eq(H.text(), "fooz alpha fo beta foobar", "forward wrap")

-- 2. Distinct candidates: duplicates are skipped, and the original word is not offered.
H.set_text("foobar x foobar beta foobar fo", #"foobar x foobar beta foobar fo")
H.keys("M-/")
H.eq(H.text(), "foobar x foobar beta foobar foobar", "single distinct candidate")
H.keys("M-/")
H.eq(H.text(), "foobar x foobar beta foobar fo", "next press wraps, duplicates never repeat")
H.ok(H.echo():find("No further dynamic expansion", 1, true), "no further message")

-- The word at point (full word around point) is not offered.
H.set_text("foozz x foobar", 10)
H.keys("M-/")
H.eq(H.text(), "foozz x foozzobar", "current word excluded, suffix after point kept")
H.eq(H.point(), 13, "point after inserted expansion")
H.keys("M-/")
H.eq(H.text(), "foozz x foobar", "wrap restores the original prefix")

-- A command other than dabbrev_expand ends the cycle.
H.set_text("fooz foobar x fo", #"fooz foobar x fo")
H.keys("M-/")
H.eq(H.text(), "fooz foobar x foobar", "cycle started")
H.keys("C-g")
H.keys("M-/")
H.eq(H.text(), "fooz foobar x foobar", "after another command the new prefix is the full word")
H.ok(H.echo():find("No dynamic expansion", 1, true), "fresh cycle finds no expansion for the full word")

-- 3. Other live non-special buffers in MRU order; special buffers skipped; read-only scanned.
do
  local b_old = new_buf("dab-old", "foo_old x z")
  local b_new = new_buf("dab-new", "foo_new x z")
  local b_special = new_buf(" *dab-special*", "foo_special x z", { special = true })
  local b_ro = new_buf("dab-ro", "foo_ro x z")
  b_ro.read_only = true
  fill(home, "x fo")
  -- MRU order: home, b_ro, b_special, b_new, b_old.
  buffer.set_current(b_old)
  buffer.set_current(b_new)
  buffer.set_current(b_special)
  buffer.set_current(b_ro)
  switch_to(home)
  H.view():set_point(#H.text())
  H.keys("M-/")
  H.eq(H.text(), "x foo_ro", "most recent other buffer first")
  H.keys("M-/")
  H.eq(H.text(), "x foo_new", "next other buffer; special skipped")
  H.keys("M-/")
  H.eq(H.text(), "x foo_old", "oldest other buffer")
  H.keys("M-/")
  H.eq(H.text(), "x fo", "wrap across buffers")
  clear_extra()
end

-- 4. Case rules: lowercase prefix folds case, uppercase prefix is exact, insert as written.
H.set_text("FooBar x fo", #"FooBar x fo")
H.keys("M-/")
H.eq(H.text(), "FooBar x FooBar", "lowercase prefix matches camel-case word as written")
H.set_text("foobar middle FooBar x fo", #"foobar middle FooBar x fo")
H.keys("M-/")
H.eq(H.text(), "foobar middle FooBar x FooBar", "nearest match offered in original case")
H.keys("M-/")
H.eq(H.text(), "foobar middle FooBar x foobar", "second case variant is distinct and as written")
H.set_text("foobar middle FooBar end Foo", #"foobar middle FooBar end Foo")
H.keys("M-/")
H.eq(H.text(), "foobar middle FooBar end FooBar", "uppercase prefix matches exact case only")
H.keys("M-/")
H.eq(H.text(), "foobar middle FooBar end Foo", "exact-case candidate wraps; wrong case skipped")

-- 5. UTF-8 words and underscore.
H.set_text("naïve_test x na", #"naïve_test x na")
H.keys("M-/")
H.eq(H.text(), "naïve_test x naïve_test", "UTF-8 word with underscore expands whole")
H.set_text("naïve_test x naï", #"naïve_test x naï")
H.keys("M-/")
H.eq(H.text(), "naïve_test x naïve_test", "non-ASCII prefix matches")
H.set_text("foobar x foo", #"foobar x foo")
H.keys("M-/")
H.eq(H.text(), "foobar x foobar", "underscore/ASCII prefix")
H.set_text("foo_bar x foo", #"foo_bar x foo")
H.keys("M-/")
H.eq(H.text(), "foo_bar x foo_bar", "underscore is a word character")

-- 6. Chunk boundaries: words and prefixes crossing a chunk boundary are found whole.
do
  local boundary_buf = new_buf("dab-chunk-other", string.rep(" ", 4094) .. "foobarbaz")
  fill(home, "fo")
  switch_to(boundary_buf)
  buffer.set_current(home) -- home is MRU, boundary_buf is an older other buffer
  switch_to(home)
  H.view():set_point(2)
  H.keys("M-/")
  H.eq(H.text(), "foobarbaz", "word and prefix crossing a forward chunk boundary are whole")
  clear_extra()
end
do
  -- The backward scan's CHUNK boundary falls inside "foobar_target".
  local tail = string.rep(" ", 4086) .. "fo"
  fill(home, "foobar_target" .. tail)
  H.view():set_point(#("foobar_target" .. tail))
  H.keys("M-/")
  H.eq(H.text(), "foobar_target" .. string.rep(" ", 4086) .. "foobar_target",
    "word crossing a backward chunk boundary is found whole")
  clear_extra()
end

-- 7. Read-only buffers: current refuses, other read-only buffers were scanned above.
H.set_text("foobar x fo", #"foobar x fo")
H.buf().read_only = true
H.keys("M-/")
H.eq(H.text(), "foobar x fo", "read-only current buffer unchanged by M-/")
H.ok(H.echo():find("read%-only"), "read-only message")
H.keys("C-M-/")
H.eq(H.text(), "foobar x fo", "read-only current buffer unchanged by C-M-/")
H.buf().read_only = false

-- 8. Completion: unique candidate inserts directly; ambiguous opens the prompt.
H.set_text("foobar x fo", #"foobar x fo")
H.keys("C-M-/")
H.eq(H.text(), "foobar x foobar", "unique completion inserts directly")
H.keys("C-/")
H.eq(H.text(), "foobar x fo", "completion is one undo step")

H.set_text("FooBar x fo", #"FooBar x fo")
H.keys("C-M-/")
H.eq(H.text(), "FooBar x FooBar", "completion applies the ignore-case rule and inserts as written")

H.set_text("foobar foobaz x fo", #"foobar foobaz x fo")
local prompt_buf = H.buf()
H.keys("C-M-/")
H.eq(prompt_buf:text(), "foobar foobaz x fo", "ambiguous completion leaves the buffer while prompting")
H.eq(H.minibuffer(), "Dabbrev: fo", "prompt starts from the current prefix")
H.eq(H.completions(), "foobar\nfoobaz", "the candidates are listed")
H.keys("tab")
H.eq(H.minibuffer(), "Dabbrev: foobar", "TAB inserts the selected candidate")
H.keys("M-enter")
H.eq(H.minibuffer(), nil, "prompt closed")
H.eq(H.text(), "foobar foobaz x foobar", "chosen candidate replaces the prefix")

H.set_text("FooBar FooBaz x fo", #"FooBar FooBaz x fo")
H.keys("C-M-/")
H.eq(H.minibuffer(), "Dabbrev: fo", "case-insensitive prompt starts from the prefix")
H.keys("tab")
H.eq(H.minibuffer(), "Dabbrev: FooBar", "TAB inserts the selected candidate as it is written")
H.keys("M-enter")
H.eq(H.text(), "FooBar FooBaz x FooBar", "chosen candidate keeps its case")

-- Cancel keeps the buffer unchanged.
H.set_text("foobar foobaz x fo", #"foobar foobaz x fo")
H.keys("C-M-/")
H.eq(H.minibuffer(), "Dabbrev: fo", "prompt opened")
H.keys("escape")
H.eq(H.minibuffer(), nil, "prompt cancelled")
H.eq(H.text(), "foobar foobaz x fo", "cancel changes nothing")

-- No candidates and no word use messages and change nothing.
H.set_text("zzz x fo", #"zzz x fo")
H.keys("C-M-/")
H.eq(H.text(), "zzz x fo", "completion with no candidate changes nothing")
H.ok(H.echo():find("No dynamic expansion", 1, true), "completion no candidate message")
H.keys("M-/")
H.eq(H.text(), "zzz x fo", "expand with no candidate changes nothing")
H.set_text("hello ", 6)
H.keys("M-/")
H.eq(H.text(), "hello ", "no word before point leaves text")
H.eq(H.echo(), "No word before point", "no word message")
H.keys("C-M-/")
H.eq(H.echo(), "No word before point", "no word message for completion")

-- 9. Scanning cap variable.
do
  local old = vars.get("dabbrev_max_scan_bytes")
  local capped = new_buf("dab-cap", string.rep(" ", 8) .. "foobar")
  fill(home, "fo")
  switch_to(capped)
  buffer.set_current(home)
  switch_to(home)
  H.view():set_point(2)
  H.ok(vars.set("dabbrev_max_scan_bytes", 8), "set small cap")
  H.keys("M-/")
  H.eq(H.text(), "fo", "candidate beyond the cap in another buffer is not scanned")
  H.keys("C-M-/")
  H.eq(H.text(), "fo", "completion also respects the cap")
  H.ok(vars.set("dabbrev_max_scan_bytes", 20), "raise cap")
  H.keys("M-/")
  H.eq(H.text(), "foobar", "candidate within the cap is found")
  vars.set("dabbrev_max_scan_bytes", old)
  clear_extra()
end
do
  local old = vars.get("dabbrev_max_scan_bytes")
  fill(home, "foobar x fo")
  H.view():set_point(#H.text())
  H.ok(vars.set("dabbrev_max_scan_bytes", 2), "set small cap for completion current buffer")
  H.keys("C-M-/")
  H.eq(H.text(), "foobar x fo", "completion caps the current buffer scan too")
  H.ok(H.echo():find("No dynamic expansion", 1, true), "capped completion message")
  vars.set("dabbrev_max_scan_bytes", old)
end

-- 10. Undo per press over a cycle; undo restores the previous expansion.
H.set_text("fooz foobar x fo", #"fooz foobar x fo")
H.keys("M-/")
H.eq(H.text(), "fooz foobar x foobar", "first expansion")
H.keys("M-/")
H.eq(H.text(), "fooz foobar x fooz", "second expansion")
H.keys("C-/")
H.eq(H.text(), "fooz foobar x foobar", "undo reverts one press")
H.keys("C-/")
H.eq(H.text(), "fooz foobar x fo", "undo reverts the first press")

-- 11. No word before point for expand too (already covered above); expand with no candidates.
H.set_text("zzz fo", #"zzz fo")
H.keys("M-/")
H.eq(H.text(), "zzz fo", "no candidate leaves text")
H.ok(H.echo():find("No dynamic expansion", 1, true), "no candidate message for expand")

clear_extra()
