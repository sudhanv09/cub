-- org_todo_compare.lua: compare org_todo commands and date input with Emacs Org 9.7.
-- Run from the repo root:  ./build/cub --batch scripts/org_todo_compare.lua
-- Environment: COUNT (default 500), DATES (default 200), SEED (default 1).
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local buffer = require "buffer"
local view = require "view"
local modes = require "modes"
local org_date = require "org_date"

local COUNT = tonumber(os.getenv("COUNT") or "500")
local DATES = tonumber(os.getenv("DATES") or "200")
local SEED = tonumber(os.getenv("SEED") or "1")
local ORACLE = os.getenv("ORACLE") or "scripts/org_todo_oracle.el"
local DATE_ORACLE = os.getenv("DATE_ORACLE") or "scripts/org_todo_oracle_dates.el"

local seed = SEED
local function rnd(m)
  seed = seed * 48271 % 2147483647 -- stays exact in a double; seed must not be 0
  return seed % m
end

local function q(s) return string.format("%q", s) end

-- Both sides work at the same moment, in UTC.
local NOW = os.time()
local real_date = os.date
os.date = function(fmt, t)
  if fmt == "*t" then fmt = "!*t" end
  return real_date(fmt, t or NOW)
end

local buf = H.buf()
buf.name = "cmp.org"
modes.set_major(buf, "org-mode")

local TITLES = { "A", "Task", "Write paper", "WAIT next", "é 日本", "" }
local TAGS = { "", "a", "a:b", "x:y:z", "é:日本" }
local DATES_POOL = { "2027-01-05", "2027-02-28", "2028-02-29", "2027-12-31",
  "2026-12-25", "2027-06-15", "2027-01-05 14:30", "2026-03-08" }

local TODAY = os.date("*t")
local REPEATERS = { "+1d", "+3d", "+1w", "+2w", "+1m", "+1y", "++1d", "++2w", "++1m", "++5m", "++1y",
  ".+1d", ".+2w", ".+1m", ".+1y", "+1w -3d", "++1w --2d", ".+2d/4d", "+0d", "+1h", "++7h", ".+5h" }

-- An active timestamp up to 200 days from now, mostly with a repeater.
local function random_stamp()
  local d = org_date.add_days(TODAY, rnd(400) - 200)
  if rnd(5) == 0 then d = { year = 2024 + rnd(3), month = 1 + 2 * rnd(4), day = 31 } end
  local s = org_date.format_iso(d) .. " " .. org_date.day_name(d.year, d.month, d.day)
  local rep = rnd(4) > 0 and REPEATERS[rnd(#REPEATERS) + 1] or nil
  local hours = rep and rep:find("h", 1, true)
  if hours or rnd(3) == 0 then
    s = s .. string.format(" %02d:%02d", rnd(24), rnd(60))
    -- Emacs writes a broken end time when ".+5h" moves a range by minutes.
    if rnd(3) == 0 and rep ~= ".+5h" then s = s .. string.format("-%02d:%02d", rnd(24), rnd(60)) end
  end
  return "<" .. s .. (rep and " " .. rep or "") .. ">"
end

local function repeat_doc()
  local head = "** " .. (rnd(4) == 0 and "" or "TODO ") .. "Task"
  -- Emacs aligns the tags before it drops "--2d", so they end up in the wrong column.
  if rnd(4) == 0 then head = head .. " " .. random_stamp():gsub(" %-%-2d", "") end
  if rnd(3) == 0 then head = head .. "  :x:" end
  local parts = { "* P [0/2]\n", head, "\n" }
  local plan = {}
  if rnd(3) > 0 then plan[#plan + 1] = "SCHEDULED: " .. random_stamp() end
  if rnd(3) == 0 then plan[#plan + 1] = "DEADLINE: " .. random_stamp() end
  if rnd(4) == 0 then plan[#plan + 1] = "CLOSED: [2026-01-02 Fri 10:00]" end
  if rnd(2) == 0 then plan[1], plan[#plan] = plan[#plan], plan[1] end
  if #plan > 0 then parts[#parts + 1] = (rnd(4) == 0 and "  " or "") .. table.concat(plan, " ") .. "\n" end
  if rnd(5) == 0 then parts[#parts + 1] = ":PROPERTIES:\n:WHEN: " .. random_stamp() .. "\n:END:\n" end
  if rnd(4) == 0 then parts[#parts + 1] = "Meet " .. random_stamp() .. " and *" .. random_stamp() .. "*\n" end
  if rnd(4) == 0 then parts[#parts + 1] = "- item " .. random_stamp() .. "\n" end
  if rnd(4) == 0 then parts[#parts + 1] = "\n| a | " .. random_stamp() .. " |\n" end
  if rnd(4) == 0 then parts[#parts + 1] = "\n# " .. random_stamp() .. "\n" end
  if rnd(4) == 0 then parts[#parts + 1] = "\n#+begin_src c\n" .. random_stamp() .. "\n#+end_src\n" end
  if rnd(4) == 0 then parts[#parts + 1] = "\n=" .. random_stamp() .. "= text\n" end
  parts[#parts + 1] = "** DONE Other " .. random_stamp() .. "\n"
  return table.concat(parts)
end

local function make_doc()
  local parts = {}
  local n = 2 + rnd(4)
  for i = 1, n do
    local level = 1
    if i > 1 and rnd(2) == 0 then level = 2 end
    if peer and false then end
    local h = string.rep("*", level) .. " "
    local state = (rnd(4) == 0) and "TODO " or (rnd(5) == 0 and "DONE " or "")
    local prio = (rnd(4) == 0) and ("[#" .. string.char(65 + rnd(3)) .. "] ") or ""
    local title = TITLES[rnd(#TITLES) + 1]
    local tags = TAGS[rnd(#TAGS) + 1]
    local tagstr = ""
    if tags ~= "" then
      if rnd(2) == 0 then tagstr = " :" .. tags .. ":"
      else tagstr = string.rep(" ", 20 + rnd(40)) .. ":" .. tags .. ":" end
    end
    local cookie = ""
    if rnd(3) == 0 then
      if rnd(2) == 0 then cookie = " [0/" .. (1 + rnd(3)) .. "]"
      else cookie = " [0%]" end
    end
    parts[#parts + 1] = h .. state .. prio .. title .. cookie .. tagstr .. "\n"
    local plan = rnd(4)
    if plan == 0 then
      local ds = DATES_POOL[rnd(6) + 1]
      local dd = org_date.parse(ds, { year = 2026, month = 1, day = 1 })
      parts[#parts + 1] = "SCHEDULED: <" .. ds .. " " ..
        org_date.day_name(dd.year, dd.month, dd.day) .. ">\n"
    end
    if rnd(3) == 0 then parts[#parts + 1] = "body text\n" end
  end
  local text = table.concat(parts)
  if rnd(5) == 0 then text = text:gsub("\n$", "") end
  return text
end

local function heading_lines(text)
  local out = {}
  local ln = 1
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    if line:match("^%*+ ") then out[#out + 1] = ln end
    ln = ln + 1
  end
  return out
end

-- Words of the document's own, in one or two lines, in place of TODO and DONE.
local OWN = {
  { { "TODO NEXT | DONE" }, { "TODO", "NEXT" }, { "DONE" } },
  { { "ASK WAIT FIN" }, { "ASK", "WAIT" }, { "FIN" } },
  { { "TODO | DONE GONE" }, { "TODO" }, { "DONE", "GONE" } },
  { { "TODO | DONE", "BUG KNOWN | SOLVED" }, { "TODO", "BUG", "KNOWN" }, { "DONE", "SOLVED" } },
  { { "OPEN |" }, { "OPEN" }, {} },
}
local function own_states(c)
  local own = OWN[rnd(#OWN) + 1]
  local open, done = own[2], own[3]
  c.text = c.text:gsub("TODO ", function() return open[rnd(#open) + 1] .. " " end)
    :gsub("DONE ", function() return done[1] and done[rnd(#done) + 1] .. " " or "" end)
  for _, line in ipairs(own[1]) do
    c.text = "#+TODO: " .. line .. "\n" .. c.text
    c.line = c.line + 1
  end
  if #own[1] == 2 then -- in the order written above
    c.text = c.text:gsub("^([^\n]*\n)([^\n]*\n)", "%2%1")
  end
  if c.op == "todo" and rnd(2) == 0 then
    c.op = "state"
    local all = {}
    for _, w in ipairs(open) do all[#all + 1] = w end
    for _, w in ipairs(done) do all[#all + 1] = w end
    c.arg = all[rnd(#all + 1) + 1] or ""
  end
  return c
end

local OPS = { "todo", "priority", "tags", "schedule", "deadline" }
local make_plain_case
local function make_case()
  local c = make_plain_case()
  return rnd(3) == 0 and own_states(c) or c
end

function make_plain_case()
  local text, heads, info
  if rnd(2) == 0 then return { text = repeat_doc(), op = "todo", line = 2, arg = "" } end
  -- Ensure at least one heading and, sometimes, a parent with a cookie and children.
  if rnd(2) == 0 then
    local ck = rnd(2) == 0 and "[0/2]" or "[0%]"
    text = "* P " .. ck .. "\n** " .. (rnd(2) == 0 and "TODO " or "") .. "A\n** DONE B\n"
    if rnd(2) == 0 then text = text .. "- [ ] x\n" end
    if rnd(3) == 0 then text = text .. "SCHEDULED: <2027-01-05 Tue>\n" end
  else
    text = make_doc()
  end
  heads = heading_lines(text)
  local line = heads[rnd(#heads) + 1]
  local op = OPS[rnd(#OPS) + 1]
  local arg
  if op == "priority" then
    arg = rnd(4) == 0 and "remove" or string.char(65 + rnd(3))
  elseif op == "tags" then
    arg = TAGS[rnd(#TAGS) + 1]
  elseif op == "schedule" or op == "deadline" then
    arg = DATES_POOL[rnd(#DATES_POOL) + 1]
    if rnd(4) == 0 then arg = ({ "+3d", "+2w", "+1m" })[rnd(3) + 1] end
  else
    arg = ""
  end
  return { text = text, op = op, line = line, arg = arg }
end

local function cub_apply(c)
  H.set_text(c.text, 0)
  local ls = buf:line_to_byte(c.line - 1)
  view.current():set_point(ls)
  if c.op == "todo" then
    H.keys("C-c C-t")
  elseif c.op == "state" then
    H.keys("C-u C-c C-t")
    H.keys(c.arg == "" and "space" or c.arg:sub(1, 1):lower())
  elseif c.op == "priority" then
    H.keys("C-c ,")
    if c.arg == "remove" then H.type(" ") else H.type(c.arg) end
  elseif c.op == "tags" then
    H.keys("C-c C-q C-a C-k")
    H.type(c.arg)
    H.keys("enter")
  elseif c.op == "schedule" then
    H.keys("C-c C-s C-a C-k")
    H.type(c.arg)
    H.keys("enter")
  else
    H.keys("C-c C-d C-a C-k")
    H.type(c.arg)
    H.keys("enter")
  end
  return buf:text()
end

local tmp = os.tmpname()
os.remove(tmp)
os.execute("mkdir -p '" .. tmp .. "'")

-- 1. Random editing operations.
local cases = {}
for i = 1, COUNT do cases[i] = make_case() end
local mf = assert(io.open(tmp .. "/manifest.tsv", "w"))
for i, c in ipairs(cases) do
  local path = string.format("%s/c_%05d.org", tmp, i)
  local f = assert(io.open(path, "wb"))
  f:write(c.text); f:close()
  c.path = path
  mf:write(path, "\t", c.op, "\t", c.line, "\t", c.arg, "\n")
end
mf:close()
local out = tmp .. "/ora_out.txt"
local cmd = string.format("NOW=%d TZ=UTC emacs --batch -Q -l '%s' -- '%s' '%s' >/dev/null 2>'%s/err.txt'",
  NOW, ORACLE, tmp .. "/manifest.tsv", out, tmp)
os.execute(cmd)
local mismatches = {}
for i, c in ipairs(cases) do
  local em = io.open(c.path, "rb")
  local etext = em and em:read("*a") or nil
  if em then em:close() end
  local ctext = cub_apply(c)
  if etext ~= ctext then
    mismatches[#mismatches + 1] = { c = c, e = etext, o = ctext }
  end
end
if #mismatches > 0 then
  for i = 1, math.min(5, #mismatches) do
    local m = mismatches[i]
    print(string.format("MISMATCH %d op=%s line=%d arg=%s\n  initial=%s\n  emacs=%s\n  cub=%s",
      i, m.c.op, m.c.line, m.c.arg, q(m.c.text), q(m.e or ""), q(m.o or "")))
  end
  error(string.format("%d/%d operations differ from Emacs", #mismatches, COUNT))
end
print(string.format("random operations: %d/%d byte-identical with Emacs", COUNT, COUNT))

-- 2. Date input.
local MONTHS = { "jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec" }
local WDAYS = { "mon", "tue", "wed", "thu", "fri", "sat", "sun" }
local inputs = {}
for i = 1, DATES do
  local k = rnd(7)
  local s
  if k == 0 then
    s = string.format("%04d-%02d-%02d", 2026 + rnd(4), 1 + rnd(12), 1 + rnd(28))
  elseif k == 1 then
    s = tostring(1 + rnd(28))
  elseif k == 2 then
    s = MONTHS[rnd(12) + 1] .. " " .. (1 + rnd(28))
  elseif k == 3 then
    s = WDAYS[rnd(7) + 1]
  elseif k == 4 then
    s = ({ "+", "-" })[rnd(2) + 1] .. (1 + rnd(30)) ..
      ({ "d", "w", "m" })[rnd(3) + 1]
  elseif k == 5 then
    s = string.format("%04d-%02d-%02d %02d:%02d", 2026 + rnd(4), 1 + rnd(12), 1 + rnd(28),
      rnd(24), rnd(60))
  else
    s = string.format("%02d:%02d", rnd(24), rnd(60))
  end
  if k >= 5 and rnd(2) == 0 then
    s = s .. (rnd(2) == 0 and string.format("-%02d:%02d", rnd(24), rnd(60)) or "+" .. rnd(3) .. (rnd(2) == 0 and ":30" or ""))
  end
  if s:find("+", 6, true) and tonumber(s:match("(%d%d):%d%d%+")) > 20 then s = s:gsub("%d%d(:%d%d%+)", "10%1") end
  inputs[i] = s
end
local inf = assert(io.open(tmp .. "/dates.txt", "w"))
for _, s in ipairs(inputs) do inf:write(s, "\n") end
inf:close()
os.execute(string.format("TZ=UTC emacs --batch -Q -l '%s' -- '%s' '%s' >/dev/null 2>'%s/derr.txt'",
  DATE_ORACLE, tmp .. "/dates.txt", tmp .. "/dates_out.txt", tmp))
local dout = {}
for line in io.lines(tmp .. "/dates_out.txt") do
  local inp, dt, tm = line:match("^(.-)\t(%S+)\t(%S+)$")
  if inp then dout[inp] = { dt, tm } end
end
local now = os.date("!*t")
local bad = 0
for _, s in ipairs(inputs) do
  local r, why = org_date.parse(s, now)
  local e = dout[s]
  local want_dt, want_tm = e and e[1], e and e[2]
  local got_dt = r and org_date.format_iso(r) or ("ERR:" .. tostring(why))
  local got_tm = r and r.time or ""
  local has_time = s:match("%d:%d%d") ~= nil
  if not r or got_dt ~= want_dt or (has_time and got_tm ~= want_tm) then
    bad = bad + 1
    if bad <= 5 then
      print(string.format("DATE MISMATCH %q: emacs=%s %s cub=%s %s", s,
        tostring(want_dt), tostring(want_tm), got_dt, got_tm))
    end
  end
end
if bad > 0 then error(string.format("%d/%d date inputs differ from Emacs", bad, DATES)) end
print(string.format("date inputs: %d/%d match Emacs org-read-date", DATES, DATES))

-- 3. S-arrows on a timestamp.
local shifts, sf = {}, assert(io.open(tmp .. "/shifts.txt", "w"))
for i = 1, DATES * 5 do
  local d = org_date.from_day_number(20000 + rnd(1500))
  if rnd(4) == 0 then d = { year = 2025 + rnd(4), month = 1 + 2 * rnd(4), day = 31 } end
  local s = org_date.format_iso(d) .. " " .. org_date.day_name(d.year, d.month, d.day)
  local parts = #s
  if rnd(2) == 0 then
    s = s .. string.format(" %02d:%02d", rnd(24), rnd(60))
    parts = #s
    if rnd(2) == 0 then
      s = s .. string.format("-%02d:%02d", rnd(24), rnd(60))
      parts = #s - 2 -- Emacs changes the end's minutes one by one, cub in steps of five as elsewhere
    end
  end
  if rnd(3) == 0 then s = s .. ({ " +1w", " ++2d -3d", " .+1m" })[rnd(3) + 1] end
  s = rnd(4) == 0 and "[" .. s .. "]" or "<" .. s .. ">"
  -- In Emacs the bracket and the repeater have changes of their own.
  local c = { column = 1 + rnd(parts), key = ({ "left", "right", "up", "down" })[rnd(4) + 1], stamp = s }
  shifts[i] = c
  sf:write(c.column, "\t", c.key, "\t", c.stamp, "\n")
end
sf:close()
os.execute(string.format("TZ=UTC emacs --batch -Q -l scripts/org_shift_oracle.el -- '%s/shifts.txt' '%s/shifts_out.txt' >/dev/null 2>&1", tmp, tmp))
local at, wrong = 0, 0
for want in io.lines(tmp .. "/shifts_out.txt") do
  at = at + 1
  local c = shifts[at]
  H.set_text(c.stamp, 0)
  view.current():set_point(c.column)
  H.keys("S-" .. c.key)
  if buf:text() ~= want then
    wrong = wrong + 1
    if wrong <= 8 then print(string.format("SHIFT %s at %d of %s: emacs=%s cub=%s", c.key, c.column, c.stamp, want, buf:text())) end
  end
end
if wrong > 0 or at ~= #shifts then error(string.format("%d of %d date changes differ from Emacs", wrong, at)) end
print(string.format("date changes: %d/%d match Emacs", at, at))

os.execute("rm -rf '" .. tmp .. "'")
