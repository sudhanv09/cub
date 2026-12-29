-- completion: styles, step and the minibuffer prompt with its candidate list.
jit.off()
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local commands = require "commands"
local completion = require "completion"
local completion_list = require "completion_list"
local minibuffer = require "minibuffer"
local prompt = require "prompt"
local buffer = require "buffer"
local view = require "view"
local window = require "window"
local decor = require "decor"
local faces = require "faces"

local function source(names, extra)
  local src = {
    category = "name",
    candidates = function()
      local out = {}
      for i, n in ipairs(names) do
        out[i] = type(n) == "table" and n or { text = n }
      end
      return out
    end,
  }
  for k, v in pairs(extra or {}) do src[k] = v end
  return src
end

local function texts(result)
  local out = {}
  for i, c in ipairs(result.items) do out[i] = completion.full(result, c) end
  return table.concat(out, ",")
end

local function span_str(spans)
  local out = {}
  for i, s in ipairs(spans) do out[i] = s[1] .. ":" .. s[2] end
  return table.concat(out, ",")
end

---------------------------------------------------------------------------
-- styles
---------------------------------------------------------------------------

local partial = completion.styles.partial
H.ok(partial("e_c", "execute_extended_command"))
H.ok(partial("e_e_c", "execute_extended_command"))
H.ok(partial("d.l", "dired.lua"))
H.ok(partial("l/c/", "lua/cmd/"))
H.ok(partial("a b", "a1 b2"))
H.ok(partial("_c", "execute_command"))
H.ok(partial("", "anything"))
H.ok(not partial("x_c", "execute_command"), "first piece is anchored")
H.ok(not partial("e-c", "execute_command"), "delimiters match literally")
H.ok(not partial("e_x", "execute_command"), "pieces are prefixes")
H.ok(not partial("c_e", "execute_command"), "pieces keep their order")
H.ok(not partial("a__", "a_b"), "two delimiters need two in the text")
H.ok(not partial("dl", "dired.lua"))

for _, magic in ipairs { "(", ")", "%", "[", "]", "*", "+", "?", "^", "$", "%b", "a-(", "x.%", "[_(", "_%" } do
  for _, style in ipairs { "basic", "partial", "substring" } do
    local match = completion.styles[style]
    H.ok(match(magic, magic .. "tail"), style .. " matches literal " .. magic)
    H.ok(not match(magic, "plain"), style .. " keeps " .. magic .. " literal")
  end
end
H.ok(partial("é_ü", "été_xx_über"), "UTF-8 pieces")
H.ok(not partial("é_ü", "ete_uber"))
H.ok(completion.styles.substring("té_x", "été_xx"))
H.ok(not completion.styles.substring("a.c", "abc"))

---------------------------------------------------------------------------
-- matches and step
---------------------------------------------------------------------------

local function step(names, input, extra) return (completion.step(source(names, extra), input)) end

local cmds = { "execute_extended_command", "execute_extended_other", "execute_kill", "eval_current" }
H.eq(step(cmds, "exec"), "execute_", "longest common prefix")
H.eq(step(cmds, "execute_"), "execute_", "nothing to add")
H.eq(step(cmds, "e_c"), "e_c", "a shorter common prefix would lose typed text")
H.eq(step(cmds, "e_k"), "execute_kill")
H.eq(step(cmds, "zz"), "zz")
H.eq(step({ "dired.lua", "dired.log" }, "d.l"), "dired.l", "partial expands what it can")
H.eq(step({ "foo", "foobar" }, "f"), "foo")
H.eq(step({ "naïve", "naîve" }, "n"), "na", "never splits a UTF-8 character")
H.eq(step({ "éa", "éb" }, ""), "é")
H.eq(step({ "xxab", "xxaby" }, "ab", { styles = { "substring" } }), "xxab")
H.eq(step({ "(a)[1]", "(a)[2]" }, "(a"), "(a)[")

local low = { { text = "main.o", low = true }, "main.c3" }
H.eq(texts(completion.matches(source(low), "main")), "main.c3", "low is dropped")
H.eq(texts(completion.matches(source(low), "main.o")), "main.o", "unless nothing else matches")

-- candidates that replace the prefix
local function paths(input_prefix)
  return {
    category = "file",
    boundary = function(input) return #(input:match("^.*/") or "") end,
    candidates = input_prefix,
  }
end
local same = paths(function()
  return { { text = "init.lua", prefix = "lua/" }, { text = "input.lua", prefix = "lua/" } }
end)
H.eq((completion.step(same, "l/in")), "lua/in", "one shared prefix is substituted")
local differing = paths(function()
  return { { text = "init.lua", prefix = "lua/" }, { text = "init.lua", prefix = "lib/" } }
end)
local out, res = completion.step(differing, "l/in")
H.eq(out, "l/in", "differing prefixes leave the input alone")
H.eq(texts(res), "lib/init.lua,lua/init.lua", "sorted by the full text")

---------------------------------------------------------------------------
-- orderless default style
---------------------------------------------------------------------------

local orderless_src = source({ "beta alpha", "alpha beta", "alpha only" })
local orr = completion.matches(orderless_src, "alpha beta")
H.eq(orr.style, "orderless", "default style is orderless")
H.eq(texts(orr), "alpha beta,beta alpha", "words match in any order")
H.ok(completion.styles.orderless("foo bar", "bar_foo"), "orderless words in any order")
H.ok(not completion.styles.orderless("foo bar", "foo_baz"), "orderless needs every word")
H.ok(completion.styles.orderless("foo", "FOO"), "lowercase field ignores case")
H.ok(not completion.styles.orderless("Foo", "foo"), "uppercase field is case-sensitive")
H.ok(completion.styles.orderless("Foo", "aFoo"), "uppercase field matches same case")

---------------------------------------------------------------------------
-- ordering: exact, rank, starts with, sort
---------------------------------------------------------------------------

local exact_src = source({ "foobar", "foo/" , "foo.txt" })
local exact_r = completion.matches(exact_src, "foo")
H.eq(texts(exact_r), "foo/,foobar,foo.txt", "exact foo/ comes first, then length order")
local ranked_r = completion.matches(exact_src, "foo", { ["foo.txt"] = 10, ["foobar"] = 5 })
H.eq(texts(ranked_r), "foo/,foo.txt,foobar", "exact first, then rank, then length")
H.eq(texts(completion.matches(exact_src, "foo")), "foo/,foobar,foo.txt", "rank may be nil")

local key_src = source({ "foobar", "foo" })
H.eq(texts(completion.matches(key_src, "foo", { foobar = 10 })), "foo,foobar",
  "exact field match wins over rank")

local prefixed_src = {
  category = "file",
  boundary = function(input) return #(input:match("^.*/") or "") end,
  candidates = function()
    return {
      { text = "init.lua", prefix = "lua/" },
      { text = "main.lua", prefix = "lib/" },
    }
  end,
}
H.eq(texts(completion.matches(prefixed_src, "l/in")), "lua/init.lua,lib/main.lua",
  "starts-with field beats full-text order across prefixes")
H.eq(texts(completion.matches(prefixed_src, "l/in", { ["lib/main.lua"] = 5 })),
  "lib/main.lua,lua/init.lua", "rank keys are full candidate texts")
local pref_r = completion.matches(prefixed_src, "l/in", { ["lib/main.lua"] = 5 })
H.eq(span_str(completion.spans(pref_r, pref_r.items[2])), "0:2", "spans are offsets into cand.text")

local sort_names = { "bbb", "a", "cc" }
H.eq(texts(completion.matches(source(sort_names), "")), "a,cc,bbb", "default sort is length")
H.eq(texts(completion.matches(source(sort_names, { sort = "alpha" }), "")), "a,bbb,cc", "alpha sort")
H.eq(texts(completion.matches(source(sort_names, { sort = "none" }), "")), "bbb,a,cc", "none sort")
H.eq(texts(completion.matches(source(sort_names, { sort = "none" }), "", { cc = 99 })),
  "bbb,a,cc", "rank is ignored for sort none")
H.eq(texts(completion.matches(source(sort_names, { sort = "alpha" }), "", { cc = 2, a = 1 })),
  "cc,a,bbb", "rank beats alpha order")

local case_src = source({ "area.txt", "README", "reader.lua" })
H.eq(texts(completion.matches(case_src, "rea")), "README,reader.lua,area.txt",
  "starts-with tier folds case when the field has no uppercase")
H.eq(texts(completion.matches(source({ "Foo", "foo" }), "foo")), "foo,Foo",
  "exact tier stays case-sensitive")
local dup = completion.matches(source({ { text = "bb", data = 1 }, { text = "aa" }, { text = "bb", data = 3 } }), "")
H.eq(texts(dup), "aa,bb,bb", "duplicate candidates stay")
H.eq(dup.items[2].data, 1, "duplicate candidates keep source order (first)")
H.eq(dup.items[3].data, 3, "duplicate candidates keep source order (second)")

---------------------------------------------------------------------------
-- spans
---------------------------------------------------------------------------

local function span_test(style, field, text, expected, label)
  local src = source({ text }, { styles = { style } })
  local r = completion.matches(src, field)
  H.eq(#r.items, 1, label .. ": matched")
  H.eq(span_str(completion.spans(r, r.items[1])), expected, label)
end

span_test("basic", "pre", "prefix", "0:3", "basic span")
span_test("substring", "fix", "prefix", "3:6", "substring span")
span_test("orderless", "foo oo", "foo", "0:3", "overlapping spans merge")
span_test("orderless", "ab cd", "abcd", "0:4", "adjacent spans merge")
span_test("orderless", "a c", "abc", "0:1,2:3", "gaps stay apart")
span_test("orderless", "foo", "XFOO", "1:4", "spans keep original offsets in lower-case text")
span_test("orderless", "~fé", "café", "2:5", "UTF-8 spans")
span_test("orderless", "foo !bar", "foo baz", "0:3", "excluded words give no spans")
span_test("partial", "e_c", "execute_command", "0:1,7:9", "partial spans its pieces")
span_test("partial", "d.l", "dired.lua", "0:1,5:7", "partial spans abbreviated pieces")
local empty_src = source({ "anything" }, { styles = { "orderless" } })
local empty_r = completion.matches(empty_src, "")
H.eq(#completion.spans(empty_r, empty_r.items[1]), 0, "empty field has no spans")

---------------------------------------------------------------------------
-- minibuffer: the live candidate list, selection, keys and the prompt label
---------------------------------------------------------------------------

local vars = require "vars"
local prompts = {}
local real_set_prompt = core.ui.set_prompt
core.ui.set_prompt = function(id, text, face)
  prompts[id] = text
  real_set_prompt(id, text, face)
end
local function prompt_text() return prompts[minibuffer.active().view.id] end

local result
local function ask(src, opts, label)
  opts = opts or {}
  opts.source = src
  result = "unset"
  commands.run(function() result = prompt.read(label or "Ask", opts) end)
end
local function input() return minibuffer.active().buf:text() end
local function selected() return require("completion_list").current() end

local function basic(names, extra)
  local src = source(names)
  src.styles = { "basic" }
  src.sort = "alpha"
  for k, v in pairs(extra or {}) do src[k] = v end
  return src
end

local main_buf, main_win = buffer.current(), window.current()
local lines = {}
for i = 1, 200 do lines[i] = "line " .. i end
H.set_text(table.concat(lines, "\n"), 0)

local fruit = source({ "apple", "apricot", "banana" }, { sort = "alpha" })

-- A session with a source lists without Tab; the label shows selected/count before its name.
ask(fruit, nil, "P1")
H.eq(input(), "")
H.eq(H.completions(), "apple\napricot\nbanana", "listed when it opens")
H.eq(H.selected(), nil, "the typed text is selected")
H.eq(prompt_text(), "-/3 P1: ", "typed text shows -")
H.eq(H.minibuffer(), "P1: ", "the session label itself is unchanged")
H.eq(completion_list.owner(), minibuffer.active())
local st = completion_list.state()
H.eq(st.index, 0)
H.eq(st.count, 3)
H.eq(st.first, 1)

-- Up/Down (C-p/C-n) select without changing the input and wrap through the typed text.
H.keys("down")
H.eq(H.selected(), "apple")
H.eq(input(), "", "moving does not edit the input")
H.eq(prompt_text(), "1/3 P1: ")
H.keys("C-n")
H.eq(H.selected(), "apricot")
H.eq(prompt_text(), "2/3 P1: ")
H.keys("down")
H.eq(H.selected(), "banana")
H.eq(prompt_text(), "3/3 P1: ")
H.keys("down")
H.eq(H.selected(), nil, "wraps to the typed text")
H.eq(prompt_text(), "-/3 P1: ")
H.keys("up")
H.eq(H.selected(), "banana", "wraps backwards to the last candidate")
H.keys("C-p")
H.eq(H.selected(), "apricot")
H.keys("C-p")
H.eq(H.selected(), "apple")
H.keys("C-p")
H.eq(H.selected(), nil, "back to the typed text")
H.keys("escape")
H.eq(result, nil)
H.eq(H.completions(), nil)

-- Non-empty field preselects the first candidate; Enter accepts the selected candidate.
ask(fruit, nil, "P2")
H.type("ap")
H.eq(input(), "ap")
H.eq(H.completions(), "apple\napricot")
H.eq(H.selected(), "apple", "first candidate preselected once the field is not empty")
H.eq(prompt_text(), "1/2 P2: ")
H.keys("down")
H.eq(H.selected(), "apricot")
H.eq(input(), "ap")
H.keys("enter")
H.eq(result, "apricot", "Enter accepts the selected candidate")
H.eq(minibuffer.active(), nil)
H.eq(H.completions(), nil)

-- Enter with the typed text selected (or with no match) accepts the typed text.
ask(fruit, nil, "P3")
H.keys("enter")
H.eq(result, "")
H.eq(H.completions(), nil)

-- preselect = "first": always the first candidate, also on an empty answer.
local first_src = basic({ "apple", "apricot", "banana" }, { preselect = "first" })
ask(first_src, nil, "F1")
H.eq(H.selected(), "apple")
H.eq(prompt_text(), "1/3 F1: ")
H.keys("enter")
H.eq(result, "apple", "empty answer takes the first candidate")

-- preselect = "prompt": always the typed text.
local prompt_src = basic({ "apple", "apricot" }, { preselect = "prompt" })
ask(prompt_src, nil, "F2")
H.keys("enter")
H.eq(result, "", "empty answer stays typed")
ask(prompt_src, nil, "F2")
H.type("ap")
H.eq(H.selected(), nil)
H.eq(prompt_text(), "-/2 F2: ")
H.keys("enter")
H.eq(result, "ap", "non-empty answer stays typed")

-- No match: no list, no message, 0/0, Enter takes the typed text for every preselect.
for _, item in ipairs({
  { nil, "N1" }, { "first", "N2" }, { "prompt", "N3" },
}) do
  local src = basic({ "apple" }, item[1] and { preselect = item[1] } or nil)
  ask(src, nil, item[2])
  H.type("zz")
  H.eq(H.completions(), nil, "no list for no match")
  H.eq(prompt_text(), "0/0 " .. item[2] .. ": ")
  H.keys("enter")
  H.eq(result, "zz", "Enter takes the typed text when nothing matches")
end
ask(source({}), nil, "N4")
H.eq(H.completions(), nil)
H.eq(prompt_text(), "0/0 N4: ")
H.keys("enter")
H.eq(result, "")

-- After an edit of the input the selection returns to the preselection.
ask(basic({ "apple", "apricot", "banana" }), nil, "E1")
H.type("a")
H.eq(H.completions(), "apple\napricot")
H.keys("down")
H.eq(H.selected(), "apricot")
H.type("p")
H.eq(input(), "ap")
H.eq(H.selected(), "apple", "edit resets the selection")
H.eq(prompt_text(), "1/2 E1: ")
H.keys("escape")

-- Editing the start of the input keeps the list and resets the selection.
local bang = basic({ "aab", "aac" })
ask(bang, nil, "E2")
H.type("a")
H.eq(H.completions(), "aab\naac")
H.keys("down")
H.eq(H.selected(), "aac")
H.keys("C-a")
H.type("a")
H.eq(input(), "aa")
H.eq(H.completions(), "aab\naac", "list follows the edit at the start")
H.eq(H.selected(), "aab", "and preselects the first candidate")
H.keys("enter")
H.eq(result, "aab")

-- Tab inserts the selected (else first) candidate and keeps the prompt open.
ask(fruit, nil, "T1")
H.type("ap")
H.keys("tab")
H.eq(input(), "apple")
H.eq(result, "unset", "still open")
H.ok(minibuffer.active())
H.eq(H.completions(), "apple")
H.eq(H.selected(), "apple")
local tab_buf = minibuffer.active().buf
local tab_gen = tab_buf.gen
H.keys("tab")
H.eq(input(), "apple")
H.eq(tab_buf.gen, tab_gen, "Tab does nothing when the text is already that")
H.keys("enter")
H.eq(result, "apple")

ask(fruit, nil, "T2")
H.type("ap")
H.keys("down")
H.eq(H.selected(), "apricot")
H.keys("tab")
H.eq(input(), "apricot", "selected candidate inserted")
H.ok(minibuffer.active())
H.keys("escape")

ask(fruit, nil, "T3")
H.keys("tab")
H.eq(input(), "apple", "typed text selected: Tab takes the first candidate")
H.ok(minibuffer.active())
H.keys("escape")

-- M-enter accepts the typed text as it is.
ask(fruit, nil, "T4")
H.type("ap")
H.keys("M-enter")
H.eq(result, "ap", "M-enter takes the typed text")
H.eq(minibuffer.active(), nil)

-- space and ? are ordinary text for every source.
ask(basic({ "apple", "apricot" }), nil, "T5")
H.type("a ?")
H.eq(input(), "a ?")
H.keys("escape")

-- File sources: Tab goes into a directory, Enter accepts it like any candidate;
-- M-backspace / C-backspace delete a component.
local files = {
  category = "file",
  boundary = function(t) return #(t:match("^.*/") or "") end,
  candidates = function(prefix)
    if prefix == "lua/" then return { { text = "cmd/" }, { text = "init.lua" } } end
    if prefix == "" then return { { text = "lua/" }, { text = "src/" } } end
    return {}
  end,
}
ask(files, nil, "File")
H.eq(H.completions(), "lua/\nsrc/")
H.keys("tab")
H.eq(input(), "lua/")
H.ok(minibuffer.active(), "Tab keeps the prompt open")
H.eq(H.completions(), "cmd/\ninit.lua")
H.keys("down")
H.eq(H.selected(), "cmd/")
H.keys("enter")
H.eq(result, "lua/cmd/", "a directory is accepted like any candidate")
H.eq(minibuffer.active(), nil)

ask(files, nil, "File2")
H.keys("tab tab")
H.eq(input(), "lua/cmd/")
H.keys("M-backspace")
H.eq(input(), "lua/")
H.ok(minibuffer.active())
H.eq(H.completions(), "cmd/\ninit.lua", "the list follows the deletion")
H.keys("C-/")
H.eq(input(), "lua/cmd/", "deletion is one undo step")
H.keys("C-backspace")
H.eq(input(), "lua/")
H.keys("C-backspace")
H.eq(input(), "")
H.keys("C-backspace")
H.eq(input(), "")
H.type("/a/b/tail")
H.keys("left left left left")
H.keys("M-backspace")
H.eq(input(), "/a/tail", "text after point stays")
H.eq(H.point(), 3)
H.keys("escape")

-- Backspace right after a "/" goes up a directory, elsewhere it deletes a character.
ask(files, nil, "File3")
H.type("lua/cmd/x")
H.keys("backspace")
H.eq(input(), "lua/cmd/")
H.keys("backspace")
H.eq(input(), "lua/")
H.eq(H.completions(), "cmd/\ninit.lua", "the list follows going up")
H.keys("C-/")
H.eq(input(), "lua/cmd/", "going up is one undo step")
H.keys("C-a C-k")
H.type("~/")
H.keys("backspace")
H.eq(input(), os.getenv("HOME"):match("^(.*/)[^/]+$"), "~/ goes to the folder above home")
H.keys("C-a C-k")
H.type("/")
H.keys("backspace")
H.eq(input(), "")
H.keys("escape")

ask(fruit, nil, "Word2")
H.type("one/")
H.keys("backspace")
H.eq(input(), "one", "only file prompts go up")
H.keys("escape")

ask(fruit, nil, "Word")
H.type("one/two three")
H.keys("M-backspace")
H.eq(input(), "one/two ")
H.keys("escape")

-- Candidates with a prefix are listed with it.
local differing = {
  category = "file",
  sort = "alpha",
  boundary = function(t) return #(t:match("^.*/") or "") end,
  candidates = function()
    return { { text = "a.lua", prefix = "lib/" }, { text = "b.lua", prefix = "lua/" } }
  end,
}
ask(differing, nil, "Pref")
H.eq(H.completions(), "lib/a.lua\nlua/b.lua")
H.keys("down")
H.eq(H.selected(), "a.lua", "selected candidate's text")
H.eq(H.completions(), "lib/a.lua\nlua/b.lua")
H.keys("down")
H.eq(H.selected(), "b.lua")
H.keys("escape")

-- History: M-p / M-n walk it; Up / Down select candidates.
ask(fruit, nil, "Hist")
H.type("banana")
H.keys("enter")
H.eq(result, "banana")
ask(fruit, nil, "Hist")
H.eq(H.completions(), "banana\napple\napricot", "history ranks the newest name first")
H.keys("down")
H.eq(input(), "")
H.eq(H.selected(), "banana", "Down selects, it does not walk history")
H.keys("M-p")
H.eq(input(), "banana")
H.keys("M-n")
H.eq(input(), "")
H.keys("escape")

-- M-v / C-v keep their ordinary command while no list is shown; the list takes them
-- while it is shown.
local keymap = require "keymap"
local paged = 0
keymap.bind(keymap.global, "C-v", function() paged = paged + 1 end)
keymap.bind(keymap.global, "M-v", function() paged = paged - 10 end)
ask(fruit, nil, "MV")
H.type("zz")
H.eq(H.completions(), nil)
H.keys("C-v M-v")
H.eq(paged, -9, "ordinary commands without a list")
H.keys("escape")
ask(fruit, nil, "MV2")
H.keys("down")
H.keys("C-v M-v")
H.eq(paged, -9, "the list takes them while shown")
H.keys("escape")
keymap.unbind(keymap.global, "C-v")
keymap.unbind(keymap.global, "M-v")

-- opts.keys still win over the completion keys.
local hits = {}
local function hit(k) return function() hits[#hits + 1] = k end end
ask(fruit, {
  keys = { tab = hit("tab"), enter = hit("enter"), down = hit("down"),
    ["M-enter"] = hit("M-enter"), ["C-v"] = hit("C-v"), ["M-v"] = hit("M-v") },
}, "K")
H.keys("down tab C-v M-v M-enter")
H.eq(table.concat(hits, ","), "down,tab,C-v,M-v,M-enter")
H.eq(input(), "")
H.ok(minibuffer.active())
H.keys("escape")

-- Without a source the keys are not completion keys; opts.complete keeps Tab.
result = "unset"
commands.run(function() result = prompt.read("Plain", { complete = function(t) return t .. "!" end }) end)
H.type("a b?")
H.keys("tab M-down M-enter")
H.eq(input(), "a b?!")
H.eq(H.completions(), nil)
H.keys("escape")

-- Exclusive prompts have no list.
commands.run(function() result = prompt.read("Ex", { source = fruit, exclusive = true }) end)
H.eq(H.completions(), nil, "exclusive: no list")
H.eq(prompts[minibuffer.active().view.id], "Ex: ", "no count prefix")
H.keys("escape")
H.eq(result, nil)

-- Paging: a page of candidates, wrapping at both ends; the selection stays visible.
vars.set("completion_count", 5)
local items = {}
for i = 1, 12 do items[i] = string.format("item%02d", i) end
local page_src = basic(items)
ask(page_src, nil, "Pg")
H.eq(H.completions(), "item01\nitem02\nitem03\nitem04\nitem05")
H.eq(prompt_text(), "-/12 Pg: ")
H.keys("C-v")
H.eq(H.completions(), "item06\nitem07\nitem08\nitem09\nitem10")
H.keys("C-v")
H.eq(H.completions(), "item01\nitem02\nitem03\nitem04\nitem05", "past the end wraps to the first page")
H.keys("M-v")
H.eq(H.completions(), "item08\nitem09\nitem10\nitem11\nitem12", "past the start wraps to the last page")
H.keys("M-v")
H.eq(H.completions(), "item03\nitem04\nitem05\nitem06\nitem07")
H.keys("M-v")
H.eq(H.completions(), "item01\nitem02\nitem03\nitem04\nitem05")
H.keys("M-v")
H.eq(H.completions(), "item08\nitem09\nitem10\nitem11\nitem12")
H.keys("M-<")
H.eq(H.selected(), "item01")
H.eq(H.completions(), "item01\nitem02\nitem03\nitem04\nitem05")
H.keys("C-v")
H.eq(H.completions(), "item06\nitem07\nitem08\nitem09\nitem10")
H.eq(H.selected(), "item06", "selection stays inside the visible part")
H.eq(prompt_text(), "6/12 Pg: ")
H.keys("M-v")
H.eq(H.completions(), "item01\nitem02\nitem03\nitem04\nitem05")
H.eq(H.selected(), "item05")
H.keys("M->")
H.eq(H.selected(), "item12")
H.eq(H.completions(), "item08\nitem09\nitem10\nitem11\nitem12")
H.keys("M-<")
H.eq(H.selected(), "item01")
H.keys("escape")

ask(page_src, nil, "Pg2")
H.keys("pagedown")
H.eq(H.completions(), "item06\nitem07\nitem08\nitem09\nitem10")
H.keys("pageup")
H.eq(H.completions(), "item01\nitem02\nitem03\nitem04\nitem05")
H.keys("escape")
vars.set("completion_count", 10)

-- on_select reports what Enter would take, once per change.
do
  local items12 = {}
  for i = 1, 12 do items12[i] = string.format("s%02d", i) end
  local sel_src = basic(items12)
  local seen = {}
  local function opts()
    return { on_select = function(text) seen[#seen + 1] = text end }
  end
  vars.set("completion_count", 5)
  ask(sel_src, opts(), "SelPage")
  H.eq(#seen, 1, "called once when the prompt opens")
  H.eq(seen[1], "", "initial answer is the typed text")
  H.keys("C-v")
  H.eq(#seen, 1, "paging without changing the answer does not call on_select")
  H.keys("down")
  H.eq(#seen, 2)
  H.eq(seen[2], "s01")
  H.keys("down")
  H.eq(#seen, 3, "once per change")
  H.eq(seen[3], "s02")
  H.keys("C-v")
  H.eq(#seen, 4)
  H.eq(seen[4], "s06", "paging clamps the selection and reports it once")
  H.keys("M-v")
  H.eq(#seen, 5)
  H.eq(seen[5], "s05")
  H.keys("escape")
  vars.set("completion_count", 10)

  ask(basic({ "h1", "h2" }), nil, "SelHist")
  H.type("h2")
  H.keys("enter")
  seen = {}
  ask(basic({ "h1", "h2" }), opts(), "SelHist")
  H.eq(#seen, 1)
  H.eq(seen[1], "")
  H.keys("M-p")
  H.eq(#seen, 2, "history change calls on_select once")
  H.eq(seen[2], "h2")
  H.keys("M-p")
  H.eq(#seen, 2, "no call when history does not change the answer")
  H.keys("M-n")
  H.eq(#seen, 3)
  H.eq(seen[3], "")
  H.keys("escape")
end

-- Nested prompts: the inner list replaces the outer one; closing it brings the outer
-- list back with its selection.
local outer_src = basic({ "outer1", "outer2" })
ask(outer_src, nil, "Outer")
H.eq(H.completions(), "outer1\nouter2")
H.keys("down down")
H.eq(H.selected(), "outer2")
H.eq(prompt_text(), "2/2 Outer: ")
local inner_result = "unset"
commands.run(function() inner_result = prompt.read("Inner", { source = basic({ "inner1", "inner2" }) }) end)
H.eq(minibuffer.depth(), 2)
H.eq(H.completions(), "inner1\ninner2", "inner list replaces the outer one")
H.keys("down")
H.eq(H.selected(), "inner1")
H.keys("escape")
H.eq(inner_result, nil)
H.ok(minibuffer.active())
H.eq(minibuffer.active().label, "Outer")
H.eq(H.completions(), "outer1\nouter2", "outer list returns")
H.eq(H.selected(), "outer2", "with its selection")
H.eq(prompt_text(), "2/2 Outer: ")
H.keys("enter")
H.eq(result, "outer2")
H.eq(H.completions(), nil)

ask(outer_src, nil, "Outer2")
H.keys("down")
H.eq(H.selected(), "outer1")
commands.run(function() inner_result = prompt.read("Inner", { source = fruit }) end)
H.keys("C-g")
H.eq(inner_result, nil)
H.ok(minibuffer.active())
H.eq(H.selected(), "outer1", "C-g of the inner prompt restores the outer selection")
H.keys("C-g")
H.eq(result, nil)
H.eq(H.completions(), nil)

-- Undo in the prompt updates the list and the selection.
ask(basic({ "apple", "apricot" }), nil, "Undo")
H.type("ap")
H.eq(H.completions(), "apple\napricot")
H.type("z")
H.eq(input(), "apz")
H.eq(H.completions(), nil)
for _ = 1, 3 do H.keys("C-/") end
H.eq(input(), "", "undo clears the input")
H.eq(H.completions(), "apple\napricot", "the list follows the undone text")
H.keys("escape")

-- A prompt opened from a split with tabs on and variable_pitch_mode leaves the window
-- layout, points and scroll as they were.
do
  local tabs = require "tabs"
  commands.run("tab_new")
  commands.run("split_window_right")
  commands.run("variable_pitch_mode")
  local v = H.view()
  v:set_point(main_buf:line_to_byte(60))
  window.sync_all()
  v.scroll_line = 40
  v.follow = false
  window.sync_all()
  local function snapshot()
    window.sync_all()
    local out = { selected = window.current(), tabs = tabs.count() }
    for i, w in ipairs(window.list()) do
      local wv = w.view
      out[i] = {
        win = w, buf = wv.buf, point = wv:point(), scroll = wv.scroll_line,
        scroll_x = wv.scroll_x,
        rect = w.rect and { x = w.rect.x, y = w.rect.y, w = w.rect.w, h = w.rect.h },
      }
    end
    return out
  end
  local function unchanged(before, what)
    window.sync_all()
    H.eq(H.completions(), nil, what .. ": list gone")
    H.eq(#window.list(), #before, what .. ": window count")
    H.ok(window.current() == before.selected, what .. ": selected window")
    H.eq(tabs.count(), before.tabs, what .. ": tabs")
    for i, w in ipairs(window.list()) do
      local b = before[i]
      H.ok(w == b.win and w.view.buf == b.buf, what .. ": window " .. i)
      H.eq(w.view:point(), b.point, what .. ": point " .. i)
      H.eq(w.view.scroll_line, b.scroll, what .. ": scroll " .. i)
      H.eq(w.view.scroll_x, b.scroll_x, what .. ": scroll_x " .. i)
      H.eq(w.rect.x, b.rect.x, what .. ": rect x " .. i)
      H.eq(w.rect.y, b.rect.y, what .. ": rect y " .. i)
      H.eq(w.rect.w, b.rect.w, what .. ": rect w " .. i)
      H.eq(w.rect.h, b.rect.h, what .. ": rect h " .. i)
    end
  end
  local before = snapshot()
  ask(fruit, nil, "Split")
  H.ok(H.completions(), "listed in the split tab")
  H.keys("down down")
  H.keys("C-g")
  unchanged(before, "split")
  ask(fruit, nil, "Split")
  H.keys("enter")
  unchanged(before, "split enter")
  commands.run("variable_pitch_mode")
  tabs.close()
  window.delete_others()
  H.keys("C-g")
  window.sync_all()
end

-- A keyboard macro that uses M-x with Down and Enter replays through the list.
do
  local macro = require "cmd.macro"
  macro.SLICE_MS = math.huge
  local hits = 0
  commands.define("zz_macro_mmm", function() hits = hits + 1 end, "Macro test command one")
  commands.define("zz_macro_nnn", function() hits = hits + 1 end, "Macro test command two")
  H.keys("f3")
  H.keys("M-x")
  H.type("zz_macro_")
  H.eq(H.completions(), "zz_macro_mmm\nzz_macro_nnn")
  H.keys("down")
  H.eq(H.selected(), "zz_macro_nnn")
  H.keys("enter")
  H.keys("f4")
  H.eq(hits, 1, "recorded M-x Down Enter")
  H.keys("C-x e")
  H.eq(hits, 2, "replayed through the list")
end

core.ui.set_prompt = real_set_prompt
H.eq(commands.busy(), false)
