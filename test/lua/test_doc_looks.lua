-- Hidden markers and bullets in Org and Markdown: what each line shows, the line of point as
-- it is, tables and code left alone, edits, moving over hidden text, turning it off.
local H = dofile("test/lua/helpers.lua")
local commands = require "commands"
local edit = require "edit"
local inline = require "inline"
local modes = require "modes"
local view = require "view"

local buf = H.buf()
local ORG, MD = "org-mode", "markdown-mode"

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
