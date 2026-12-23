-- Key translation from XKB keysyms and modifiers: US, German, French and Russian
-- layouts compiled with libxkbcommon and translated by C3's pure key_translate.
local core = require "core"
local H = dofile("test/lua/helpers.lua")
local eq = H.eq
local ffi = core.ffi
local C = core.C
local bor, lshift = bit.bor, bit.lshift

ffi.cdef[[
typedef struct xkb_context xkb_context;
typedef struct xkb_keymap xkb_keymap;
typedef struct xkb_state xkb_state;
typedef struct {
  const char *rules;
  const char *model;
  const char *layout;
  const char *variant;
  const char *options;
} xkb_rule_names;
xkb_context* xkb_context_new(int flags);
xkb_keymap* xkb_keymap_new_from_names(xkb_context*, const xkb_rule_names*, int flags);
xkb_state* xkb_state_new(xkb_keymap*);
uint32_t xkb_state_key_get_one_sym(xkb_state*, uint32_t kc);
uint32_t xkb_state_key_get_layout(xkb_state*, uint32_t kc);
uint32_t xkb_state_key_get_level(xkb_state*, uint32_t kc, uint32_t layout);
int xkb_keymap_key_get_syms_by_level(xkb_keymap*, uint32_t kc, uint32_t layout, uint32_t level, const uint32_t** syms);
int xkb_keymap_mod_get_index(xkb_keymap*, const char* name);
uint32_t xkb_state_update_mask(xkb_state*, uint32_t dep, uint32_t latch, uint32_t locked,
                               uint32_t dep_layout, uint32_t latch_layout, uint32_t locked_layout);
]]
local xkb = ffi.load("xkbcommon")
local ctx = xkb.xkb_context_new(0)

local function open_layout(name)
  local names = ffi.new("xkb_rule_names")
  names.layout = name
  local km = xkb.xkb_keymap_new_from_names(ctx, names, 0)
  assert(km ~= nil, "layout " .. name)
  local L = {
    km = km, st = xkb.xkb_state_new(km),
    shift = tonumber(xkb.xkb_keymap_mod_get_index(km, "Shift")),
    ctrl = tonumber(xkb.xkb_keymap_mod_get_index(km, "Control")),
    alt = tonumber(xkb.xkb_keymap_mod_get_index(km, "Mod1")),
    altgr = tonumber(xkb.xkb_keymap_mod_get_index(km, "Mod5")),
    latin = {}, latin_group = nil,
  }
  for g = 0, 3 do
    local latin = false
    for kc = 8, 255 do
      local s = level_sym(L, kc, g, 0)
      if s >= 0x61 and s <= 0x7a then latin = true break end
    end
    L.latin[g] = latin
    if latin and not L.latin_group then L.latin_group = g end
  end
  return L
end

function level_sym(L, kc, g, level)
  local p = ffi.new("const uint32_t*[1]")
  local n = xkb.xkb_keymap_key_get_syms_by_level(L.km, kc, g, level, p)
  if tonumber(n) == 1 then return tonumber(p[0][0]) end
  return 0
end

local function find_kc(L, sym, group, level)
  for kc = 8, 255 do
    if level_sym(L, kc, group or 0, level or 0) == sym then return kc end
  end
end

local function find_level_kc(L, sym, group)
  for level = 0, 3 do
    local kc = find_kc(L, sym, group, level)
    if kc then return kc, level end
  end
end

local function translate(L, kc, opts)
  opts = opts or {}
  local dep, mods = 0, 0
  if opts.shift then dep = bor(dep, lshift(1, L.shift)); mods = bor(mods, core.MOD.SHIFT) end
  if opts.ctrl then dep = bor(dep, lshift(1, L.ctrl)); mods = bor(mods, core.MOD.CTRL) end
  if opts.alt then dep = bor(dep, lshift(1, L.alt)); mods = bor(mods, core.MOD.ALT) end
  if opts.altgr then dep = bor(dep, lshift(1, L.altgr)) end
  local group = opts.group or 0
  xkb.xkb_state_update_mask(L.st, dep, 0, 0, 0, 0, group)
  local g = tonumber(xkb.xkb_state_key_get_layout(L.st, kc))
  local sym = tonumber(xkb.xkb_state_key_get_one_sym(L.st, kc))
  local base = level_sym(L, kc, g, 0)
  local latin = 0
  if (opts.ctrl or opts.alt) and not L.latin[g] and L.latin_group and L.latin_group ~= g then
    local level = tonumber(xkb.xkb_state_key_get_level(L.st, kc, g))
    latin = level_sym(L, kc, L.latin_group, level)
  end
  local res = ffi.new("CubKeyResult")
  local n = C.cub_key_translate(sym, base, latin, mods, opts.composed or 0, res)
  return {
    n = n, key = ffi.string(res.key, res.key_len), key_len = res.key_len,
    text = ffi.string(res.text, res.text_len), text_len = res.text_len,
    mods = res.mods, emit_key = res.emit_key, sym = sym, latin = latin,
  }
end

local us = open_layout("us")
local de = open_layout("de")
local fr = open_layout("fr")
local ru = open_layout("us,ru")
local ra = open_layout("ru,us")

local k7 = find_kc(us, 0x37)
local k1 = find_kc(us, 0x31)
local kc = find_kc(us, 0x63)
local kq = find_kc(us, 0x71)

-- US: shifted symbols become the key name with Shift removed, as before.
local r = translate(us, find_kc(us, 0x2c), { shift = true, alt = true })
eq(r.n, 1); eq(r.key, "<"); eq(r.mods, core.MOD.ALT); eq(r.text, "", "chord has no text")
eq(r.emit_key, 1)
r = translate(us, find_kc(us, 0x2e), { shift = true, alt = true })
eq(r.key, ">"); eq(r.mods, core.MOD.ALT)
r = translate(us, k7, { shift = true, ctrl = true })
eq(r.key, "&"); eq(r.mods, core.MOD.CTRL); eq(r.text, "")
r = translate(us, kc, { shift = true, ctrl = true })
eq(r.key, "c", "letters stay lowercase"); eq(r.mods, core.MOD.CTRL + core.MOD.SHIFT)
r = translate(us, kc, { shift = true })
eq(r.key, "c"); eq(r.mods, core.MOD.SHIFT); eq(r.text, "C", "shifted letter produces uppercase text")
r = translate(us, kc, {})
eq(r.key, "c"); eq(r.mods, 0); eq(r.text, "c")
r = translate(us, kc, { ctrl = true })
eq(r.key, "c"); eq(r.mods, core.MOD.CTRL); eq(r.text, "", "no text under Ctrl")
r = translate(us, find_kc(us, 0x2f), { shift = true, ctrl = true })
eq(r.key, "?"); eq(r.mods, core.MOD.CTRL)
r = translate(us, find_kc(us, 0x2d), { shift = true, ctrl = true })
eq(r.key, "_"); eq(r.mods, core.MOD.CTRL)

-- The full US shift table: Ctrl+Shift+key yields the shifted symbol name.
local US_SHIFT = {
  [0x31] = "!", [0x32] = "@", [0x33] = "#", [0x34] = "$", [0x35] = "%",
  [0x36] = "^", [0x37] = "&", [0x38] = "*", [0x39] = "(", [0x30] = ")",
  [0x2d] = "_", [0x3d] = "+", [0x5b] = "{", [0x5d] = "}", [0x5c] = "|",
  [0x3b] = ":", [0x27] = '"', [0x2f] = "?", [0x60] = "~", [0x2c] = "<", [0x2e] = ">",
}
for base, shifted in pairs(US_SHIFT) do
  r = translate(us, find_kc(us, base), { shift = true, ctrl = true })
  eq(r.key, shifted, "US Ctrl+Shift+" .. string.char(base))
  eq(r.mods, core.MOD.CTRL, "Shift cleared for " .. shifted)
end

-- Named keys, Space, Return and Shift+Tab.
r = translate(us, find_kc(us, 0xff0d), {})
eq(r.key, "enter"); eq(r.text, ""); eq(r.emit_key, 1)
r = translate(us, find_kc(us, 0xff09), { shift = true })
eq(r.key, "tab"); eq(r.mods, core.MOD.SHIFT); eq(r.text, "")
r = translate(us, find_kc(us, 0x20), {})
eq(r.key, "space"); eq(r.text, " ")

-- German: C-/ is Shift+7, AltGr produces symbols and text, < is unshifted.
r = translate(de, k7, { shift = true, ctrl = true })
eq(r.key, "/"); eq(r.mods, core.MOD.CTRL); eq(r.text, "")
r = translate(de, k7, { altgr = true })
eq(r.sym, 0x7b, "AltGr+7 is {"); eq(r.key, "{"); eq(r.mods, 0); eq(r.text, "{")
r = translate(de, find_kc(us, 0x38), { altgr = true })
eq(r.key, "["); eq(r.text, "[")
r = translate(de, find_kc(us, 0x38), { shift = true })
eq(r.key, "("); eq(r.mods, 0); eq(r.text, "(")
r = translate(de, find_kc(de, 0x3c), { alt = true })
eq(r.key, "<"); eq(r.mods, core.MOD.ALT)
r = translate(de, find_kc(de, 0x3c), {})
eq(r.key, "<"); eq(r.text, "<")
local oe = find_kc(de, 0xf6)
r = translate(de, oe, {})
eq(r.key_len, 0, "ö has no key name"); eq(r.emit_key, 0); eq(r.text, "\195\182")
r = translate(de, find_kc(us, 0x65), { altgr = true })
eq(r.key_len, 0, "€ is text only"); eq(r.text, "\226\130\172")
eq(r.emit_key, 0)

-- French: C-/ is Shift+:, ( is unshifted, M-< is shifted, é is text.
local k_slash = find_kc(fr, 0x2f, 0, 1)
r = translate(fr, k_slash, { shift = true, ctrl = true })
eq(r.key, "/"); eq(r.mods, core.MOD.CTRL); eq(r.text, "")
local k_lparen = find_kc(fr, 0x28, 0, 0)
r = translate(fr, k_lparen, {})
eq(r.key, "("); eq(r.mods, 0); eq(r.text, "(")
local k_lt = find_kc(fr, 0x3c, 0, 0)
eq(k_lt ~= nil, true, "French < exists")
r = translate(fr, k_lt, { alt = true })
eq(r.key, "<"); eq(r.mods, core.MOD.ALT)
r = translate(fr, k1, { shift = true, ctrl = true })
eq(r.key, "1", "French Shift+1 is 1"); eq(r.mods, core.MOD.CTRL)
r = translate(fr, k1, { ctrl = true })
eq(r.key, "&", "French unshifted 1 key is &")
r = translate(fr, find_kc(fr, 0xe9, 0, 0), {})
eq(r.key_len, 0); eq(r.text, "\195\169"); eq(r.emit_key, 0)

-- Russian (us,ru): plain typing is Cyrillic text; Control/Meta chords use Latin keys.
r = translate(ru, kc, { group = 1 })
eq(r.key_len, 0, "plain Cyrillic has no key name"); eq(r.emit_key, 0); eq(r.text, "\209\129", "с")
r = translate(ru, kc, { group = 1, shift = true })
eq(r.key_len, 0); eq(r.text, "\208\161", "С")
r = translate(ru, kc, { group = 1, ctrl = true })
eq(r.key, "c", "C-с falls back to the Latin c"); eq(r.mods, core.MOD.CTRL); eq(r.text, "")
r = translate(ru, kc, { group = 1, ctrl = true, shift = true })
eq(r.key, "c"); eq(r.mods, core.MOD.CTRL + core.MOD.SHIFT)
r = translate(ru, kc, { group = 1, alt = true })
eq(r.key, "c"); eq(r.mods, core.MOD.ALT)
r = translate(ru, k7, { group = 1, ctrl = true, shift = true })
eq(r.key, "&", "Ctrl+Shift+7 on Russian uses the Latin &")
eq(r.mods, core.MOD.CTRL)
r = translate(ru, k7, { group = 1, ctrl = true })
eq(r.key, "7"); eq(r.mods, core.MOD.CTRL)
r = translate(ru, kc, { group = 0, ctrl = true })
eq(r.key, "c", "US group still works")

-- Russian first (ru,us): group 1 is Latin and needs no fallback; group 0 does.
r = translate(ra, kc, { group = 0, ctrl = true })
eq(r.key, "c"); eq(r.mods, core.MOD.CTRL)
r = translate(ra, kc, { group = 1, ctrl = true })
eq(r.key, "c"); eq(r.mods, core.MOD.CTRL)
r = translate(ra, kc, { group = 1 })
eq(r.text, "c")

-- Dead keys and Compose.
local res = ffi.new("CubKeyResult")
eq(C.cub_key_translate(0xfe51, 0, 0, 0, 0, res), 0, "dead key alone produces nothing")
eq(C.cub_key_translate(0xfe51, 0, 0, 0, 0xe9, res), 1, "dead key + compose produces text")
eq(ffi.string(res.text, res.text_len), "\195\169")
eq(res.key_len, 0)
r = translate(us, find_kc(us, 0x65), { composed = 0xe9 })
eq(r.emit_key, 0, "composed sequence emits no KEY event"); eq(r.key_len, 0)
eq(r.text, "\195\169", "composed text replaces the plain letter")
r = translate(us, find_kc(us, 0x65), { composed = 0x20 })
eq(r.emit_key, 0); eq(r.key_len, 0); eq(r.text, " ", "composed space")

-- Direct keysym translation: AltGr symbol, non-ASCII, modifier keysyms.
eq(C.cub_key_translate(0x40, 0x40, 0, 0, 0, res), 1)
eq(ffi.string(res.key, res.key_len), "@"); eq(ffi.string(res.text, res.text_len), "@"); eq(res.mods, 0)
eq(C.cub_key_translate(0xe9, 0xe9, 0, 0, 0, res), 1)
eq(res.key_len, 0); eq(res.emit_key, 0); eq(ffi.string(res.text, res.text_len), "\195\169")
eq(C.cub_key_translate(0xffe1, 0xffe1, 0, 0, 0, res), 0, "Shift_L is not a key event")
eq(C.cub_key_translate(0xffe3, 0xffe3, 0, 0, 0, res), 0, "Control_L is not a key event")
eq(C.cub_key_translate(0, 0, 0, 0, 0, res), 0, "NoSymbol")
local ru_sym = 0x6d3
eq(C.cub_key_translate(ru_sym, ru_sym, 0, 0, 0, res), 1)
eq(ffi.string(res.text, res.text_len), "\209\129", "Cyrillic keysym maps to UTF-8")
eq(res.emit_key, 0)

-- Numpad navigation keys (NumLock off) map to their standard named keys.
for _, pair in ipairs({
  { 0xff89, "tab" }, { 0xff95, "home" }, { 0xff96, "left" }, { 0xff97, "up" },
  { 0xff98, "right" }, { 0xff99, "down" }, { 0xff9a, "pageup" },
  { 0xff9b, "pagedown" }, { 0xff9c, "end" }, { 0xff9e, "insert" }, { 0xff9f, "delete" },
}) do
  eq(C.cub_key_translate(pair[1], pair[1], 0, 0, 0, res), 1, pair[2])
  eq(ffi.string(res.key, res.key_len), pair[2])
  eq(res.text_len, 0)
end
