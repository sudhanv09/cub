-- Display scale conversion and pixel rounding (pure platform helpers).
local core = require "core"
local C = core.C
local H = dofile("test/lua/helpers.lua")
local eq = H.eq

local function approx(a, b, msg)
  if math.abs(a - b) > 1e-5 then
    error((msg or "mismatch") .. ": got " .. tostring(a) .. ", want " .. tostring(b), 2)
  end
end

-- Wayland fractional-scale-v1 preferred_scale is in 1/120ths.
approx(C.cub_display_scale_from_wayland(120), 1.0, "120 -> 1x")
approx(C.cub_display_scale_from_wayland(150), 1.25, "150 -> 1.25x")
approx(C.cub_display_scale_from_wayland(180), 1.5, "180 -> 1.5x")
approx(C.cub_display_scale_from_wayland(240), 2.0, "240 -> 2x")
approx(C.cub_display_scale_from_wayland(90), 0.75, "90 -> 0.75x")
approx(C.cub_display_scale_from_wayland(0), 1.0, "zero is invalid")
approx(C.cub_display_scale_from_wayland(-180), 1.0, "negative is invalid")
approx(C.cub_display_scale_from_wayland(12000), 4.0, "clamped to 4x")

-- Xft.dpi resource: dpi / 96, the last Xft.dpi line wins.
local function xft(s)
  return C.cub_display_scale_from_xft(s, #s)
end
approx(xft(""), 1.0, "empty resources")
approx(xft("Xft.antialias: 1\n"), 1.0, "no Xft.dpi")
approx(xft("Xft.dpi:\t144\n"), 1.5, "tab separated")
approx(xft("! comment\nXft.dpi: 120\n"), 1.25, "comment then dpi")
approx(xft("Xft.dpi: 192"), 2.0, "no trailing newline")
approx(xft("Xft.dpi: 96.0"), 1.0, "fractional dpi")
approx(xft("Xft.dpi: 144\nXft.dpi: 192\n"), 2.0, "last wins")
approx(xft("Xft.dpi: 72"), 0.75, "below 96")
approx(xft("Xft.dpi: abc"), 1.0, "garbage")
approx(xft("Xft.dpi: -96"), 1.0, "negative")
approx(xft("Xft.dpi: 0"), 1.0, "zero")
approx(xft("Xft.dpi: 144 junk\n"), 1.0, "trailing junk")
approx(xft("Xft.dpi: 144...\n"), 1.0, "trailing dots rejected")
approx(C.cub_display_scale_from_xft(nil, 0), 1.0, "null resources")

-- Lengths round to the nearest physical pixel (at least 1 for a positive length).
eq(C.cub_scale_px(0, 2), 0, "zero stays zero")
eq(C.cub_scale_px(16, 1.0), 16, "1x unchanged")
eq(C.cub_scale_px(16, 1.25), 20, "16 * 1.25")
eq(C.cub_scale_px(16, 1.5), 24, "16 * 1.5")
eq(C.cub_scale_px(16, 2), 32, "16 * 2")
eq(C.cub_scale_px(10, 1.25), 13, "12.5 rounds up")
eq(C.cub_scale_px(3, 1.5), 5, "4.5 rounds up")
eq(C.cub_scale_px(5, 1.1), 6, "5.5 rounds up")
eq(C.cub_scale_px(1, 0.5), 1, "never below 1")
eq(C.cub_scale_px(1, 0.4), 1, "small scale never gives 0")
eq(C.cub_scale_px(-4, 2), 0, "negative length is 0")

-- Coordinates choose the physical pixel containing the pointer.
eq(C.cub_scale_coord(0, 1.5), 0)
eq(C.cub_scale_coord(1, 1.5), 1, "1.5 floors to 1")
eq(C.cub_scale_coord(2, 1.5), 3, "3.0")
eq(C.cub_scale_coord(10, 1.25), 12, "12.5 floors to 12")
eq(C.cub_scale_coord(10, 1.0), 10, "1x unchanged")
eq(C.cub_scale_coord(7, 2), 14)
