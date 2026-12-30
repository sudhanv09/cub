-- meow.state: the state of each buffer, the selection of each view, and the number hints.
--
-- A selection has a kind (char, word, symbol, line, block, join, find, till, visit, transient).
-- While it is "expandable" the motion of its kind extends it; otherwise that starts a new one.
-- nav(pos, n) of a selection finds the place n further on, for the digits.
local modes = cub.modes

local S = {
  NORMAL = "meow_normal_mode",
  INSERT = "meow_insert_mode",
  MOTION = "meow_motion_mode",
  BEACON = "meow_beacon_mode", -- on top of NORMAL
  options = {
    cursor = { normal = "block", insert = "bar", motion = "block" },
    motion = true,                                          -- states for Dired and the like
    hints = 10,                                             -- number hints shown; 0 for none
    hint_ms = 1000,
    no_hints = { ["markdown-mode"] = true, ["org-mode"] = true },
  },
}

local views = setmetatable({}, { __mode = "k" }) -- view -> { buf, kind, expand, nav, ch, history }

local CURSOR = { [S.NORMAL] = "normal", [S.INSERT] = "insert", [S.MOTION] = "motion" }

function S.is(buf, name) return modes.is_minor_enabled(buf, name) end

function S.switch(buf, to)
  for name, key in pairs(CURSOR) do
    if name == to then
      modes.enable_minor(buf, name)
      cub.vars.set_local(buf, "ui.cursor_style", S.options.cursor[key])
    else
      modes.disable_minor(buf, name)
    end
  end
  if to ~= S.NORMAL then modes.disable_minor(buf, S.BEACON) end
  if buf.terminal and buf.terminal.typing ~= (to == S.INSERT) then cub.terminal.set_typing(buf, to == S.INSERT) end
end

-- Gives a buffer the state it should have. Lists (Dired, help ...) get MOTION, all else NORMAL;
-- a terminal INSERT while its program has the keys.
function S.ensure(buf)
  -- In a prompt the current buffer is the prompt's own, where keys must type.
  if not buf or cub.prompt.active() then return end
  if buf.terminal then
    local want = buf.terminal.typing and S.INSERT or S.NORMAL
    if not S.is(buf, want) then S.switch(buf, want) end
    return
  end
  local list = buf.special and buf.read_only
  if list and not S.options.motion then return end
  if list then
    if not S.is(buf, S.MOTION) then S.switch(buf, S.MOTION) end
  elseif not S.is(buf, S.NORMAL) and not S.is(buf, S.INSERT) then
    S.switch(buf, S.NORMAL)
  end
end

-- ---- selections

function S.current()
  local v = cub.view.current()
  local st = views[v]
  if not st or st.buf ~= v.buf then
    st = { buf = v.buf, history = {} }
    views[v] = st
  end
  if not v:mark() then st.kind, st.expand, st.nav = nil, nil, nil end
  return v, v.buf, st
end

function S.cancel(v, st)
  v:deactivate_mark()
  st.kind, st.expand, st.nav = nil, nil, nil
  st.history = {}
end

function S.backward(v)
  local mark = v:mark()
  return mark ~= nil and v:point() < mark
end

local hints = nil -- { view, timer }

function S.clear_hints()
  if not hints then return end
  cub.timer.cancel(hints.timer)
  cub.inline.clear(hints.view, "meow_hints")
  hints = nil
end

-- Shows where the digits would take the selection.
function S.show_hints()
  S.clear_hints()
  local v, buf, st = S.current()
  local o = S.options
  if not st.nav or o.hints < 1 or o.no_hints[buf.major_mode] or cub.macro.running() or S.is(buf, S.BEACON) then return end
  local dir = S.backward(v) and -1 or 1
  local top, bottom = v.scroll_line, v.scroll_line + v:visible_lines()
  local items, pos = {}, v:point()
  for i = 1, math.min(o.hints, 10) do
    local nxt = st.nav(pos, dir)
    if not nxt or nxt == pos then break end
    pos = nxt
    local line = buf:byte_to_line(pos)
    if line < top or line > bottom then break end
    local at = st.kind == "line" and buf:line_to_byte(line) or pos
    local ch = at < buf:len() and buf:read(at, buf:next_char(at) - at)
    if ch and ch ~= "\n" and ch ~= "\t" then
      items[#items + 1] = { pos = at, finish = at + #ch, kind = "hide" }
    end
    items[#items + 1] = { pos = at, text = tostring(i % 10), face = "meow_hint" }
  end
  if #items == 0 then return end
  cub.inline.set(v, "meow_hints", items)
  hints = { view = v, timer = cub.timer.after(o.hint_ms, S.clear_hints) }
end

-- Selects from mark to pos.
function S.select(kind, expand, mark, pos, nav)
  local v, _, st = S.current()
  st.history[#st.history + 1] = { kind = st.kind, expand = st.expand, nav = st.nav, mark = v:mark(), point = v:point() }
  v:set_point(pos)
  v:set_mark(mark, true)
  st.kind, st.expand, st.nav = kind, expand, nav
  if nav then S.show_hints() end
  return st
end

return S
