-- avy.labels: shows a label at each of some places and reads which one is meant. For any package:
--
--   labels.pick(places, opts?) -> place | nil, action    only inside a command
--     places: { { view, pos, ... }, ... }, the most likely ones first: they get the shortest labels
--     opts.keys      the letters of the labels (default "asdfghjkl")
--     opts.actions   { [key] = value }: a key typed before the label, returned as the action
--     opts.over      false puts labels before the text instead of over it
--     opts.dim       ranges { view, start, finish } to dim meanwhile
--   labels.make(count, keys) -> labels    none of them starts with another
local M = {}

cub.faces.define("avy_label", { fg = 0xffffff, bg = 0xc4314b, bold = true }, "avy: the label of a place.")
cub.faces.define("avy_dim", { fg = 0x5c6370 }, "avy: the text while labels are shown.")

function M.make(count, keys)
  local queue, first = {}, 1
  for key in keys:gmatch(".") do queue[#queue + 1] = key end
  assert(#queue > 1, "labels need at least two keys")
  -- One label too few: the first, shortest one that is left becomes a prefix. Those that become
  -- prefixes come from the front, so what stays short is sorted to the front in the end.
  while #queue - first + 1 < count do
    local prefix = queue[first]
    first = first + 1
    for key in keys:gmatch(".") do queue[#queue + 1] = prefix .. key end
  end
  local out = {}
  for i = first, first + count - 1 do out[#out + 1] = queue[i] end
  return out
end

local function draw(places, typed, over)
  local by_view = {}
  for i, p in ipairs(places) do
    if p.label:sub(1, #typed) == typed then
      by_view[p.view] = by_view[p.view] or {}
      table.insert(by_view[p.view], p)
    end
  end
  for view, list in pairs(by_view) do
    table.sort(list, function(a, b) return a.pos < b.pos end)
    local buf, items = view.buf, {}
    for i, p in ipairs(list) do
      local rest = p.label:sub(#typed + 1)
      if over ~= false then
        -- As many characters go as the label is long, up to the next label and the line's end.
        local stop, finish = list[i + 1] and list[i + 1].pos or buf:len(), p.pos
        for _ = 1, #rest do
          if finish >= stop or buf:read(finish, 1) == "\n" then break end
          finish = buf:next_char(finish)
        end
        if finish > p.pos then items[#items + 1] = { pos = p.pos, finish = finish, kind = "hide" } end
      end
      items[#items + 1] = { pos = p.pos, text = rest, face = "avy_label" }
    end
    cub.inline.set(view, "avy", items)
  end
  return by_view
end

local NAMED = { space = " " }

-- The character a key types, or nil.
function M.char_of(key)
  if not key then return end
  local upper = key:match("^S%-(%l)$")
  local ch = upper and upper:upper() or NAMED[key] or key
  if ch:match("^[%z\1-\127\194-\244][\128-\191]*$") then return ch end
end

function M.pick(places, opts)
  opts = opts or {}
  if #places == 0 then return end
  if #places == 1 and not opts.actions then return places[1] end
  local names = M.make(#places, opts.keys or "asdfghjkl")
  local views, gens = {}, {}
  for i, p in ipairs(places) do
    p.label = names[i]
    views[p.view], gens[p.view] = true, p.view.buf.gen
  end
  for _, d in ipairs(opts.dim or {}) do
    local spans = views[d.view] == true and {} or views[d.view] or {}
    spans[#spans + 1] = { start = d.start, finish = d.finish, face = "avy_dim" }
    views[d.view] = spans
  end
  for view, spans in pairs(views) do
    if spans ~= true then cub.decor.set(view, "avy", spans, { priority = 100 }) end
  end

  local typed, action, result = "", nil, nil
  while true do
    local left = draw(places, typed, opts.over)
    for view in pairs(views) do
      if not left[view] then cub.inline.clear(view, "avy") end
    end
    local key = cub.keymap.read_key()
    local ch = M.char_of(key)
    if not ch then break end -- C-g, Escape and the like
    local changed = false
    for view, gen in pairs(gens) do changed = changed or view.buf.gen ~= gen end
    if changed then
      cub.echo.show("The text changed meanwhile")
      break
    end
    if typed == "" and opts.actions and opts.actions[ch] then
      action = opts.actions[ch]
    else
      typed = typed .. ch
      local possible = false
      for _, p in ipairs(places) do
        if p.label == typed then result = p end
        possible = possible or p.label:sub(1, #typed) == typed
      end
      if result then break end
      if not possible then
        cub.echo.show("No label " .. typed)
        break
      end
    end
  end
  for view in pairs(views) do
    cub.inline.clear(view, "avy")
    cub.decor.clear(view, "avy")
  end
  return result, action
end

return M
