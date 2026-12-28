-- org_compare.lua: compare our Org model with Emacs Org 9.7.
-- Run from the repo root with:  ./build/cub --batch scripts/org_compare.lua
-- Documents containing NUL bytes or invalid UTF-8 are skipped: Emacs and
-- cub preserve those bytes differently, so they are not meaningful oracle
-- input (the edit tests still exercise them).
-- Environment: COUNT (default 200), SEED (default 1), BATCH (default 200),
--   ORACLE (scripts/org_oracle.el), MODE=random|files|store|check,
--   FILES (colon-separated paths for MODE=files).
local doc = require "doc"
local dump = dofile("scripts/org_dump.lua")

local ORACLE = os.getenv("ORACLE") or "scripts/org_oracle.el"
local COUNT = tonumber(os.getenv("COUNT") or "200")
local SEED = tonumber(os.getenv("SEED") or "1")
local BATCH = tonumber(os.getenv("BATCH") or "200")
local MODE = os.getenv("MODE") or "random"

local bits = {
  "* A\n", "** TODO [#A] b :x:y:\n", "*** DONE c\n", "\n", "\n\n",
  "- item\n", "  - [ ] sub\n", "    - deep\n", "1. one\n", "2) two\n", "- term :: desc\n",
  "  continuation\n", "x", "\t", "\r\n", "* crlf\r\n", "é",
  "text here\n", "  indented\n",
  "Paragraph with *bold* /italic/ _under_ +strike+ ~code~ =verb~.\n",
  "a_b a_{bc} a^2 a^{bc} H_2O\n",
  "Links [[https://example.org][desc]] [[file:foo.org::*H][file]] [[#custom]] [[*Head]] https://plain.example/x <mailto:a@b.c>.\n",
  "Times <2024-01-01 Mon> [2024-01-02 Tue 10:00-12:00 +1w -3d] <2024-01-03 Wed>--<2024-01-04 Thu> and [fn:1] [50%] [1/2].\n",
  "<<target>> <<<radio>>> \\alpha \\beta{}.\n",
  "#+begin_src lua :tangle yes\nprint(1)\n,* escaped\n#+end_src\n",
  "#+begin_example\nexample *a*\n,# not\n#+end_example\n",
  "#+BEGIN_QUOTE\nquote *b* text\n#+end_quote\n",
  "#+begin_foo bar\nspecial\n#+end_foo\n",
  "#+begin_center\ncentered\n#+end_center\n",
  "#+begin_verse\nline one\nline two\n#+end_verse\n",
  "#+begin_export html\n<b>x</b>\n#+end_export\n",
  "#+begin_comment\ncomment block\n#+end_comment\n",
  ":PROPERTIES:\n:ID: x\n:CUSTOM_ID: y\n:END:\n",
  ":LOGBOOK:\n- note\n:END:\n",
  "| a | b |\n|---+---|\n| 1 | 2 |\n",
  "#+begin_quote\n- li\n  | a | b |\n  |---+---|\n  | 1 | 2 |\n#+end_quote\n",
  "- item with drawer\n  :FOO:\n  :A: b\n  :END:\n",
  "- item\n  | a | b |\n  |---+---|\n  | 1 | 2 |\n",
  "- item\n  #+begin_src lua\n  x=1\n  #+end_src\n",
  "SCHEDULED: <2024-01-01 Mon +1w> DEADLINE: <2024-01-05 Fri>\n",
  "- outer\n  - inner\n    1. deep\n",
  "#+begin_quote\n- li\n  - sub\n#+end_quote\n",
  "#+begin_quote\n| a | b |\n|---+---|\n#+end_quote\n",
  "- item\n  :FOO:\n  :A: b\n  :END:\n",
  "- item\n  :PROPERTIES:\n  :ID: z\n  :END:\n",
  "[[file:a.org]] [[file:a.png]] [[#id][d]] [[*H][h]] [[elisp:(x)]] [[shell:ls]]\n",
  "<2024-01-01 Mon 10:00-12:00 ++1w -3d> <2024-01-02 Tue>--<2024-01-03 Wed .+2m> [2024-01-04 Thu]\n",
  "[fn:2] def\ncont\n\npara\n\n\nnext\n",
  "#+begin_example\n,* star\n,#+ not\n#+end_example\n",
  "#+begin_src lua\n* not a heading inside?\n#+end_src\n",
  ":FOO:\n\ntext\n:END:\n",
  "#+TODO: NEXT | GONE\n", "* NEXT z\n", "* DONE z\n",
  "#+TITLE: T\n", "#+CAPTION: cap\n", "#+NAME: n\n",
  ": fixed\n", "# comment\n", "-----\n", "[fn:1] note\n",
  "* ", "*", "\n* ", ":END", "*\n", "**\n",
}

local function rnd(seed, m)
  seed = (seed == 0 and 1 or seed) * 48271 % 2147483647
  return seed % m, seed
end

local function gen_doc(seed)
  local parts = {}
  local n, s = rnd(seed, 26)
  for i = 1, n do
    local k
    k, s = rnd(s, #bits)
    parts[i] = bits[k + 1]
  end
  return table.concat(parts), s
end

local function parse_records(lines)
  local recs = {}
  for _, line in ipairs(lines) do
    if not line:match("^@@") and line ~= "" then
      local parts = {}
      for p in (line .. "\t"):gmatch("([^\t]*)\t") do parts[#parts + 1] = p end
      local rec = { type = parts[1], begin = tonumber(parts[2]) or -1,
        finish = tonumber(parts[3]) or -1, parent = parts[4] or "", fields = {}, line = line }
      for i = 5, #parts do
        local k, v = parts[i]:match("^([^=]+)=(.*)$")
        if k then rec.fields[k] = v end
      end
      recs[#recs + 1] = rec
    end
  end
  return recs
end

local cats, cat_examples, total_cat = {}, {}, {}
local current_text = ""
local function add_cat(cat, ex)
  ex.t = current_text
  cats[cat] = (cats[cat] or 0) + 1
  if not cat_examples[cat] then cat_examples[cat] = {} end
  if #cat_examples[cat] < 3 then cat_examples[cat][#cat_examples[cat] + 1] = ex end
end

local function field_diff(a, b)
  local keys = {}
  for k in pairs(a) do keys[k] = true end
  for k in pairs(b) do keys[k] = true end
  local diff = {}
  for k in pairs(keys) do
    if (a[k] or "") ~= (b[k] or "") then diff[#diff + 1] = k end
  end
  table.sort(diff)
  return diff[1]
end

local bad_seq = 0
local function crlf_map(text)
  local map = { [0] = 0 }
  local i, norm, orig = 1, 0, 0
  local n = #text
  while i <= n do
    local c = text:sub(i, i)
    if c == "\r" and text:sub(i + 1, i + 1) == "\n" then
      norm = norm + 1
      orig = orig + 2
      map[norm] = orig
      i = i + 2
    else
      norm = norm + 1
      orig = orig + 1
      map[norm] = orig
      i = i + 1
    end
  end
  return map
end

local function adjust_oracle_lines(text, lines)
  if not text:find("\r\n", 1, true) then return lines end
  local map = crlf_map(text)
  local out = {}
  for _, l in ipairs(lines) do
    local ty, b, f, rest = l:match("^([^\t]*)\t(%d+)\t(%d+)(.*)$")
    if ty and map[tonumber(b)] and map[tonumber(f)] then
      out[#out + 1] = string.format("%s\t%d\t%d%s", ty, map[tonumber(b)], map[tonumber(f)], rest)
    else
      out[#out + 1] = l
    end
  end
  return out
end

local function save_fail(text, oracle_lines, ours_lines)
  local save_bad = tonumber(os.getenv("SAVEBAD") or "0")
  if save_bad <= 0 then return end
  bad_seq = bad_seq + 1
  if bad_seq > save_bad then return end
  local f = io.open(string.format("/tmp/bad_%02d.org", bad_seq), "wb")
  f:write(text); f:close()
  local fo = io.open(string.format("/tmp/bad_%02d.oracle", bad_seq), "w")
  for _, l in ipairs(oracle_lines) do fo:write(l, "\n") end; fo:close()
  local fm = io.open(string.format("/tmp/bad_%02d.ours", bad_seq), "w")
  for _, l in ipairs(ours_lines) do fm:write(l, "\n") end; fm:close()
end

local function compare_doc(path, text, oracle_lines)
  current_text = text
  oracle_lines = adjust_oracle_lines(text, oracle_lines)
  local ours_lines = dump.dump(doc.parse(text, "org"))

  local orecs = parse_records(oracle_lines)
  local mrecs = parse_records(ours_lines)
  -- Fast exact path
  if #orecs == #mrecs then
    local same = true
    for i = 1, #orecs do
      if orecs[i].line ~= mrecs[i].line then same = false break end
    end
    if same then return true end
  end
  -- Align by (type, begin) greedily, classify differences.
  local usedm = {}
  local function find_match(rec, from)
    for j = from, #mrecs do
      if not usedm[j] and mrecs[j].type == rec.type and mrecs[j].begin == rec.begin then return j end
    end
    for j = from, #mrecs do
      if not usedm[j] and mrecs[j].type == rec.type and mrecs[j].finish == rec.finish then return j end
    end
    return nil
  end
  local mlast = 0
  local first = true
  for oi = 1, #orecs do
    local o = orecs[oi]
    local mi = find_match(o, mlast + 1) or find_match(o, 1)
    if not mi then
      add_cat("missing:" .. o.type, { path = path, o = o.line, m = "" })
    else
      usedm[mi] = true
      if mi > mlast then mlast = mi end
      local m = mrecs[mi]
      if o.line ~= m.line then
        if o.type ~= m.type then
          add_cat("kind:" .. o.type .. "->" .. m.type, { path = path, o = o.line, m = m.line })
        elseif o.begin ~= m.begin or o.finish ~= m.finish then
          add_cat("range:" .. o.type, { path = path, o = o.line, m = m.line })
        elseif o.parent ~= m.parent then
          add_cat("parent:" .. o.type .. ":" .. o.parent .. "->" .. m.parent, { path = path, o = o.line, m = m.line })
        else
          local k = field_diff(o.fields, m.fields)
          add_cat("field:" .. o.type .. ":" .. tostring(k), { path = path, o = o.line, m = m.line })
        end
      end
    end
  end
  for j = 1, #mrecs do
    if not usedm[j] then
      add_cat("extra:" .. mrecs[j].type, { path = path, o = "", m = mrecs[j].line })
    end
  end
  return false
end

local function read_lines(path)
  local f = io.open(path, "r")
  if not f then return {} end
  local s = f:read("*a")
  f:close()
  local out = {}
  for line in (s .. "\n"):gmatch("(.-)\n") do
    if line:sub(-1) == "\r" then line = line:sub(1, -2) end
    out[#out + 1] = line
  end
  return out
end

local function run_oracle(paths, batch_dir, idx)
  local manifest = batch_dir .. "/manifest_" .. idx .. ".txt"
  local outfile = batch_dir .. "/out_" .. idx .. ".txt"
  local f = assert(io.open(manifest, "w"))
  for _, p in ipairs(paths) do f:write(p, "\n") end
  f:close()
  local cmd = string.format("emacs --batch -Q -l '%s' -- '%s' > '%s' 2> '%s/err_%d.txt'",
    ORACLE, manifest, outfile, batch_dir, idx)
  os.execute(cmd)
  local lines = read_lines(outfile)
  local docs, cur = {}, nil
  for _, line in ipairs(lines) do
    local path = line:match("^@@DOC (.*)$")
    if path then
      cur = {}
      docs[path] = cur
    elseif cur then
      cur[#cur + 1] = line
    end
  end
  return docs
end

local function temp_dir()
  local base = os.tmpname()
  os.remove(base)
  os.execute("mkdir -p '" .. base .. "'")
  return base
end

local function valid_utf8(s)
  if s:find("\0", 1, true) then return false end
  local i, n = 1, #s
  while i <= n do
    local c = s:byte(i)
    if c < 0x80 then
      i = i + 1
    else
      local len = c >= 0xF0 and 4 or c >= 0xE0 and 3 or c >= 0xC0 and 2 or 0
      if len == 0 then return false end
      for k = 1, len - 1 do
        local b = s:byte(i + k)
        if not b or b < 0x80 or b > 0xBF then return false end
      end
      i = i + len
    end
  end
  return true
end

local function run_docs(docs)
  local dir = temp_dir()
  local filemap, paths = {}, {}
  local skipped = 0
  for i, d in ipairs(docs) do
    if not valid_utf8(d.text) then
      skipped = skipped + 1
    else
      local path = string.format("%s/d_%06d.org", dir, i)
      local f = assert(io.open(path, "wb"))
      f:write(d.text)
      f:close()
      paths[#paths + 1] = path
      filemap[path] = d
    end
  end
  local agree = 0
  local errors = 0
  local total = 0
  for start = 1, #paths, BATCH do
    local chunk = {}
    for i = start, math.min(#paths, start + BATCH - 1) do chunk[#chunk + 1] = paths[i] end
    local res = run_oracle(chunk, dir, start)
    for _, path in ipairs(chunk) do
      local d = filemap[path]
      local lines = res[path]
      total = total + 1
      if not lines then
        errors = errors + 1
      elseif lines[1] and lines[1]:match("^@@ERROR") then
        errors = errors + 1
        add_cat("emacs-error", { path = path, o = lines[1] or "", m = "text=" .. string.format("%q", d.text):sub(1, 200) })
      else
        if compare_doc(path, d.text, lines) then
          agree = agree + 1
        else
          save_fail(d.text, adjust_oracle_lines(d.text, lines), dump.dump(doc.parse(d.text, "org")))
        end
      end
    end
  end
  os.execute("rm -rf '" .. dir .. "'")
  return agree, total, errors, skipped
end

local function report(agree, total, errors, skipped)
  print(string.format("documents: %d total, %d agree, %d differ, %d emacs errors, %d skipped (NUL/invalid UTF-8)",
    total, agree, total - agree, errors, skipped or 0))
  local cats_sorted = {}
  for c in pairs(cats) do cats_sorted[#cats_sorted + 1] = c end
  table.sort(cats_sorted, function(a, b) return cats[a] > cats[b] end)
  for i = 1, math.min(#cats_sorted, 35) do
    local c = cats_sorted[i]
    print(string.format("%6d  %s", cats[c], c))
    for _, ex in ipairs(cat_examples[c]) do
      print(string.format("        o: %s\n        m: %s\n        t: %q", ex.o:sub(1, 240), ex.m:sub(1, 240), (os.getenv("FULL") and (ex.t or "") or (ex.t or ""):sub(1, 180))))
    end
  end
end

if MODE == "files" then
  local files = {}
  for p in (os.getenv("FILES") or ""):gmatch("[^:]+") do files[#files + 1] = p end
  local docs = {}
  for _, p in ipairs(files) do
    local f = assert(io.open(p, "rb")) local t = f:read("*a") f:close()
    docs[#docs + 1] = { path = p, text = t }
  end
  local agree, total, errors, skipped = run_docs(docs)
  report(agree, total, errors, skipped)
elseif MODE == "store" then
  local files = {}
  for p in (os.getenv("FILES") or ""):gmatch("[^:]+") do files[#files + 1] = p end
  local f = assert(io.open(os.getenv("OUT") or "test/data/doc/org_expected.txt", "w"))
  local dir = temp_dir()
  local paths = {}
  for i, p in ipairs(files) do
    local path = string.format("%s/c_%06d.org", dir, i)
    local src = assert(io.open(p, "rb")) local t = src:read("*a") src:close()
    local dst = assert(io.open(path, "wb")) dst:write(t) dst:close()
    paths[#paths + 1] = path
  end
  for start = 1, #paths, BATCH do
    local chunk = {}
    for i = start, math.min(#paths, start + BATCH - 1) do chunk[#chunk + 1] = paths[i] end
    local res = run_oracle(chunk, dir, start)
    for _, path in ipairs(chunk) do
      f:write("@@DOC " .. path:match("([^/]+)$") .. "\n")
      for _, l in ipairs(res[path] or {}) do f:write(l, "\n") end
    end
  end
  f:close()
  os.execute("rm -rf '" .. dir .. "'")
  print("stored expected oracle output")
elseif MODE == "check" then
  local expected_file = os.getenv("IN") or "test/data/doc/org_expected.txt"
  local lines = read_lines(expected_file)
  local docs, cur = {}, nil
  for _, line in ipairs(lines) do
    local name = line:match("^@@DOC (.*)$")
    if name then cur = { name = name, lines = {} } docs[#docs + 1] = cur
    elseif cur then cur.lines[#cur.lines + 1] = line end
  end
  local agree = 0
  for _, d in ipairs(docs) do
    local path = "test/data/doc/org_corpus/" .. d.name
    local f = assert(io.open(path, "rb")) local t = f:read("*a") f:close()
    if compare_doc(path, t, d.lines) then agree = agree + 1 end
  end
  report(agree, #docs, 0)
else
  local docs = {}
  local s = SEED
  for i = 1, COUNT do
    local text
    text, s = gen_doc(s + i * 7919)
    docs[i] = { text = text }
  end
  local agree, total, errors, skipped = run_docs(docs)
  report(agree, total, errors, skipped)
end
