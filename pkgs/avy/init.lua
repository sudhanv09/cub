-- avy: jump to any text on screen by typing the label shown on it, after github.com/abo-abo/avy.
--
--   cub.use("avy", { all_windows = true, keys = "asdfghjkl", bind = true })
--
-- Commands, and their keys unless bind = false
--   avy_goto_char     M-g c   read a character, label where it is
--   avy_goto_char_2   M-g C   the same with two characters
--   avy_goto_word     M-g w   words that start with a character
--   avy_goto_line     M-g l   lines
-- A small letter finds capitals too. Nearest to point come first. With a selection active, the
-- jump extends it.
local N = require "avy.needs"
local labels = require "avy.labels"

local options = { all_windows = true, keys = "asdfghjkl" }

local function windows()
  if not options.all_windows then return { cub.window.current() } end
  return cub.window.list()
end

-- Runs find(view, start, finish, add) on every line on screen, then goes to the picked place.
local function jump(find)
  local here = cub.window.current()
  local point = here.view:point()
  local places, dim = {}, {}
  for _, w in ipairs(windows()) do
    for _, r in ipairs(N.on_screen(w.view)) do
      dim[#dim + 1] = { view = w.view, start = r[1], finish = r[2] }
      find(w.view, r[1], r[2], function(pos)
        if w ~= here or pos ~= point then
          local far = w == here and math.abs(pos - point) or math.huge
          places[#places + 1] = { view = w.view, pos = pos, window = w, far = far, n = #places }
        end
      end)
    end
  end
  if #places == 0 then return cub.echo.show("Nothing to jump to") end
  table.sort(places, function(a, b)
    if a.far ~= b.far then return a.far < b.far end
    return a.n < b.n
  end)
  local place = labels.pick(places, { keys = options.keys, dim = dim })
  if not place then return end
  if place.window ~= here then cub.window.select(place.window) end
  place.view:set_point(place.pos)
end

local function read_text(count, label)
  local text = ""
  for _ = 1, count do
    cub.echo.show(label .. text)
    local ch = labels.char_of(cub.keymap.read_key())
    if not ch then
      cub.echo.show("")
      return
    end
    text = text .. ch
  end
  cub.echo.show("")
  return text
end

-- Finds text in a line; small letters match capitals.
local function matcher(text)
  local fold = text == text:lower()
  return function(line, from)
    return (fold and line:lower() or line):find(text, from, true)
  end
end

local function goto_text(count, word)
  return function()
    local text = read_text(count, word and "Word: " or "Character: ")
    if not text then return end
    local match = matcher(text)
    jump(function(view, start, finish, add)
      local line = view.buf:read(start, finish - start)
      local word_char = cub.vars.get("word_char", view.buf)
      local from = 1
      while true do
        local s = match(line, from)
        if not s then return end
        local before = word and s > 1 and view.buf:read(view.buf:prev_char(start + s - 1), 1)
        if not before or not word_char(before) then add(start + s - 1) end
        from = s + #text
      end
    end)
  end
end

return {
  doc = "Jump to text on screen by its label",
  setup = function(_, opts)
    if opts.all_windows == false then options.all_windows = false end
    options.keys = opts.keys or options.keys
    cub.command("avy_goto_char", goto_text(1), "Jump to a character on screen")
    cub.command("avy_goto_char_2", goto_text(2), "Jump to two characters on screen")
    cub.command("avy_goto_word", goto_text(1, true), "Jump to a word that starts with a character")
    cub.command("avy_goto_line", function()
      jump(function(_, start, _, add) add(start) end)
    end, "Jump to a line on screen")
    if opts.bind ~= false then
      cub.bind("M-g c", "avy_goto_char")
      cub.bind("M-g S-c", "avy_goto_char_2")
      cub.bind("M-g w", "avy_goto_word")
      cub.bind("M-g l", "avy_goto_line")
    end
  end,
}
