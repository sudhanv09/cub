-- completion.matches (orderless, default styles) on generated names: median of 7 runs.
-- Run from the repo root after `c3c build`:
--   ./build/cub --batch bench/orderless.lua
local completion = require "completion"

local WORDS = {
  "alpha", "beta", "gamma", "delta", "epsilon", "zeta", "eta", "theta",
  "iota", "kappa", "lambda", "mu", "nu", "xi", "omicron", "pi", "rho",
  "sigma", "tau", "upsilon", "phi", "chi", "psi", "omega",
}

local function gen_names(n)
  local seed = 123456789
  local function rnd(m)
    seed = (seed * 1103515245 + 12345) % 2147483648
    return seed % m
  end
  local names = {}
  for i = 1, n do
    local a = WORDS[rnd(#WORDS) + 1]
    local b = WORDS[rnd(#WORDS) + 1]
    local c = WORDS[rnd(#WORDS) + 1]
    names[i] = { text = a .. "/" .. b .. "_" .. c .. (i % 5 == 0 and ".lua" or ".txt") }
  end
  return names
end

local FIELDS = {
  { "one-word", "alpha" },
  { "two-word", "alpha beta" },
  { "no-match", "zzzz_nomatch qqqq" },
}

local function reps_for(n)
  if n <= 1000 then return 100 end
  if n <= 10000 then return 20 end
  return 5
end

local function median_ms(src, field, reps)
  local runs = {}
  for i = 1, 7 do
    local t = os.clock()
    for _ = 1, reps do completion.matches(src, field) end
    runs[i] = (os.clock() - t) * 1000 / reps
  end
  table.sort(runs)
  return runs[4]
end

print(string.format("%8s  %-10s %12s %10s", "names", "field", "median ms", "items"))
for _, n in ipairs { 1000, 10000, 100000 } do
  local cands = gen_names(n)
  local src = {
    category = "name",
    candidates = function() return cands end,
  }
  for _, field in ipairs(FIELDS) do
    local ms = median_ms(src, field[2], reps_for(n))
    local count = #completion.matches(src, field[2]).items
    print(string.format("%8d  %-10s %10.3f %10d", n, field[1], ms, count))
  end
end
