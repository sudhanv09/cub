-- completion_rank: how well a typed field matches a candidate, for lua/completion_popup.lua.
--
-- API
--   rank.compile(field) -> m      the last field is cached
--   m:tier(text, folded) -> n | nil     folded: text in ASCII lower case. Smaller is better:
--       0  text starts with field
--       1  it starts with field ignoring case
--       2  field runs through the parts of the text's name from its start: "gC", "gc" and
--          "get_c" match getCount and get_count
--       3  field occurs in the middle (case counts when field has an upper-case letter)
--       4  its letters occur in order, the first one at the start
--     An empty field gives 0.
--   m:spans(text, folded) -> { { start, finish }, ... }   what matched, 0-based bytes,
--       finish exclusive
--
-- A part of a name starts at its first byte, after anything that is no letter or digit, at
-- an upper-case letter after a lower-case one or a digit, and at the last upper-case letter
-- of a run that goes on in lower case ("HTTPServer": H, S).
local M = {}

local Matcher = {}
Matcher.__index = Matcher

-- Longer fields are not matched by parts: the search for them backtracks.
local MAX_PARTS = 32

local function upper(b) return b ~= nil and b >= 65 and b <= 90 end
local function lower(b) return b ~= nil and b >= 97 and b <= 122 end
local function digit(b) return b ~= nil and b >= 48 and b <= 57 end
local function alnum(b) return lower(b) or upper(b) or digit(b) or (b ~= nil and b >= 128) end

local function part_start(text, i)
  if i == 1 then return true end
  local b, before = text:byte(i), text:byte(i - 1)
  if not alnum(before) then return alnum(b) end
  if not upper(b) then return false end
  return lower(before) or digit(before) or lower(text:byte(i + 1))
end

-- Matches field from byte fi against text from byte ti, either going on where the last byte
-- matched or jumping to the start of a later part. Records matched positions in `at`.
function Matcher:parts(text, folded, fi, ti, at)
  if fi > #self.field then return true end
  local want = self.lower:byte(fi)
  local raised = upper(self.field:byte(fi))
  local n = #text
  if folded:byte(ti) == want and (not raised or upper(text:byte(ti)) or part_start(text, ti)) then
    if at then at[fi] = ti end
    if self:parts(text, folded, fi + 1, ti + 1, at) then return true end
  end
  -- "_" also stands for a boundary that is only a change of case.
  if want == 95 and ti <= n and part_start(text, ti) then
    if at then at[fi] = false end
    if self:parts(text, folded, fi + 1, ti, at) then return true end
  end
  for s = ti + 1, n do
    if folded:byte(s) == want and part_start(text, s) then
      if at then at[fi] = s end
      if self:parts(text, folded, fi + 1, s + 1, at) then return true end
    end
  end
  return false
end

local function in_order(want, folded, at)
  local t = 1
  for i = 1, #want do
    local s = folded:find(want:sub(i, i), t, true)
    if not s or (i == 1 and s ~= 1) then return false end
    if at then at[i] = s end
    t = s + 1
  end
  return true
end

function Matcher:tier(text, folded)
  local field = self.field
  if field == "" then return 0 end
  local want = self.lower
  local p = folded:find(want, 1, true)
  if p == 1 then
    return text:find(field, 1, true) == 1 and 0 or 1
  end
  local first = folded:byte(1) == self.first
  if first and #field <= MAX_PARTS and self:parts(text, folded, 2, 2) then return 2 end
  if p and (not self.sensitive or text:find(field, 1, true)) then return 3 end
  if first and not self.sensitive and in_order(want, folded) then return 4 end
  return nil
end

function Matcher:spans(text, folded)
  local field = self.field
  if field == "" then return {} end
  local tier = self:tier(text, folded)
  if not tier then return {} end
  if tier <= 1 then return { { 0, #field } } end
  if tier == 3 then
    local s = self.sensitive and text:find(field, 1, true) or folded:find(self.lower, 1, true)
    return { { s - 1, s - 1 + #field } }
  end
  local at = { 1 }
  if tier == 2 then
    self:parts(text, folded, 2, 2, at)
  else
    in_order(self.lower, folded, at)
  end
  local spans = {}
  for i = 1, #field do
    local p = at[i]
    if p then
      local last = spans[#spans]
      if last and last[2] == p - 1 then
        last[2] = p
      else
        spans[#spans + 1] = { p - 1, p }
      end
    end
  end
  return spans
end

local cached

function M.compile(field)
  if cached and cached.field == field then return cached end
  cached = setmetatable({
    field = field, lower = field:lower(), first = field:lower():byte(1),
    sensitive = field:find("[A-Z]") ~= nil,
  }, Matcher)
  return cached
end

return M
