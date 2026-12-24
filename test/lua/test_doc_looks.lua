-- Hidden markers and bullets in Org and Markdown: what each line shows, the line of point as
-- it is, tables and code left alone, edits, moving over hidden text, turning it off.
local H = dofile("test/lua/helpers.lua")
local commands = require "commands"
local core = require "core"
local edit = require "edit"
local inline = require "inline"
local modes = require "modes"
local view = require "view"

local buf = H.buf()
local ORG, MD = "org-mode", "markdown-mode"
-- Indentation has its own tests at the end.
require("vars").set("org_indent", false)

-- The text as it is shown.
local function seen(v)
  v = v or view.current()
  v:sync()
  local out, at = {}, 0
  for _, item in ipairs(inline.items(v, "doc-looks")) do
    if item.pos > at then
      out[#out + 1] = buf:read(at, item.pos - at)
      at = item.pos
    end
    if item.kind == "hide" then
      H.ok(not buf:read(item.pos, item.finish - item.pos):find("\n", 1, true), "a line break is never hidden")
      at = math.max(at, item.finish)
    else
      out[#out + 1] = item.text
    end
  end
  out[#out + 1] = buf:read(at, buf:len() - at)
  return table.concat(out)
end

-- Point goes to the first, empty line.
local function shows(mode, text, want)
  H.set_text("\n" .. text, 0)
  modes.set_major(buf, mode)
  H.eq(seen(), "\n" .. want, text)
end

shows(ORG, "* One\n** TODO Two *b*\n*** Three :t:\n", "● One\n ○ TODO Two b\n  ■ Three :t:\n")
shows(ORG, "A *b* /i/ _u_ +s+ =v= ~c~ 2*3*4\n", "A b i u s v c 2*3*4\n")
shows(ORG, "*é /nested/ 日本*!\n", "é nested 日本!\n")
shows(ORG, "[[https://a.b][the *site*]] [[id:x]] https://c.d\n", "the site id:x https://c.d\n")
shows(ORG, "- a\n  + b\n    - c\n      - d\n1. n\n- [ ] t\n", "• a\n  ◦ b\n    ▪ c\n      ▪ d\n1. n\n• [ ] t\n")
shows(ORG, "| *a* | - |\n|-----+---|\n", "| *a* | - |\n|-----+---|\n")
shows(ORG, "#+begin_src c\n*a* [[b]]\n- x\n#+end_src\n", "#+begin_src c\n*a* [[b]]\n- x\n#+end_src\n")
shows(ORG, "*over\ntwo* lines\n", "over\ntwo lines\n")

shows(MD, "# One\n\n### Two **b** ##\n", "One\n\nTwo b\n")
shows(MD, "Set\n===\n", "Set\n===\n")
shows(MD, "A **b** __b__ *i* _i_ ~~s~~ `c` ``d`e``\n", "A b b i i s c d`e\n")
shows(MD, "***both***\n", "both\n")
shows(MD, "[the **site**](https://a.b \"t\") <https://c.d> [ref][r]\n\n[r]: http://x\n",
  "the site https://c.d ref\n\n[r]: http://x\n")
-- Markup that ends its line, with more lines below.
shows(MD, "[a](http://x)\nSome text\nmore\n", "a\nSome text\nmore\n")
shows(MD, "**Host:** `alpha`\nThe *second* line has **words**\nend\n", "Host: alpha\nThe second line has words\nend\n")
shows(MD, "> **a**\n> b `c`\n> d\n", "> a\n> b c\n> d\n")
shows(MD, "**a**\r\nb *c*\r\nd\r\n", "a\r\nb c\r\nd\r\n")
shows(ORG, "* H <id:x>\nsee <https://e.org> *b* <mailto:a@b.c>\n", "● H id:x\nsee https://e.org b mailto:a@b.c\n")
shows(MD, "- a\n  * b\n1. n\n", "• a\n  ◦ b\n1. n\n")
shows(MD, "```\n**a**\n- x\n```\n", "```\n**a**\n- x\n```\n")
shows(MD, "| **a** |\n| ----- |\n", "| **a** |\n| ----- |\n")

-- The line of point shows as it is; the others follow edits.
local v = view.current()
H.set_text("*a*\n*b*\n*c*\n", 0)
modes.set_major(buf, ORG)
H.eq(seen(), "*a*\nb\nc\n", "point on the first line")
v:set_point(5)
H.eq(seen(), "a\n*b*\nc\n", "and on the second")
edit.insert(buf, 0, "*new* ")
H.eq(seen(), "new a\n*b*\nc\n", "after an edit")

-- A bullet is as wide as the stars; hidden text has no width.
H.set_text("\n*** x\n*b* y\n", 0)
modes.set_major(buf, ORG)
v:sync()
v:set_point(0)
v:sync()
H.eq(v:visual_column(5), 4, "after the bullet")
H.eq(v:visual_column(11), 2, "y, behind hidden stars")
H.eq(v:pos_at_visual_column(2, 2), 11, "and back")
H.eq(v:pos_at_visual_column(2, 0), 7, "the first column is the start of the line")

-- Two windows on one buffer each show the line of their own point.
H.set_text("*a*\n*b*\n", 0)
modes.set_major(buf, ORG)
v:set_point(0)
H.keys("C-x 2")
local below
for _, w in ipairs(require("window").list()) do
  if w.view ~= v then below = w.view end
end
below:set_point(4)
H.eq(seen(v), "*a*\nb\n")
H.eq(seen(below), "a\n*b*\n")
view.set_current(v)
H.keys("C-x 1")

-- Off and on again; other modes are left alone.
v:set_point(buf:len())
H.eq(seen(), "a\nb\n")
commands.run("doc_toggle_markers")
H.eq(seen(), "*a*\n*b*\n", "off")
commands.run("doc_toggle_markers")
H.eq(seen(), "a\nb\n", "on")
modes.set_major(buf, "fundamental-mode")
H.eq(seen(), "*a*\n*b*\n", "not in other modes")

-- Pictures: loaded in the background, shown below the line, also of point; the web, missing
-- and broken files keep their link.
local pictures = require "pictures"
local timer = require "timer"
local root = os.getenv("PWD") .. "/test/data/"
local function settle()
  for _ = 1, 300 do
    view.current():sync()
    if timer.pending() == 0 then return end
    os.execute("sleep 0.01")
    timer.fire(core.sys.now())
  end
  error("a picture never finished loading")
end
local function image_lines()
  local lines = {}
  for _, item in ipairs(inline.items(view.current(), "doc-looks")) do
    if item.kind == "image" then lines[#lines + 1] = buf:byte_to_line(item.pos) end
  end
  return table.concat(lines, " ")
end
modes.set_major(buf, ORG)
H.set_text("\n[[file:" .. root .. "small.png]] x\n[[file:" .. root .. "small.png][named]]\n[[file:" .. root
  .. "none.png]]\n[[https://a.b/c.png]]\n[[file:" .. root .. "turned.jpg]]\n[[file:" .. root .. "GraphemeBreakTest.png]]\n", 0)
settle()
H.eq(image_lines(), "1 5", "only links that are files, without a description")
view.current():set_point(3)
H.eq((settle() or image_lines()), "1 5", "also on the line of point")
local loaded = 0
local user = pictures.user(function() loaded = loaded + 1 end)
local function get() return pictures.get(user, root .. "turned.jpg", 400, 80) end
H.eq(get(), nil, "another size has to load")
settle()
H.eq(loaded, 1, "and says when it has")
H.eq(table.concat({ core.ui.image_size(get()) }, "x"), "52x80", "upright, and shrunk to fit")
commands.run("doc_toggle_pictures")
H.eq((settle() or image_lines()), "", "off")
commands.run("doc_toggle_pictures")
H.eq((settle() or image_lines()), "1 5", "on")

modes.set_major(buf, MD)
H.set_text("\n![a *b*](" .. root .. "small.png) x\n![gone](" .. root .. "none.png)\n", 0)
settle()
H.eq(seen(), "\na b x\n![gone](" .. root .. "none.png)\n", "the description stands for the link")

-- Any number of pictures in use stay; the others are forgotten. A FIFO is never waited for.
do
  local dir = os.tmpname()
  os.remove(dir)
  assert(core.file.mkdir(dir, 448))
  os.execute("for i in $(seq 120); do cp '" .. root .. "small.png' '" .. dir .. "'/$i.png; done; mkfifo '"
    .. dir .. "/fifo'; ln -s fifo '" .. dir .. "/link.png'")
  local function ask(who, first, last)
    local ids = {}
    for i = first, last do ids[#ids + 1] = pictures.get(who, dir .. "/" .. i .. ".png", 100, 100) end
    return ids
  end
  local one, two = pictures.user(function() end), pictures.user(function() end)
  ask(one, 1, 60)
  settle()
  local ids = ask(one, 1, 60)
  H.eq(#ids, 60, "more than are kept without a use")
  pictures.done(one)
  ask(two, 61, 120)
  settle()
  H.eq(#ask(two, 61, 120), 60)
  pictures.done(two)
  for _, id in ipairs(ids) do H.ok(core.ui.image_size(id), "still there for the first") end
  pictures.done(one)
  pictures.get(two, dir .. "/link.png", 100, 100)
  settle()
  local left = 0
  for _, id in ipairs(ids) do left = left + (core.ui.image_size(id) and 1 or 0) end
  H.ok(left < 60, "no longer in use: " .. left)
  -- Many sizes after each other, as while a window is resized: the last one has its pictures.
  local last
  for size = 1, 8 do
    if last then pictures.release(last) end
    last = pictures.user(function() end)
    for i = 1, 100 do pictures.get(last, dir .. "/" .. i .. ".png", 50 + size, 50) end
    pictures.done(last)
    if size % 2 == 0 then settle() end
  end
  local got = 0
  for i = 1, 100 do got = got + (pictures.get(last, dir .. "/" .. i .. ".png", 58, 50) and 1 or 0) end
  H.eq(got, 100, "all of the last size")
  pictures.release(last)
  os.execute("rm -r '" .. dir .. "'")
end

-- A block that ends outside of the footnote it starts in is no block: nothing is found twice.
modes.set_major(buf, ORG)
H.set_text("\n[fn:1] a\n#+begin_quote\n[fn:2] *b* c\n#+end_quote\n", 0)
H.eq(seen(), "\n[fn:1] a\n#+begin_quote\n[fn:2] b c\n#+end_quote\n")
modes.set_major(buf, MD)

-- A link definition that goes, in another section.
H.set_text("\nSee [the text][r]\n\n# Links\n\n[r]: http://x.y\n", 0)
H.eq(seen(), "\nSee the text\n\nLinks\n\n[r]: http://x.y\n")
edit.delete(buf, buf:text():find("[r]:", 1, true) - 1, buf:len())
H.eq(seen(), "\nSee [the text][r]\n\nLinks\n\n", "not a link any more")

-- While a large section is parsed again, what was hidden stays so and moves with the text.
for mode, line in pairs { [ORG] = "Some *bold* text and =code= here\n\n", [MD] = "Some **bold** text and `code` here\n\n" } do
  H.set_text("\n" .. line:rep(3000), 0)
  modes.set_major(buf, mode)
  settle()
  local before = seen()
  local shown_line = "\nSome bold text and code here\n"
  H.ok(before:sub(1, #shown_line) == shown_line, mode)
  edit.insert(buf, 0, "xy")
  H.eq(seen():sub(1, 2000), "xy" .. before:sub(1, 1998), mode .. ": at once")
  settle()
  H.eq(seen():sub(1, 2000), "xy" .. before:sub(1, 1998), mode .. ": and when parsed")
  -- An edit across a marker drops that one only.
  local at = buf:text():find("bold", 1, true) - 2
  edit.delete(buf, at, at + 1)
  local now = seen()
  settle()
  H.ok(now:find("code here\n\nSome bold text and code here\n", 1, true), now:sub(1, 200))
end

-- A long hidden target takes no rows of its own when the line wraps.
for _, size in ipairs { 3000, 12000, 40000 } do
  H.set_text("\nintro [[https://e.org/" .. ("a"):rep(size) .. "][the link]] and tail\nnext\n", 0)
  modes.set_major(buf, ORG)
  local v = view.current()
  if not v.wrap then commands.run("visual_line_mode") end
  settle()
  local _, intro = core.ui.pos_rect(v.id, 1)
  local _, tail = core.ui.pos_rect(v.id, buf:text():find("tail", 1, true) - 1)
  local _, next_line = core.ui.pos_rect(v.id, buf:text():find("next", 1, true) - 1)
  H.eq(tail, intro, "one row, target of " .. size)
  H.ok(next_line > intro, "and the next line below")
  -- The other way around: each row is found from any position in the line.
  v:set_point(buf:text():find("next", 1, true) - 1)
  H.keys("up up")
  H.eq(v:point(), 0, "up over it")
end

-- Org text shows indented to the title of its heading; the file does not change.
do
  local vars = require "vars"
  local v = view.current()
  vars.set("org_indent", true)
  shows(ORG, "intro\n* A\nbody\n\n- x\n** B *b*\nmore\n| a |\n", "intro\n● A\n  body\n  \n  • x\n ○ B b\n   more\n   | a |\n   ")
  shows(MD, "# A\nbody\n", "A\nbody\n")

  local words = "some words that go on "
  local text = "intro " .. words:rep(9) .. "\n* Head " .. words:rep(9) .. "\nBody. " .. words:rep(9) .. "\n- item " .. words:rep(9)
    .. "\n  10. deep é日本 " .. words:rep(9) .. "\n\n** Two\n\tTab " .. words:rep(9) .. "\n"
  H.set_text(text, 0)
  modes.set_major(buf, ORG)
  settle()
  local cell = core.ui.metrics().cell_w or select(1, core.ui.pos_rect(v.id, 1)) - select(1, core.ui.pos_rect(v.id, 0))
  local left = core.ui.pos_rect(v.id, 0)
  -- Where the first and the further rows of each line start, in cells; a sign shown as a
  -- bullet is found behind the bullet.
  local function starts(line)
    local ls, le = buf:line_bounds(line)
    local out, last_y = {}, nil
    local pos = ls
    while pos <= le do
      local x, y = core.ui.pos_rect(v.id, pos)
      if x and y ~= last_y then
        out[#out + 1] = (x - left) / cell
        last_y = y
      end
      pos = pos < le and buf:next_char(pos) or le + 1
    end
    return out
  end
  for line, want in pairs { [0] = { 0, 0 }, { 1, 2 }, { 2, 2 }, { 3, 4 }, { 2, 8 }, { 2 }, { 2 } } do
    local got = starts(line)
    H.eq(got[1], want[1], "first row of line " .. line)
    H.eq(#got > 1, want[2] ~= nil, "wraps: line " .. line)
    for i = 2, #got do H.eq(got[i], want[2], "row " .. i .. " of line " .. line) end
  end
  -- Clicking where a character shows finds it again, on every row.
  local function round_trip()
    local seen_at, checked = {}, 0
    local pos = 0
    while pos <= buf:len() do
      local x, y = core.ui.pos_rect(v.id, pos)
      if x then
        local key = x .. "," .. y
        -- Hidden text shares its place with what follows it.
        if not seen_at[key] then
          local back = core.ui.pos_at(v.id, x, y + 1)
          local bx, by = core.ui.pos_rect(v.id, back)
          H.ok(bx == x and by == y, string.format("%d at %s finds %d at %s,%s", pos, key, back, tostring(bx), tostring(by)))
          seen_at[key] = true
          checked = checked + 1
        end
      end
      if pos == buf:len() then break end
      pos = buf:next_char(pos)
    end
    return checked
  end
  H.ok(round_trip() > 300, "enough positions seen")
  vars.set_local(buf, "fill_column", 6)
  vars.set_local(buf, "wrap_at_fill_column", true)
  settle()
  round_trip()
  vars.set_local(buf, "wrap_at_fill_column", false)
  settle()

  -- Down and up again over indented rows ends where it began.
  local goal = select(1, buf:line_bounds(2)) + 5
  v:set_point(goal)
  for _ = 1, 8 do H.keys("down") end
  for _ = 1, 8 do H.keys("up") end
  H.eq(v:point(), goal, "down and up")

  -- Typing keeps the line where it is, also in a section that is parsed in the background.
  H.set_text("* A\n" .. ("Some text here\n\n"):rep(6000), 0)
  modes.set_major(buf, ORG)
  settle()
  v:set_point(4)
  edit.insert(buf, 4, "xy")
  H.eq(seen():sub(1, 60), ("● A\n  xySome text here\n  \n  Some text here\n  \n  Some text here"):sub(1, 60), "at once")
  settle()
  H.eq(buf:text():sub(1, 20), "* A\nxySome text here", "nothing is written into the text")
  commands.run("org_indent_mode")
  H.eq(seen():sub(1, 22), "● A\nxySome text here", "off")
  commands.run("org_indent_mode")
end
