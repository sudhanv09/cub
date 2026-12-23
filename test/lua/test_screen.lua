-- Tests for lua/screen.lua and src/screen.c3: deterministic headless screen driver,
-- PNG shot/diff, exact row-based dump agreeing with cub_view_pos_at, virtual clock
-- frame-by-frame smooth scrolling, font errors, and live session (stdin + Unix socket).
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local screen = require "screen"
local vars = require "vars"
local buffer = require "buffer"
local window = require "window"
local modes = require "modes"
local edit = require "edit"

local TMP = "/tmp/cub_test_screen"
os.execute("rm -rf " .. TMP .. " && mkdir -p " .. TMP)

local function read_all(path)
  local f = assert(io.open(path, "rb"))
  local s = f:read("*a")
  f:close()
  return s
end

-- 1. Missing font file and missing font family raise clear errors.
do
  local ok1, err1 = pcall(screen.open, { font = "/tmp/no-such-cub-font-12345.ttf" })
  H.eq(ok1, false, "missing font file fails")
  H.ok(tostring(err1):find("not found", 1, true) ~= nil, "clear missing font file error: " .. tostring(err1))

  local ok2, err2 = pcall(screen.open, { font_family = "CubNoSuchFontFamilyXYZ999" })
  H.eq(ok2, false, "missing font family fails")
  H.ok(tostring(err2):find("no font family", 1, true) ~= nil, "clear missing family error: " .. tostring(err2))
end

-- 2. Open real-font headless screen, verify font_px, layout, dump, and pos_at agreement.
local S = screen.open { width = 900, height = 560, font_px = 18 }
do
  local d0 = S.dump()
  H.ok(d0:find("screen 900x560 font_px=18.0", 1, true) ~= nil, "dump header reflects size and font_px")

  local lines = {}
  for i = 1, 80 do
    lines[i] = string.format("line %03d: %s", i, string.rep("word ", 12))
  end
  H.set_text(table.concat(lines, "\n") .. "\n", 0)
  modes.enable_minor(H.buf(), "visual-line-mode")
  S.keys("C-x 3")
  S.click(120, 40)
  S.keys("C-space C-n C-f C-f C-f")
  S.shot(TMP .. "/a.png")

  local dump = S.dump { faces = true }
  H.ok(dump:find("scrollbar ", 1, true) ~= nil, "dump includes scrollbar")
  H.ok(dump:find("selection ", 1, true) ~= nil, "dump includes active selection")
  H.ok(dump:find("mode_line ", 1, true) ~= nil, "dump includes mode line")
  H.ok(dump:find("echo ", 1, true) ~= nil, "dump includes echo area")

  -- Parse every window's text_x, cursor, and rows from dump and verify cub_view_pos_at agrees.
  local cur_vid, cur_tx = nil, nil
  local rows_checked, cursors_checked = 0, 0
  for line in dump:gmatch("[^\n]+") do
    local vid, tx = line:match("^window id=(%d+) rect=%S+ text=(%d+),")
    if vid then
      cur_vid = tonumber(vid)
      cur_tx = tonumber(tx)
    else
      local cpos, cx, cy, ch = line:match("^  cursor pos=(%d+) line=%d+ col=%d+ x=(%-?%d+) y=(%-?%d+) h=(%d+)")
      if cpos and cur_vid then
        local got = core.ui.pos_at(cur_vid, tonumber(cx), tonumber(cy) + math.floor(tonumber(ch) / 2))
        H.eq(got, tonumber(cpos), "dump cursor (x,y) agrees with cub_view_pos_at")
        cursors_checked = cursors_checked + 1
      end
      local bs, ry, rh = line:match("^  row %d+ line=%d+ bytes=(%d+)%.%.%d+ y=(%-?%d+) h=(%d+)")
      if bs and cur_vid and cur_tx then
        local y_mid = tonumber(ry) + math.floor(tonumber(rh) / 2)
        if y_mid >= 0 then
          local got = core.ui.pos_at(cur_vid, cur_tx, y_mid)
          H.eq(got, tonumber(bs), "dump row start agrees with cub_view_pos_at at y=" .. y_mid)
          rows_checked = rows_checked + 1
        end
      end
    end
  end
  H.ok(cursors_checked >= 2, "checked cursors across split windows")
  H.ok(rows_checked >= 20, "checked >= 20 visual rows against pos_at: " .. rows_checked)

  -- Region + zoom shot and diff.
  S.shot(TMP .. "/crop.png", { x = 40, y = 10, w = 120, h = 60, zoom = 2 })
  local same_crop = S.diff(TMP .. "/crop.png", TMP .. "/crop.png")
  H.eq(same_crop.width, 240, "zoom=2 doubles crop width")
  H.eq(same_crop.height, 120, "zoom=2 doubles crop height")
  H.eq(same_crop.diff_pixels, 0, "identical crop diff_pixels is 0")
  H.eq(same_crop.diff_ratio, 0, "identical crop diff_ratio is 0")

  -- Mutate screen, take second shot, and verify diff reports changed box + writes enlarged diff PNG.
  S.keys("C-g")
  S.type("CHANGED!")
  S.shot(TMP .. "/b.png")
  local d = S.diff(TMP .. "/a.png", TMP .. "/b.png", { out = TMP .. "/diff.png", zoom = 2 })
  H.eq(d.width, 900, "diff width matches screen")
  H.eq(d.height, 560, "diff height matches screen")
  H.ok(d.diff_pixels > 0, "diff detects changed pixels")
  H.ok(d.diff_ratio > 0 and d.diff_ratio < 1, "diff_ratio in (0, 1)")
  H.ok(d.w > 0 and d.h > 0, "diff bounding box non-empty")
  local diff_bytes = read_all(TMP .. "/diff.png")
  H.eq(diff_bytes:sub(1, 8), "\137PNG\r\n\26\n", "diff output is a valid PNG")

  -- Resize updates dimensions in dump and shot.
  S.resize(720, 420)
  H.ok(S.dump():find("screen 720x420 ", 1, true) ~= nil, "resize updates screen dimensions")
  S.resize(900, 560)
  S.keys("C-x 1")
  modes.disable_minor(H.buf(), "visual-line-mode")
end

-- 3. Smooth scrolling stepped frame-by-frame ends at the exact same scroll position as unanimated scroll.
do
  local lines = {}
  for i = 1, 200 do lines[i] = "row " .. i end
  H.set_text(table.concat(lines, "\n") .. "\n", 0)
  local v = H.view()

  -- Unanimated scroll reference.
  vars.set("smooth_scroll", false)
  v.scroll_line, v.scroll_row_byte, v.scroll_y_px = 0, 0, 0
  v:sync()
  S.wheel(200, 200, -3)
  local want_line, want_rb, want_ypx = v.scroll_line, v.scroll_row_byte, v.scroll_y_px
  H.ok(want_line > 0, "unanimated wheel scrolled down")

  -- Smooth scroll stepped 16 ms at a time under the script-controlled clock.
  vars.set("smooth_scroll", true)
  v.scroll_line, v.scroll_row_byte, v.scroll_y_px = 0, 0, 0
  v:sync()
  S.wheel(200, 200, -3)
  -- Immediately after wheel (before stepping), animation is in progress (not yet at destination).
  H.ok(v.scroll_line < want_line or v.scroll_y_px > 0, "smooth scroll starts mid-way before stepping")
  local steps = 0
  while require("smooth_scroll").active(v) and steps < 200 do
    S.step(16)
    steps = steps + 1
  end
  H.ok(steps > 1 and steps < 200, "smooth scroll ran multiple frame steps: " .. steps)
  H.eq(v.scroll_line, want_line, "frame-stepped smooth scroll ends on same scroll_line as unanimated")
  H.eq(v.scroll_row_byte, want_rb, "frame-stepped smooth scroll ends on same row_byte")
  H.eq(v.scroll_y_px, want_ypx, "frame-stepped smooth scroll ends with y_px=0")
end

S.close()

-- 4. Two identical runs in fresh processes give bit-for-bit identical PNGs and dumps.
do
  local script = TMP .. "/repeat.lua"
  local f = assert(io.open(script, "w"))
  f:write([[
local S = require("screen").open { width = 640, height = 400, font_px = 16 }
S.type("deterministic\nsecond line\nthird line\n")
S.keys("C-x 3")
S.wheel(150, 150, -1)
S.step(16)
S.step(16)
S.shot(os.getenv("CUB_OUT_PNG"))
local df = assert(io.open(os.getenv("CUB_OUT_TXT"), "wb"))
df:write(S.dump { faces = true })
df:close()
]])
  f:close()

  local rc1 = os.execute("CUB_OUT_PNG=" .. TMP .. "/r1.png CUB_OUT_TXT=" .. TMP .. "/r1.txt ./build/cub --batch " .. script)
  local rc2 = os.execute("CUB_OUT_PNG=" .. TMP .. "/r2.png CUB_OUT_TXT=" .. TMP .. "/r2.txt ./build/cub --batch " .. script)
  H.eq(rc1, 0, "first deterministic run succeeded")
  H.eq(rc2, 0, "second deterministic run succeeded")
  H.eq(read_all(TMP .. "/r1.png"), read_all(TMP .. "/r2.png"), "identical runs produce bit-identical PNGs")
  H.eq(read_all(TMP .. "/r1.txt"), read_all(TMP .. "/r2.txt"), "identical runs produce identical dumps")
end

-- 5. Live session over stdin/stdout AND over a private (0600) Unix socket.
do
  local cmd = string.format(
    "printf 'open 600 400 16\\ntype live-stdin\\nshot %s/live_stdin.png\\ndump\\nquit\\n' | ./build/cub --screen > %s/live_stdin.out",
    TMP, TMP)
  H.eq(os.execute(cmd), 0, "live stdin session exited cleanly")
  local out = read_all(TMP .. "/live_stdin.out")
  H.ok(out:find("live-stdin", 1, true) ~= nil, "live stdin dump contains typed text")
  H.eq(read_all(TMP .. "/live_stdin.png"):sub(1, 8), "\137PNG\r\n\26\n", "live stdin shot wrote PNG")

  -- Unix socket live session via python3 client (verifies 0600 permissions + multi-command roundtrip).
  local sock = TMP .. "/cub.sock"
  local py = TMP .. "/sock_client.py"
  local pf = assert(io.open(py, "w"))
  pf:write(string.format([[
import os, socket, stat, subprocess, sys, time
sock_path = %q
p = subprocess.Popen(["./build/cub", "--screen", "--socket", sock_path])
try:
    for _ in range(50):
        if os.path.exists(sock_path):
            break
        time.sleep(0.05)
    mode = stat.S_IMODE(os.stat(sock_path).st_mode)
    assert mode == 0o600, f"expected 0600 socket, got {oct(mode)}"
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.connect(sock_path)
    def send(cmd):
        s.sendall((cmd + "\n").encode())
        hdr = b""
        while not hdr.endswith(b"\n"):
            hdr += s.recv(1)
        status, n = hdr.decode().strip().split()
        n = int(n)
        body = b""
        while len(body) < n + 1:
            body += s.recv(n + 1 - len(body))
        return status, body[:n].decode()
    st, _ = send("open 600 400 16")
    assert st == "OK"
    st, _ = send("type live-socket")
    assert st == "OK"
    st, dump = send("dump")
    assert st == "OK" and "live-socket" in dump, dump
    st, _ = send("quit")
    assert st == "OK"
    s.close()
    assert p.wait(timeout=5) == 0
    assert not os.path.exists(sock_path), "socket unlinked on quit"
finally:
    if p.poll() is None:
        p.kill()
]], sock))
  pf:close()
  H.eq(os.execute("python3 " .. py), 0, "live Unix socket session passed")
end

os.execute("rm -rf " .. TMP)
