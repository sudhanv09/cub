-- completion: styles, step, word_step, the minibuffer keys and the *Completions* window.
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
-- word_step
---------------------------------------------------------------------------

local function word(names, input) return (completion.word_step(source(names), input)) end

local one = { "execute_extended_command" }
H.eq(word(one, "execute"), "execute_")
H.eq(word(one, "execute_ext"), "execute_extended_")
H.eq(word(one, "execute_extended_"), "execute_extended_command")
H.eq(word(one, "execute_extended_command"), "execute_extended_command")
H.eq(word(one, "e_e"), "execute_extended_", "partial input completes at most one more word")
H.eq(word(one, "e_c"), "execute_extended_command", "typed words are all completed")
H.eq(word(cmds, "exec"), "execute_")
H.eq(word(cmds, "execute"), "execute_")
H.eq(word({ "exit", "execute_x" }, "ex"), "ex_", "tries a delimiter when nothing can be added")
H.eq(word({ "exit", "exec" }, "ex"), "ex")
H.eq(word({ "a-b-c" }, "a"), "a-")
H.eq(word({ "init.lua" }, "in"), "init.")
H.eq(word(one, "nothing"), "nothing")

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
-- minibuffer
---------------------------------------------------------------------------

local prompts = {}
local real_set_prompt = core.ui.set_prompt
core.ui.set_prompt = function(id, text, face)
  prompts[id] = text
  real_set_prompt(id, text, face)
end
local function prompt_text() return prompts[minibuffer.active().view.id] end

local result
local function ask(src, opts)
  opts = opts or {}
  opts.source = src
  result = "unset"
  commands.run(function() result = prompt.read("Ask", opts) end)
end
local function input() return minibuffer.active().buf:text() end
local function listed() return completion_list.owner() == minibuffer.active() and H.completions() ~= nil end
local function check_current()
  local s = minibuffer.active()
  H.ok(view.current() == s.view, "minibuffer view stays current")
  H.ok(buffer.current() == s.buf, "minibuffer buffer stays current")
end
local function list_window()
  for _, w in ipairs(window.list()) do
    if w.view.buf.name == "*Completions*" then return w end
  end
end
-- The highlighted line of *Completions*, or nil.
local function highlighted()
  local b = buffer.get("*Completions*")
  local spans = decor.spans(b, "completions")
  if #spans == 0 then return nil end
  H.eq(#spans, 1)
  H.eq(spans[1].face, faces.id("completions_highlight"))
  return b:text():sub(spans[1].start + 1, spans[1].finish)
end

local main_buf, main_win = buffer.current(), window.current()
local lines = {}
for i = 1, 200 do lines[i] = "line " .. i end
H.set_text(table.concat(lines, "\n"), 0)

local fruit = source({ "apple", "apricot", "banana" })

-- tab: completes, lists, then walks
ask(fruit)
H.type("a")
H.keys("tab")
H.eq(input(), "ap")
H.eq(H.completions(), nil, "progress alone does not list")
H.keys("tab")
H.eq(H.completions(), "2 possible completions:\n\napple\napricot")
H.ok(listed())
check_current()
local lw = list_window()
H.ok(lw and lw ~= window.current(), "shown without selecting it")
H.ok(lw.view.buf.read_only)
H.ok(lw.view.buf.special)
H.ok(lw.rect.h < main_win.rect.h, "a short list takes less than half")
H.ok(lw.view:visible_lines() >= 4, "and every line fits")
H.eq(highlighted(), nil)
H.keys("tab")
H.eq(input(), "apple")
H.eq(highlighted(), "apple")
H.keys("tab")
H.eq(input(), "apricot", "tab keeps walking the frozen list")
H.keys("tab")
H.eq(input(), "apple", "and wraps")
H.eq(H.completions(), "2 possible completions:\n\napple\napricot")
check_current()

-- M-up / S-tab / M-down
H.keys("M-up")
H.eq(input(), "apricot")
H.keys("S-tab")
H.eq(input(), "apple")
H.keys("M-down")
H.eq(input(), "apricot")
H.eq(highlighted(), "apricot")

-- an edit recomputes the list and drops the highlight; nothing matching hides it
H.keys("C-a C-k")
H.ok(listed())
H.eq(H.completions(), "3 possible completions:\n\napple\napricot\nbanana")
H.eq(highlighted(), nil)
H.type("b")
H.eq(H.completions(), "1 possible completions:\n\nbanana")
check_current()
H.type("z")
H.eq(H.completions(), nil)
H.eq(#window.list(), 1)
check_current()
H.eq(prompt_text(), "Ask: ")

-- messages are echoed until the next key, apart from the prompt and the input
H.keys("tab")
H.eq(H.echo(), "[No match]")
H.eq(prompt_text(), "Ask: ")
H.eq(input(), "bz")
H.keys("left")
H.eq(H.echo(), "")
H.keys("M-down")
H.eq(H.echo(), "[No match]")
H.keys("M-enter")
H.ok(minibuffer.active(), "M-enter without candidates does nothing")
H.eq(input(), "bz")
H.keys("C-a C-k")
H.type("banana")
H.keys("tab")
H.eq(H.echo(), "[Sole completion]")
H.type("x")
H.eq(H.echo(), "")

-- history counts as an edit; tab to a unique completion hides the list
H.keys("C-a C-k M-down")
H.ok(listed())
H.type("ban")
H.keys("tab")
H.eq(input(), "banana")
H.eq(H.completions(), nil)
H.keys("enter")
H.eq(result, "banana")

-- M-down on a hidden list only shows it
ask(fruit)
H.keys("M-down")
H.ok(listed())
H.eq(input(), "")
H.keys("M-down M-down")
H.eq(input(), "apricot")
H.keys("enter")
H.eq(result, "apricot")
H.eq(H.completions(), nil)

-- M-enter: highlighted, else first; also with the list hidden
ask(fruit)
H.keys("M-enter")
H.eq(result, "apple")
ask(fruit)
H.type("ap")
H.keys("tab M-down M-down M-enter")
H.eq(result, "apricot")
H.eq(H.completions(), nil)

-- without `words`, space and ? are text
ask(fruit)
H.type("a ?")
H.eq(input(), "a ?")
H.keys("escape")
H.eq(result, nil)

-- words: space completes a word, ? toggles the list
local words = source(cmds, { words = true })
ask(words)
H.type("exec ")
H.eq(input(), "execute_")
H.type("ext ")
H.eq(input(), "execute_extended_")
H.type(" ")
H.ok(listed(), "space lists when it can add nothing")
H.eq(input(), "execute_extended_")
H.type("?")
H.eq(H.completions(), nil)
H.type("?")
H.eq(H.completions(), "2 possible completions:\n\nexecute_extended_command\nexecute_extended_other")
check_current()
H.keys("C-a C-k")
H.keys("space")
H.eq(input(), "e", "a real SPC key runs word_step too")
H.keys("escape")

-- M-v / C-v keep their ordinary command while no list is shown
local keymap = require "keymap"
local paged = 0
keymap.bind(keymap.global, "C-v", function() paged = paged + 1 end)
keymap.bind(keymap.global, "M-v", function() paged = paged - 10 end)
ask(fruit)
H.keys("C-v M-v")
H.eq(paged, -9)
H.keys("M-down C-v M-v")
H.eq(paged, -9, "the list takes them while shown")
H.keys("escape")
keymap.unbind(keymap.global, "C-v")
keymap.unbind(keymap.global, "M-v")

-- opts.keys overrides the completion keys
local hits = {}
local function hit(k) return function() hits[#hits + 1] = k end end
ask(words, { keys = { tab = hit("tab"), space = hit("space"), ["?"] = hit("?"), ["M-v"] = hit("M-v") } })
H.type(" ?")
H.keys("tab M-v")
H.eq(table.concat(hits, ","), "space,?,tab,M-v")
H.eq(input(), "")
H.keys("escape")

-- without a source the keys are not completion keys
result = "unset"
commands.run(function() result = prompt.read("Plain", { complete = function(t) return t .. "!" end }) end)
H.type("a b?")
H.keys("tab M-down M-enter")
H.eq(input(), "a b?!")
H.eq(H.completions(), nil)
H.keys("escape")

-- file sources: M-enter on a directory stays open, M-backspace deletes a component
local files = {
  category = "file",
  boundary = function(t) return #(t:match("^.*/") or "") end,
  candidates = function(prefix)
    if prefix == "lua/" then return { { text = "cmd/" }, { text = "init.lua" } } end
    return { { text = "lua/" }, { text = "src/" } }
  end,
}
ask(files)
H.keys("tab")
H.ok(listed())
H.keys("M-down M-enter")
H.eq(input(), "lua/")
H.ok(minibuffer.active())
H.eq(H.completions(), nil)
check_current()
H.keys("tab")
H.eq(H.completions(), "2 possible completions:\n\ncmd/\ninit.lua")
H.keys("M-down")
H.eq(input(), "lua/cmd/")
H.keys("M-backspace")
H.eq(input(), "lua/")
H.ok(listed(), "the list follows the deletion")
H.eq(H.completions(), "2 possible completions:\n\ncmd/\ninit.lua")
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

-- ignored for other categories: the ordinary word deletion
ask(fruit)
H.type("one/two three")
H.keys("M-backspace")
H.eq(input(), "one/two ")
H.keys("escape")

-- candidates with a prefix are listed with it
ask(differing)
H.keys("M-down")
H.eq(H.completions(), "2 possible completions:\n\nlib/init.lua\nlua/init.lua")
H.keys("M-down")
H.eq(input(), "lib/init.lua")
H.keys("M-down")
H.eq(input(), "lua/init.lua")
H.keys("escape")

-- refreshing keeps the window; an unchanged result is not rewritten
ask(fruit)
H.type("a")
H.keys("M-down")
local kept_win, kept_buf = list_window(), buffer.get("*Completions*")
local gen = kept_buf.gen
H.type("p")
H.ok(list_window() == kept_win and buffer.get("*Completions*") == kept_buf, "refreshed in place")
H.eq(kept_buf.gen, gen, "same lines are not rewritten")
H.type("r")
H.ok(list_window() == kept_win)
H.ok(kept_buf.gen ~= gen)
H.keys("escape")

-- paging, and the highlight stays visible
local many = {}
for i = 1, 100 do many[i] = string.format("item%03d", i) end
many = source(many)
local function shown_line(w, name)
  local b = w.view.buf
  local from = assert(b:text():find(name, 1, true))
  local line = b:byte_to_line(from - 1)
  return line >= w.view.scroll_line and line < w.view.scroll_line + w.view:visible_lines()
end
local point_before = view.current():point()
ask(many)
H.keys("M-down")
lw = list_window()
H.ok(math.abs(lw.rect.h - main_win.rect.h) <= 1, "a long list takes half")
local height = lw.view:visible_lines()
H.keys("C-v")
H.eq(lw.view.scroll_line, height)
check_current()
H.keys("M-v")
H.eq(lw.view.scroll_line, 0)
H.keys("M-v")
H.eq(lw.view.scroll_line, 102 - height, "wraps to the last page")
H.keys("C-v")
H.eq(lw.view.scroll_line, 0, "wraps to the first page")
for _ = 1, height + 3 do H.keys("M-down") end
H.ok(shown_line(lw, input()), "highlight scrolled into view")
H.ok(lw.view.scroll_line > 0)
for _ = 1, height + 3 do H.keys("M-up") end
H.eq(input(), "item100")
H.ok(shown_line(lw, "item100"))
H.keys("M-down")
H.eq(input(), "item001")
H.eq(lw.view.scroll_line, 0)
H.keys("C-g")
H.eq(view.current():point(), point_before)

---------------------------------------------------------------------------
-- windows come back
---------------------------------------------------------------------------

local function snapshot()
  window.sync_all()
  local out = { selected = window.current() }
  for i, w in ipairs(window.list()) do
    local v = w.view
    out[i] = { win = w, buf = v.buf, point = v:point(), scroll = v.scroll_line, scroll_x = v.scroll_x }
  end
  return out
end
local function restored(before, what)
  window.sync_all()
  H.eq(buffer.get("*Completions*"), nil, what .. ": list buffer killed")
  H.eq(#window.list(), #before, what .. ": window count")
  H.ok(window.current() == before.selected, what .. ": selection")
  H.ok(view.current() == before.selected.view, what .. ": current view")
  H.ok(buffer.current() == before.selected.view.buf, what .. ": current buffer")
  for i, w in ipairs(window.list()) do
    local b = before[i]
    H.ok(w == b.win and w.view.buf == b.buf, what .. ": window " .. i)
    H.eq(w.view:point(), b.point, what .. ": point " .. i)
    H.eq(w.view.scroll_line, b.scroll, what .. ": scroll " .. i)
    H.eq(w.view.scroll_x, b.scroll_x, what .. ": scroll_x " .. i)
  end
  for _, b in ipairs(buffer.list()) do H.ok(b.name ~= "*Completions*", what) end
end

local exits = {
  accept = function() H.keys("enter") end,
  ["C-g"] = function() H.keys("C-g") end,
  escape = function() H.keys("escape") end,
  abort = function() minibuffer.abort() end,
}

local function each_exit(layout)
  for name, leave in pairs(exits) do
    local before = snapshot()
    ask(many)
    H.keys("M-down M-down C-v")
    H.ok(listed(), layout .. " " .. name)
    check_current()
    leave()
    H.eq(minibuffer.active(), nil)
    restored(before, layout .. " " .. name)
  end
end

-- one window, point near the bottom of a full window: the split would scroll it
window.sync_all()
H.view():set_point(main_buf:line_to_byte(60))
window.sync_all()
H.view().scroll_line = 60 - H.view():visible_lines() + 1
H.view().follow = true
each_exit("one window")

-- a frame too small to split: the list borrows the only window
local real_split = window.split
window.split = function() error("Window too small to split") end
local before = snapshot()
ask(many)
H.keys("M-down")
H.eq(#window.list(), 1)
H.ok(window.current().view.buf.name == "*Completions*")
check_current()
H.keys("C-v")
check_current()
H.type("item1")
check_current()
H.type("zz")
H.eq(H.completions(), nil)
check_current()
H.keys("escape")
restored(before, "borrowed window")
each_exit("borrowed window")
window.split = real_split

-- two windows: the next one shows the list
local other = window.split("below")
local notes = buffer.new("notes")
window.set_buffer(other, notes)
require("edit").insert(notes, 0, table.concat(lines, "\n"), { undo = false })
window.sync_all()
other.view:set_point(notes:line_to_byte(150))
window.sync_all()
other.view:scroll(-40)
other.view:set_point(notes:line_to_byte(115))
window.sync_all()
ask(many)
H.keys("M-down")
H.ok(other.view.buf.name == "*Completions*")
H.eq(#window.list(), 2)
H.keys("escape")
each_exit("two windows")

-- closing the list window from the minibuffer drops the list
before = snapshot()
ask(many)
H.keys("M-down C-x 1")
H.eq(#window.list(), 1)
H.eq(H.completions(), nil)
H.eq(completion_list.owner(), nil)
check_current()
H.keys("M-down")
H.ok(listed(), "and it can be shown again")
H.keys("escape")
H.eq(H.completions(), nil)
H.eq(#window.list(), 1)

---------------------------------------------------------------------------
-- nesting and C-x b
---------------------------------------------------------------------------

before = snapshot()
ask(fruit)
local outer = minibuffer.active()
H.keys("M-down")
H.ok(listed())
local inner_result
commands.run(function() inner_result = prompt.read("Inner", { source = words }) end)
H.eq(minibuffer.depth(), 2)
H.eq(H.completions(), nil, "the outer list closes")
H.eq(#window.list(), #before)
check_current()
H.keys("M-down")
H.ok(listed())
H.keys("M-down M-enter")
H.eq(inner_result, "eval_current")
H.eq(H.completions(), nil)
H.ok(minibuffer.active() == outer)
check_current()
H.keys("M-down M-down")
H.eq(input(), "apple")
H.keys("enter")
H.eq(result, "apple")
restored(before, "nested")

-- *Completions* is never offered by C-x b
ask(many)
H.keys("M-down")
H.keys("enter")
local default = buffer.list()[2] or buffer.list()[1]
H.ok(default.name ~= "*Completions*")
H.keys("C-x b enter")
H.ok(buffer.current().name ~= "*Completions*")

core.ui.set_prompt = real_set_prompt
H.eq(commands.busy(), false)
