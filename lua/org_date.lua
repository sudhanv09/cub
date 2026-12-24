-- org_date: pure Gregorian date arithmetic and the Org date prompt parser.
--
-- No time zone or clock reads here: callers pass a `now` table (as from
-- os.date("*t")) and get a date table { year, month, day, time? } back.
--
-- API
--   org_date.is_leap(year) -> bool
--   org_date.days_in_month(year, month) -> n
--   org_date.valid_date(year, month, day) -> bool
--   org_date.weekday(year, month, day) -> 1..7 (Monday = 1)
--   org_date.day_name(year, month, day) -> "Mon" .. "Sun"
--   org_date.day_number(date) -> n, org_date.from_day_number(n) -> date   days as numbers
--   org_date.add_days(date, n) -> date
--   org_date.add_months(date, n) -> date   day overflows into the next month as Emacs does
--   org_date.format_iso(date) -> "YYYY-MM-DD"
--   org_date.format_stamp(date) -> "<YYYY-MM-DD Day[ HH:MM]>"
--   org_date.parse(text, now, default_date?) -> date | nil, error
--       Accepts: YYYY-MM-DD, a bare day, month and day ("jan 5"),
--       a weekday ("fri"), relative "±Nd/w/m/y", "tomorrow", "today", and
--       an optional trailing time "HH:MM" (also alone).  `default_date`
--       (the timestamp being edited) supplies the date for a time alone
--       and the base of a weekday, as Emacs' date prompt does.
--   org_date.repeat_stamp(stamp, now) -> stamp | nil, error
--       Moves an active timestamp by its repeater, as Org does when a heading is marked
--       done: "+1w" once, "++1w" until it lies in the future, ".+1w" counted from now.
--       A "--3d" delay, meant for the first date only, is dropped.

local M = {}

local floor = math.floor
local DAY_NAMES = { "Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun" }
local MONTHS = {
  jan = 1, january = 1, feb = 2, february = 2, mar = 3, march = 3,
  apr = 4, april = 4, may = 5, jun = 6, june = 6, jul = 7, july = 7,
  aug = 8, august = 8, sep = 9, sept = 9, september = 9,
  oct = 10, october = 10, nov = 11, november = 11, dec = 12, december = 12,
}
local WEEKDAYS = {
  mon = 1, monday = 1, tue = 2, tues = 2, tuesday = 2,
  wed = 3, wednesday = 3, thu = 4, thur = 4, thurs = 4, thursday = 4,
  fri = 5, friday = 5, sat = 6, saturday = 6, sun = 7, sunday = 7,
}
local MONTH_LABELS = {
  "January", "February", "March", "April", "May", "June",
  "July", "August", "September", "October", "November", "December",
}

function M.is_leap(y)
  return (y % 4 == 0 and y % 100 ~= 0) or y % 400 == 0
end

local MDAYS = { 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 }

function M.days_in_month(y, m)
  if m < 1 or m > 12 then return nil end
  if m == 2 and M.is_leap(y) then return 29 end
  return MDAYS[m]
end

function M.valid_date(y, m, d)
  if type(y) ~= "number" or type(m) ~= "number" or type(d) ~= "number" then return false end
  if y < 1 or y > 9999 or m < 1 or m > 12 or d < 1 then return false end
  return d <= M.days_in_month(y, m)
end

local function days_from_civil(y, m, d)
  if m <= 2 then y = y - 1 end
  local era = floor(y / 400)
  local yoe = y - era * 400
  local mp = m > 2 and m - 3 or m + 9
  local doy = floor((153 * mp + 2) / 5) + d - 1
  local doe = yoe * 365 + floor(yoe / 4) - floor(yoe / 100) + doy
  return era * 146097 + doe - 719468
end

local function civil_from_days(z)
  z = z + 719468
  local era = floor(z / 146097)
  local doe = z - era * 146097
  local yoe = floor((doe - floor(doe / 1460) + floor(doe / 36524) - floor(doe / 146096)) / 365)
  local y = yoe + era * 400
  local doy = doe - (365 * yoe + floor(yoe / 4) - floor(yoe / 100))
  local mp = floor((5 * doy + 2) / 153)
  local d = doy - floor((153 * mp + 2) / 5) + 1
  local m = mp < 10 and mp + 3 or mp - 9
  if m <= 2 then y = y + 1 end
  return m, d, y
end

-- Days as numbers, for differences and steps.
function M.day_number(t) return days_from_civil(t.year, t.month, t.day) end

function M.from_day_number(n)
  local m, d, y = civil_from_days(n)
  return { year = y, month = m, day = d }
end

function M.weekday(y, m, d)
  -- 1970-01-01 was a Thursday (4 with Monday = 1).
  local z = days_from_civil(y, m, d)
  return ((z + 3) % 7) + 1
end

function M.day_name(y, m, d)
  return DAY_NAMES[M.weekday(y, m, d)]
end

local function date_only(t)
  return { year = t.year, month = t.month, day = t.day }
end

function M.add_days(t, n)
  local m, d, y = civil_from_days(days_from_civil(t.year, t.month, t.day) + n)
  return { year = y, month = m, day = d }
end

-- Month arithmetic keeps the day and lets it overflow like Emacs encode-time:
-- 31 January + 1 month is 3 March (2 March in a leap year).
function M.add_months(t, n)
  local m0 = t.month + n
  local y = t.year + floor((m0 - 1) / 12)
  local m = (m0 - 1) % 12 + 1
  local d = t.day
  while true do
    local dim = M.days_in_month(y, m)
    if d <= dim then break end
    d = d - dim
    m = m + 1
    if m > 12 then m = 1; y = y + 1 end
  end
  while d < 1 do
    m = m - 1
    if m < 1 then m = 12; y = y - 1 end
    d = d + M.days_in_month(y, m)
  end
  return { year = y, month = m, day = d }
end

-- Moves t by n units; t.min (minutes into the day) is only needed for hours.
local function shift(t, n, unit)
  if unit == "h" then
    local total = t.min + 60 * n
    local d = M.add_days(t, floor(total / 1440))
    d.min = total % 1440
    return d
  end
  local d
  if unit == "d" then d = M.add_days(t, n)
  elseif unit == "w" then d = M.add_days(t, 7 * n)
  elseif unit == "m" then d = M.add_months(t, n)
  else d = M.add_months(t, 12 * n) end
  d.min = t.min
  return d
end

function M.repeat_stamp(stamp, now)
  local y, mo, d, rest = stamp:match("^<(%d%d%d%d)%-(%d%d)%-(%d%d)([^>\n]*)>$")
  if not y then return nil, "Not a timestamp: " .. stamp end
  local kind, n, unit = rest:match("([.+]?)%+(%d+)([hdwmy])")
  n = tonumber(n)
  if not n or n == 0 then return nil, "No repeater in " .. stamp end
  if n > 1e8 then return nil, "Date out of range: " .. stamp end
  local t = { year = tonumber(y), month = tonumber(mo), day = tonumber(d) }
  if not M.valid_date(t.year, t.month, t.day) then return nil, "Invalid date in " .. stamp end
  rest = rest:gsub("^ +[^%]+0-9>\r\n .%-][^%]+0-9>\r\n %-]*", "", 1) -- the day's name
  local hh, mm, tail = rest:match("^ +(%d%d?):(%d%d)(.*)$")
  if hh then
    t.min, rest = tonumber(hh) * 60 + tonumber(mm), tail
  elseif unit == "h" then
    return nil, "Cannot repeat by hours without a time: " .. stamp
  end
  local first_day, first_min = days_from_civil(t.year, t.month, t.day), t.min
  local today, minute = days_from_civil(now.year, now.month, now.day), now.hour * 60 + now.min
  if kind == "+" then
    local day
    repeat
      t = shift(t, n, unit)
      day = days_from_civil(t.year, t.month, t.day)
    until day > today or (unit == "h" and day == today and t.min > minute)
  else
    if kind == "." then
      t = { year = now.year, month = now.month, day = now.day,
        min = unit == "h" and minute or t.min }
    end
    t = shift(t, n, unit)
  end
  if not M.valid_date(t.year, t.month, t.day) then return nil, "Date out of range: " .. stamp end
  rest = rest:gsub(" %-%-%d+[hdwmy]", "")
  if unit == "h" then
    -- The end of a time range moves along.
    local moved = (days_from_civil(t.year, t.month, t.day) - first_day) * 1440 + t.min - first_min
    rest = rest:gsub("^%-(%d%d?):(%d%d)", function(eh, em)
      local e = (tonumber(eh) * 60 + tonumber(em) + moved) % 1440
      return string.format("-%02d:%02d", floor(e / 60), e % 60)
    end)
  end
  local time = t.min and string.format(" %02d:%02d", floor(t.min / 60), t.min % 60) or ""
  return string.format("<%04d-%02d-%02d %s%s%s>", t.year, t.month, t.day,
    M.day_name(t.year, t.month, t.day), time, rest)
end

function M.format_iso(t)
  return string.format("%04d-%02d-%02d", t.year, t.month, t.day)
end

function M.format_stamp(t)
  local s = string.format("<%04d-%02d-%02d %s", t.year, t.month, t.day,
    M.day_name(t.year, t.month, t.day))
  if t.time then s = s .. " " .. t.time end
  return s .. ">"
end

local function month_number(name)
  return MONTHS[name:lower():gsub("%.$", "")]
end

local function weekday_number(name)
  return WEEKDAYS[name:lower():gsub("%.$", "")]
end

local function fail(fmt, ...)
  return nil, string.format(fmt, ...)
end

local function check_date(y, m, d)
  if m < 1 or m > 12 then
    return fail("month must be between 1 and 12")
  end
  if d < 1 or d > 31 then
    return fail("day must be between 1 and 31")
  end
  if not M.valid_date(y, m, d) then
    return fail("%s %d does not exist in %d", MONTH_LABELS[m], d, y)
  end
  return true
end

local function parse_time_token(text)
  local h, mi = text:match("^(%d%d?):(%d%d)$")
  if not h then return nil end
  h, mi = tonumber(h), tonumber(mi)
  if h > 23 or mi > 59 then
    return nil, "time must be between 00:00 and 23:59"
  end
  return string.format("%02d:%02d", h, mi)
end

-- Resolve a month/day with Emacs' "prefer the future" rule for a missing year.
local function resolve_month_day(now, m, d)
  local y = now.year
  if m > now.month then
    y = now.year
  elseif m < now.month then
    y = now.year + 1
  elseif d < now.day then
    y = now.year + 1
  end
  return y
end

-- Parses the answer of the date prompt.  Returns { year, month, day, time? }
-- or nil and a reason when the input is not a date.
function M.parse(text, now, default_date)
  local s = text:match("^%s*(.-)%s*$")
  now = now or os.date("*t")
  local base = default_date or { year = now.year, month = now.month, day = now.day }

  if s == "" then
    return { year = base.year, month = base.month, day = base.day }
  end

  local date_part, time
  local only_time = parse_time_token(s)
  if only_time then
    time = only_time
    local d = date_only(base)
    d.time = time
    return d
  end
  local prefix, hhmm = s:match("^(.-)%s+(%d%d?:%d%d)$")
  if prefix and prefix ~= "" then
    local t, terr = parse_time_token(hhmm)
    if not t then
      if terr then return nil, terr end
    else
      date_part, time = prefix:match("^%s*(.-)%s*$"), t
    end
  end
  if not date_part then date_part = s end
  -- A stray colon (for example a time range) is not a date we accept.
  if date_part:find(":", 1, true) then
    if date_part:match("%d%d?:%d%d.*:") then
      return nil, "time ranges are not supported"
    end
    return nil, "time must be HH:MM"
  end

  local low = date_part:lower()

  if low == "tomorrow" then
    local d = M.add_days({ year = now.year, month = now.month, day = now.day }, 1)
    d.time = time
    return d
  end
  if low == "today" or low == "now" then
    local d = { year = now.year, month = now.month, day = now.day }
    d.time = time
    return d
  end

  -- Relative: +3d, +2w, +1m, +1y (and the minus forms).
  local sign, digits, unit = low:match("^([+-])(%d*)([hdwmy])$")
  if sign then
    if unit == "h" then
      return nil, "hour shifts are not supported; enter a time like 14:30"
    end
    local n = tonumber(digits)
    if digits == "" then n = 1 end
    if sign == "-" then n = -n end
    local d = shift(date_only(now), n, unit)
    if not M.valid_date(d.year, d.month, d.day) then
      return nil, "resulting date is out of range"
    end
    d.time = time
    return d
  end

  -- ISO date.
  local y, mo, da = date_part:match("^(%d%d%d%d)-(%d%d?)-(%d%d?)$")
  if y then
    y, mo, da = tonumber(y), tonumber(mo), tonumber(da)
    local ok, err = check_date(y, mo, da)
    if not ok then return nil, err end
    return { year = y, month = mo, day = da, time = time }
  end

  -- Bare day of the month: today or later this month, otherwise next month.
  local day = date_part:match("^(%d%d?)$")
  if day then
    da = tonumber(day)
    if da < 1 or da > 31 then return nil, "day must be between 1 and 31" end
    local m, y = now.month, now.year
    if da < now.day then
      m = m + 1
      if m > 12 then m = 1; y = y + 1 end
    end
    local ok, err = check_date(y, m, da)
    if not ok then return nil, err end
    return { year = y, month = m, day = da, time = time }
  end

  -- Month name and day, or day and month name.
  local mname, dstr = date_part:match("^(%a+)%s+(%d%d?)$")
  if not mname then
    dstr, mname = date_part:match("^(%d%d?)%s+(%a+)$")
  end
  if mname then
    local m = month_number(mname)
    if m then
      da = tonumber(dstr)
      if da < 1 or da > 31 then return nil, "day must be between 1 and 31" end
      local y = resolve_month_day(now, m, da)
      local ok, err = check_date(y, m, da)
      if not ok then return nil, err end
      return { year = y, month = m, day = da, time = time }
    end
  end

  -- Month name alone: keep the day of the base date.
  if low:match("^%a+$") then
    local m = month_number(low)
    if m then
      da = base.day
      local y = resolve_month_day(now, m, da)
      local ok, err = check_date(y, m, da)
      if not ok then return nil, err end
      return { year = y, month = m, day = da, time = time }
    end
    local wd = weekday_number(low)
    if wd then
      local bwd = M.weekday(base.year, base.month, base.day)
      local delta = (wd - bwd) % 7
      if delta == 0 then delta = 7 end
      local d = M.add_days(date_only(base), delta)
      d.time = time
      return d
    end
  end

  return fail("cannot read date %q", date_part)
end

return M
