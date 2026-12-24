-- org_agenda_compare.lua: compare which heading the agenda shows on which day with Emacs Org 9.7.
-- Run from the repo root:  ./build/cub --batch scripts/org_agenda_compare.lua
-- Environment: COUNT documents (default 100), DAYS (default 45), SEED (default 1, not 0).
local doc = require "doc"
local org_agenda = require "org_agenda"
local org_date = require "org_date"

local COUNT = tonumber(os.getenv("COUNT") or "100")
local DAYS = tonumber(os.getenv("DAYS") or "45")
local seed = tonumber(os.getenv("SEED") or "1")
local function rnd(m)
  seed = seed * 48271 % 2147483647
  return seed % m
end

local TODAY = org_date.day_number { year = 2026, month = 12, day = 24 }
local FIRST = TODAY - 10

local REPEATERS = { "+1d", "+3d", "+1w", "+2w", "+1m", "+5m", "+1y", "++1w", ".+2d", ".+1m", "+0d" }

local function stamp(warn)
  local d = org_date.from_day_number(TODAY + rnd(90) - 45)
  if rnd(6) == 0 then d = { year = 2025 + rnd(2), month = 1 + 2 * rnd(4), day = 31 } end
  local s = org_date.format_iso(d) .. " " .. org_date.day_name(d.year, d.month, d.day)
  if rnd(3) == 0 then
    s = s .. string.format(" %02d:%02d", rnd(12), rnd(60))
    if rnd(3) == 0 then s = s .. string.format("-%02d:%02d", 12 + rnd(12), rnd(60)) end
  end
  if rnd(3) == 0 then s = s .. " " .. REPEATERS[rnd(#REPEATERS) + 1] end
  if warn and rnd(4) == 0 then s = s .. ({ " -3d", " -2w", " -0d", " -1m", " --2d" })[rnd(5) + 1] end
  return "<" .. s .. ">"
end

local function range()
  local first = TODAY + rnd(60) - 30
  local function at(n)
    local d = org_date.from_day_number(n)
    return "<" .. org_date.format_iso(d) .. " " .. org_date.day_name(d.year, d.month, d.day) .. ">"
  end
  return at(first) .. "--" .. at(first + 1 + rnd(5))
end

local function document()
  local parts = {}
  if rnd(4) == 0 then parts[1] = "Before <2026-12-24 Thu> any heading\n" end
  if rnd(3) == 0 then parts[#parts + 1] = "#+filetags: :file:é:\n" end
  for _ = 1, 3 + rnd(8) do
    local head = string.rep("*", 1 + rnd(3)) .. " " .. ({ "", "", "TODO ", "TODO ", "DONE " })[rnd(5) + 1]
    if rnd(12) == 0 then head = head .. "COMMENT " end
    head = head .. "Heading"
    if rnd(5) == 0 then head = head .. " " .. stamp() end
    if rnd(10) == 0 then head = head .. " :ARCHIVE:" elseif rnd(3) == 0 then head = head .. ({ " :é:", " :a:b:", " :b:" })[rnd(3) + 1] end
    parts[#parts + 1] = head .. "\n"
    local plan = {}
    if rnd(3) == 0 then plan[#plan + 1] = "SCHEDULED: " .. stamp(true) end
    if rnd(3) == 0 then plan[#plan + 1] = "DEADLINE: " .. stamp(true) end
    if #plan > 0 then parts[#parts + 1] = table.concat(plan, " ") .. "\n" end
    if rnd(6) == 0 then parts[#parts + 1] = ":PROPERTIES:\n:WHEN: " .. stamp() .. "\n:END:\n" end
    if rnd(4) == 0 then parts[#parts + 1] = "Meet " .. stamp() .. " there\n" end
    if rnd(5) == 0 then parts[#parts + 1] = "Trip " .. range() .. "\n" end
    if rnd(6) == 0 then parts[#parts + 1] = "- item " .. stamp() .. "\n" end
    if rnd(6) == 0 then parts[#parts + 1] = "\n# " .. stamp() .. "\n" end
    if rnd(6) == 0 then parts[#parts + 1] = "\n#+begin_src c\n" .. stamp() .. "\n#+end_src\n" end
    if rnd(6) == 0 then parts[#parts + 1] = "\nInactive [2026-12-25 Fri] and =" .. stamp() .. "=\n" end
  end
  return table.concat(parts)
end

local tmp = os.tmpname()
os.remove(tmp)
os.execute("mkdir -p '" .. tmp .. "'")
local docs, manifest = {}, assert(io.open(tmp .. "/manifest", "w"))
for i = 1, COUNT do
  local path = string.format("%s/%04d.org", tmp, i)
  docs[i] = { path = path, text = document() }
  local f = assert(io.open(path, "wb"))
  f:write(docs[i].text)
  f:close()
  manifest:write(path, "\n")
end
manifest:close()
os.execute(string.format("TZ=UTC TODAY=%d FIRST=%d DAYS=%d emacs --batch -Q -l scripts/org_agenda_oracle.el -- "
  .. "'%s/manifest' '%s/out' >/dev/null 2>'%s/err'", TODAY, FIRST, DAYS, tmp, tmp, tmp))

local TYPES = {
  ["past-scheduled"] = "scheduled past", scheduled = "scheduled", ["upcoming-deadline"] = "deadline ahead",
  deadline = "deadline", timestamp = "plain", block = "plain",
}
-- path -> "day line type" -> count
local emacs = {}
for line in io.lines(tmp .. "/out") do
  local path, day, at, kind, tags = line:match("^(.-)\t(%d+)\t(%d+)\t(.-)\t(.*)$")
  emacs[path] = emacs[path] or {}
  kind = TYPES[kind] or kind
  -- Emacs also says "past" for a date shown on its own day, when that day is over.
  if kind == "scheduled past" and tonumber(day) ~= TODAY then kind = "scheduled" end
  local key = day .. " line " .. at .. " " .. kind .. " [" .. tags .. "]"
  emacs[path][key] = (emacs[path][key] or 0) + 1
end

local total, differ, shown = 0, 0, 0
for _, d in ipairs(docs) do
  local entries = org_agenda.entries(doc.parse(d.text, "org"))
  local ours, theirs = {}, emacs[d.path] or {}
  for day = FIRST, FIRST + DAYS - 1 do
    for _, r in ipairs(org_agenda.day_rows(entries, day, TODAY)) do
      -- Emacs calls an overdue deadline by the same name as one due that day.
      local kind = r.kind .. (r.days < 0 and r.kind == "scheduled" and " past" or r.days > 0 and " ahead" or "")
      local tags = {}
      for i, tag in ipairs(r.entry.tags) do tags[i] = tag end
      table.sort(tags)
      local key = day .. " line " .. r.entry.line .. " " .. kind .. " [" .. table.concat(tags, " ") .. "]"
      ours[key] = (ours[key] or 0) + 1
      total = total + 1
    end
  end
  local lines = {}
  for key, n in pairs(theirs) do if ours[key] ~= n then lines[#lines + 1] = "emacs " .. n .. " cub " .. (ours[key] or 0) .. ": " .. key end end
  for key, n in pairs(ours) do if not theirs[key] then lines[#lines + 1] = "emacs 0 cub " .. n .. ": " .. key end end
  if #lines > 0 then
    differ = differ + 1
    shown = shown + 1
    if shown <= 3 then
      table.sort(lines)
      print(d.text)
      print(table.concat(lines, "\n", 1, math.min(#lines, 8)))
      print("----")
    end
  end
end
print(string.format("agenda documents: %d of %d agree with Emacs, %d entries, today is day %d", COUNT - differ, COUNT, total, TODAY))
os.execute("rm -rf '" .. tmp .. "'")
if differ > 0 then error("agenda differs from Emacs", 0) end
