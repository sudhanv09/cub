-- Runtime/platform ABI checks. Runs headless: `cub --batch test/lua/test_runtime.lua`.
local ffi = require "ffi"

ffi.cdef [[
typedef struct {
  int kind;
  unsigned int mods;
  int key_len;
  int text_len;
  char key[16];
  char text[16];
  int x;
  int y;
  int button;
  float dx;
  float dy;
  int reserved;
  double time_ms;
} CubEvent;
double  cub_sys_now_ms(void);
void    cub_sys_quit(void);
void    cub_sys_set_timer(double ms);
int     cub_sys_set_title(const char* text, int64_t len);
int     cub_sys_headless(void);
int     cub_clip_set(const char* text, int64_t len);
int64_t cub_clip_get(char* out, int64_t cap);
]]
local C = ffi.C

assert(ffi.sizeof("CubEvent") == 80, "CubEvent layout drifted: " .. ffi.sizeof("CubEvent"))
assert(type(cub_args) == "table", "cub_args missing")
assert(C.cub_sys_headless() == 1, "batch mode must be headless")

-- Clipboard: round trip, then a too-small buffer reports the full length and
-- leaves the buffer untouched.
local text = "héllo\nclip \xE2\x9C\x93"
assert(C.cub_clip_set(text, #text) == 0)
local n = tonumber(C.cub_clip_get(nil, 0))
assert(n == #text, "size query returned " .. n)
local buf = ffi.new("char[?]", #text)
assert(tonumber(C.cub_clip_get(buf, #text)) == #text)
assert(ffi.string(buf, #text) == text)
local small = ffi.new("char[4]")
ffi.fill(small, 4, 0x41)
assert(tonumber(C.cub_clip_get(small, 4)) == #text)
assert(ffi.string(small, 4) == "AAAA", "too-small buffer must not be written")
assert(C.cub_clip_set("", 0) == 0)
assert(tonumber(C.cub_clip_get(nil, 0)) == 0)
assert(C.cub_clip_set(nil, -1) < 0, "negative length must be rejected")

-- Clock is monotonic and moves.
local t0 = C.cub_sys_now_ms()
local spin = 0
while C.cub_sys_now_ms() <= t0 do spin = spin + 1; assert(spin < 1e8, "clock stuck") end
assert(C.cub_sys_now_ms() > t0)

-- Timer and title are accepted headless.
C.cub_sys_set_timer(50)
C.cub_sys_set_timer(0)
assert(C.cub_sys_set_title("cub test", 8) == 0)

-- main.lua loaded and cub_dispatch works with a real CubEvent.
assert(type(cub_dispatch) == "function", "require 'main' must define cub_dispatch")
local ev = ffi.new("CubEvent")
ev.kind = 1
ev.key_len = 1
ev.key[0] = string.byte("x")
cub_dispatch(ev)
assert(last_event_kind == 1 and last_event_key == "x")
