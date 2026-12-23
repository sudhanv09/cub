-- screen: deterministic headless screen driver for agents and scripts.
--
-- Drives cub through the real event path (cub_dispatch) and real software renderer
-- (ui_draw) with a real font, script-controlled virtual clock, PNG capture, pixel
-- diff, and exact row-based text dump. Zero overhead in normal windowed runs.
--
-- Usage:
--   local S = require("screen").open { width = 1000, height = 640, font_px = 20 }
--   S.keys("C-x 3"); S.type("hello"); S.click(400, 300); S.wheel(400, 300, -3)
--   S.step(16)
--   S.set_scale(2)   -- display scale change, as a compositor reports it
--   S.shot("/tmp/a.png")
--   print(S.dump())
--   local d = S.diff("/tmp/a.png", "/tmp/b.png", { out = "/tmp/diff.png", zoom = 2 })
local core = require "core"
local ffi = core.ffi
local vars = require "vars"
local config = require "config"
local fonts = require "fonts"
local window = require "window"
local completion_list = require "completion_list"

ffi.cdef [[
typedef struct {
  int width;
  int height;
  int x;
  int y;
  int w;
  int h;
  int64_t total_pixels;
  int64_t diff_pixels;
  double diff_ratio;
} CubScreenDiff;

void    cub_screen_clock_set(double ms);
double  cub_screen_timer_due_ms(void);
int     cub_screen_timer_take_due(void);
int     cub_screen_set_scale(float scale);
int     cub_screen_open(int w, int h);
int     cub_screen_resize(int w, int h);
int     cub_screen_draw(void);
int     cub_screen_shot(const char* path, int64_t path_len, int x, int y, int w, int h, int zoom);
int     cub_screen_diff(const char* path_a, int64_t len_a, const char* path_b, int64_t len_b,
                        const char* out_path, int64_t out_len, int zoom, CubScreenDiff* stats);
int64_t cub_screen_dump(int include_faces, char* out, int64_t cap);

int     cub_screen_sock_listen(const char* path, int64_t len);
int     cub_screen_sock_accept(int lfd);
int64_t cub_screen_sock_read_line(int fd, char* out, int64_t cap);
int     cub_screen_sock_write(int fd, const char* data, int64_t len);
void    cub_screen_sock_close(int fd);
void    cub_screen_sock_unlink(const char* path, int64_t len);
]]

local C = ffi.C
local EV = core.EV
local MOD = core.MOD
local MODS = { C = MOD.CTRL, M = MOD.ALT, S = MOD.SHIFT, s = MOD.SUPER }

local M = {}

local function check_rc(rc, what)
  if rc < 0 then error(what .. " failed (" .. tostring(rc) .. ")", 3) end
  return rc
end

local function dispatch(ev)
  ev.time_ms = core.sys.now()
  cub_dispatch(ev)
end

-- Delivers what background programs have ready, as the window loop would.
local function pump_programs()
  if not core.proc.wait(0) then return end
  local ev = ffi.new("CubEvent")
  ev.kind = EV.PROC
  dispatch(ev)
  C.cub_screen_draw()
end

-- Runs every pending parse. Drawing finds code inside the visible text (fences) that needs a
-- parse of its own, hence the second round.
local function finish_parses()
  repeat
    while core.ts.has_pending() do core.ts.step(0) end
    window.sync_all()
    C.cub_screen_draw()
  until not core.ts.has_pending()
end

local function parse_mods(m)
  if type(m) == "number" then return m end
  if type(m) ~= "string" then return 0 end
  local bits = 0
  for ch in m:gmatch("[CMSs]") do
    bits = bit.bor(bits, MODS[ch] or 0)
  end
  return bits
end

local function key_event(spec)
  local ev = ffi.new("CubEvent")
  ev.kind = EV.KEY
  local mods = 0
  local name = spec
  while true do
    local m, rest = name:match("^([CMSs])%-(.+)$")
    if not m then break end
    mods = bit.bor(mods, MODS[m])
    name = rest
  end
  if #name == 0 or #name > 16 then
    error("screen.keys: invalid key spec " .. tostring(spec), 3)
  end
  ev.mods = mods
  ev.key_len = #name
  ffi.copy(ev.key, name, #name)
  return ev
end

local function set_scale(scale)
  if type(scale) ~= "number" or C.cub_screen_set_scale(scale) < 0 then
    error("screen: scale must be a number in [0.5, 4] (headless only)", 3)
  end
end

-- The RESIZE a backend sends after a scale change: main.lua re-applies the config.
local function resized(w, h)
  local ev = ffi.new("CubEvent")
  ev.kind = EV.RESIZE
  ev.x = w
  ev.y = h
  dispatch(ev)
  C.cub_screen_draw()
end

local function apply_font(opts)
  local font_file = opts.font or opts.font_path
  if font_file then
    if type(font_file) ~= "string" or font_file == "" then
      error("screen.open: font path must be a non-empty string", 3)
    end
    local f = io.open(font_file, "rb")
    if not f then
      error("screen.open: font file not found: " .. font_file, 3)
    end
    f:close()
    vars.set("font_path", font_file)
  else
    vars.set("font_path", nil)
    vars.set("font_family", opts.font_family or "monospace")
  end
  if opts.font_px then vars.set("font_px", opts.font_px) end
  config.apply()
  local ok, err = fonts.apply()
  if not ok then
    error("screen.open: " .. tostring(err), 3)
  end
  core.ui.set_font_size(vars.get("font_px"))
end

function M.diff(path_a, path_b, opts)
  if type(path_a) ~= "string" or type(path_b) ~= "string" then
    error("screen.diff: expected two PNG paths", 2)
  end
  opts = opts or {}
  local out_path = opts.out or ""
  local zoom = opts.zoom or 0
  local stats = ffi.new("CubScreenDiff")
  local rc = C.cub_screen_diff(path_a, #path_a, path_b, #path_b,
    #out_path > 0 and out_path or nil, #out_path, zoom, stats)
  if rc == -2 then
    error("screen.diff: image dimensions do not match", 2)
  elseif rc < 0 then
    error("screen.diff: failed to read/write PNG (" .. tostring(rc) .. ")", 2)
  end
  return {
    width = stats.width,
    height = stats.height,
    x = stats.x,
    y = stats.y,
    w = stats.w,
    h = stats.h,
    total_pixels = tonumber(stats.total_pixels),
    diff_pixels = tonumber(stats.diff_pixels),
    diff_ratio = stats.diff_ratio,
    out = #out_path > 0 and out_path or nil,
  }
end

function M.open(opts)
  opts = opts or {}
  local width = opts.width or 800
  local height = opts.height or 600
  local start_ms = opts.start_ms or 1000

  C.cub_screen_clock_set(start_ms)
  set_scale(opts.scale or 1)
  check_rc(C.cub_screen_open(width, height), "screen.open")

  if opts.load_init then
    require("init").load_init()
  end
  apply_font(opts)

  resized(width, height)

  local S = {}

  function S.now()
    return core.sys.now()
  end

  function S.keys(seq)
    if type(seq) ~= "string" then error("screen.keys: expected string", 2) end
    for spec in seq:gmatch("%S+") do
      dispatch(key_event(spec))
    end
    C.cub_screen_draw()
  end

  function S.type(text)
    if type(text) ~= "string" then error("screen.type: expected string", 2) end
    for ch in text:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
      local ev = ffi.new("CubEvent")
      ev.kind = EV.TEXT
      ev.text_len = #ch
      ffi.copy(ev.text, ch, #ch)
      dispatch(ev)
    end
    C.cub_screen_draw()
  end

  function S.move(x, y, mods)
    local ev = ffi.new("CubEvent")
    ev.kind = EV.MOUSE_MOVE
    ev.button = 0
    ev.x = math.floor(x)
    ev.y = math.floor(y)
    ev.mods = parse_mods(mods)
    dispatch(ev)
  end

  function S.click(x, y, button, mods)
    local b = button or 1
    local m = parse_mods(mods)
    local down = ffi.new("CubEvent")
    down.kind = EV.MOUSE_DOWN
    down.button = b
    down.x = math.floor(x)
    down.y = math.floor(y)
    down.mods = m
    dispatch(down)

    local up = ffi.new("CubEvent")
    up.kind = EV.MOUSE_UP
    up.button = b
    up.x = math.floor(x)
    up.y = math.floor(y)
    up.mods = m
    dispatch(up)
    C.cub_screen_draw()
  end

  function S.drag(x0, y0, x1, y1, drag_opts)
    drag_opts = drag_opts or {}
    local steps = math.max(1, drag_opts.steps or 6)
    local delay_ms = drag_opts.delay_ms or 0
    local b = drag_opts.button or 1
    local m = parse_mods(drag_opts.mods)

    local down = ffi.new("CubEvent")
    down.kind = EV.MOUSE_DOWN
    down.button = b
    down.x = math.floor(x0)
    down.y = math.floor(y0)
    down.mods = m
    dispatch(down)

    for i = 1, steps do
      if delay_ms > 0 then S.step(delay_ms) end
      local t = i / steps
      local mv = ffi.new("CubEvent")
      mv.kind = EV.MOUSE_MOVE
      mv.button = b
      mv.x = math.floor(x0 + (x1 - x0) * t + 0.5)
      mv.y = math.floor(y0 + (y1 - y0) * t + 0.5)
      mv.mods = m
      dispatch(mv)
    end

    local up = ffi.new("CubEvent")
    up.kind = EV.MOUSE_UP
    up.button = b
    up.x = math.floor(x1)
    up.y = math.floor(y1)
    up.mods = m
    dispatch(up)
    C.cub_screen_draw()
  end

  function S.wheel(x, y, dy, dx, mods)
    local ev = ffi.new("CubEvent")
    ev.kind = EV.SCROLL
    ev.x = math.floor(x)
    ev.y = math.floor(y)
    ev.dy = dy or 0
    ev.dx = dx or 0
    ev.mods = parse_mods(mods)
    dispatch(ev)
    C.cub_screen_draw()
  end

  local function resize(w, h)
    width, height = math.floor(w), math.floor(h)
    check_rc(C.cub_screen_resize(width, height), "screen.resize")
  end

  function S.resize(w, h)
    resize(w, h)
    resized(width, height)
  end

  -- With w and h the framebuffer changes in the same event, as a Wayland
  -- window's buffer does with its scale.
  function S.set_scale(scale, w, h)
    set_scale(scale)
    if w then resize(w, h) end
    resized(width, height)
  end

  function S.step(ms)
    if type(ms) ~= "number" or ms < 0 then
      error("screen.step: ms must be a number >= 0", 2)
    end
    local target = core.sys.now() + ms
    -- Fire due timers at their exact scheduled times up to `target`.
    local guard = 0
    while guard < 10000 do
      local due = C.cub_screen_timer_due_ms()
      if due > 0 and due <= target then
        if due > core.sys.now() then C.cub_screen_clock_set(due) end
        if C.cub_screen_timer_take_due() ~= 0 then
          local ev = ffi.new("CubEvent")
          ev.kind = EV.TIMER
          dispatch(ev)
          guard = guard + 1
        else
          break
        end
      else
        break
      end
    end
    C.cub_screen_clock_set(target)
    pump_programs()
    finish_parses()
    return target
  end

  function S.shot(path, shot_opts)
    if type(path) ~= "string" or path == "" then
      error("screen.shot: expected output PNG path", 2)
    end
    shot_opts = shot_opts or {}
    finish_parses()
    check_rc(C.cub_screen_shot(
      path, #path,
      shot_opts.x or 0, shot_opts.y or 0,
      shot_opts.w or 0, shot_opts.h or 0,
      shot_opts.zoom or 1
    ), "screen.shot")
    return path
  end

  function S.dump(dump_opts)
    dump_opts = dump_opts or {}
    local inc_faces = dump_opts.faces and 1 or 0
    finish_parses()
    local len = tonumber(C.cub_screen_dump(inc_faces, nil, 0))
    check_rc(len, "screen.dump")
    if len == 0 then return "" end
    local buf = ffi.new("char[?]", len)
    check_rc(tonumber(C.cub_screen_dump(inc_faces, buf, len)), "screen.dump")
    local dump = ffi.string(buf, len)
    local st = completion_list.state()
    if st and st.rect then
      local r = st.rect
      local out = {
        string.format("completions rect=%d,%d,%d,%d selected=%d count=%d first=%d\n",
          r.x, r.y, r.w, r.h, st.index, st.count, st.first),
      }
      for i, row in ipairs(st.rows) do
        local sel = st.index == st.first + i - 1 and " selected" or ""
        out[#out + 1] = string.format("  row %d %q%s\n", i, row, sel)
      end
      dump = dump .. table.concat(out)
    end
    return dump
  end

  S.diff = M.diff

  function S.close()
    if core.ui.display_scale() ~= 1 then S.set_scale(1) end
    C.cub_screen_clock_set(-1)
  end

  return S
end

---------------------------------------------------------------------------
-- Live session server (`cub --screen [--socket PATH]`)
---------------------------------------------------------------------------

local function split_args(rest)
  local t = {}
  for w in rest:gmatch("%S+") do t[#t + 1] = w end
  return t
end

local function handle_line(state, line)
  local cmd, rest = line:match("^%s*(%S+)%s*(.-)%s*$")
  if not cmd or cmd == "" then return true, "" end

  if cmd == "quit" then
    if state.S then state.S.close() end
    return false, "bye"
  end

  if cmd == "open" then
    local a = split_args(rest)
    local opts = {}
    if a[1] then opts.width = tonumber(a[1]) end
    if a[2] then opts.height = tonumber(a[2]) end
    if a[3] then opts.font_px = tonumber(a[3]) end
    if a[4] then
      if a[4]:find("/", 1, true) then opts.font = a[4] else opts.font_family = a[4] end
    end
    if a[5] then opts.scale = tonumber(a[5]) end
    state.S = M.open(opts)
    return true, "opened"
  end

  if not state.S then
    state.S = M.open {}
  end
  local S = state.S
  pump_programs()

  if cmd == "scale" then
    S.set_scale(tonumber(rest))
    return true, ""
  elseif cmd == "keys" then
    S.keys(rest)
    return true, ""
  elseif cmd == "type" then
    S.type(rest)
    return true, ""
  elseif cmd == "move" then
    local a = split_args(rest)
    S.move(tonumber(a[1]), tonumber(a[2]), a[3])
    return true, ""
  elseif cmd == "click" then
    local a = split_args(rest)
    S.click(tonumber(a[1]), tonumber(a[2]), tonumber(a[3]), a[4])
    return true, ""
  elseif cmd == "drag" then
    local a = split_args(rest)
    S.drag(tonumber(a[1]), tonumber(a[2]), tonumber(a[3]), tonumber(a[4]), {
      steps = tonumber(a[5]),
      delay_ms = tonumber(a[6]),
    })
    return true, ""
  elseif cmd == "wheel" then
    local a = split_args(rest)
    S.wheel(tonumber(a[1]), tonumber(a[2]), tonumber(a[3]), tonumber(a[4]), a[5])
    return true, ""
  elseif cmd == "resize" then
    local a = split_args(rest)
    S.resize(tonumber(a[1]), tonumber(a[2]))
    return true, ""
  elseif cmd == "step" then
    local now = S.step(tonumber(rest) or 0)
    return true, tostring(now)
  elseif cmd == "shot" then
    local a = split_args(rest)
    local p = S.shot(a[1], {
      x = tonumber(a[2]), y = tonumber(a[3]),
      w = tonumber(a[4]), h = tonumber(a[5]),
      zoom = tonumber(a[6]),
    })
    return true, p
  elseif cmd == "dump" then
    return true, S.dump({ faces = rest == "faces" })
  elseif cmd == "diff" then
    local a = split_args(rest)
    local d = S.diff(a[1], a[2], { out = a[3], zoom = tonumber(a[4]) })
    return true, string.format("pixels=%d/%d ratio=%.6f box=%d,%d,%d,%d",
      d.diff_pixels, d.total_pixels, d.diff_ratio, d.x, d.y, d.w, d.h)
  elseif cmd == "eval" then
    local env = setmetatable({ S = S }, { __index = _G })
    local fn, err = loadstring("return " .. rest)
    if not fn then fn, err = loadstring(rest) end
    if not fn then error(err, 0) end
    setfenv(fn, env)
    local res = fn()
    return true, res ~= nil and tostring(res) or ""
  else
    error("unknown screen command: " .. cmd, 0)
  end
end

local function frame_reply(ok, body)
  body = tostring(body or "")
  return (ok and "OK " or "ERR ") .. tostring(#body) .. "\n" .. body .. "\n"
end

function M.serve(socket_path)
  local state = { S = nil }
  if not socket_path or socket_path == "" then
    while true do
      local line = io.stdin:read("*l")
      if not line then break end
      local ok, keep_or_err, body = pcall(handle_line, state, line)
      if not ok then
        io.stdout:write(frame_reply(false, keep_or_err))
        io.stdout:flush()
      else
        io.stdout:write(frame_reply(true, body))
        io.stdout:flush()
        if not keep_or_err then break end
      end
    end
    if state.S then state.S.close() end
    return
  end

  local lfd = C.cub_screen_sock_listen(socket_path, #socket_path)
  if lfd < 0 then
    error("screen.serve: cannot listen on " .. socket_path .. " (the path must not exist yet)", 2)
  end
  local line_buf = ffi.new("char[65536]")
  local running = true
  while running do
    local cfd = C.cub_screen_sock_accept(lfd)
    if cfd < 0 then break end
    while running do
      local n = tonumber(C.cub_screen_sock_read_line(cfd, line_buf, 65536))
      if n < 0 then break end
      local line = ffi.string(line_buf, n)
      local ok, keep_or_err, body = pcall(handle_line, state, line)
      local reply = ok and frame_reply(true, body) or frame_reply(false, keep_or_err)
      C.cub_screen_sock_write(cfd, reply, #reply)
      if ok and not keep_or_err then running = false end
    end
    C.cub_screen_sock_close(cfd)
  end
  C.cub_screen_sock_close(lfd)
  C.cub_screen_sock_unlink(socket_path, #socket_path)
  if state.S then state.S.close() end
end

return M
