-- orderless: word splitting, prefixes, smart case, UTF-8 and spans.
jit.off()
local H = dofile("test/lua/helpers.lua")
local orderless = require "orderless"

local function m(field, text)
  return orderless.compile(field):match(text)
end

local function span_str(field, text)
  local spans = orderless.compile(field):spans(text)
  local out = {}
  for i, s in ipairs(spans) do out[i] = s[1] .. ":" .. s[2] end
  return table.concat(out, ",")
end

---------------------------------------------------------------------------
-- empty field, spaces, escaped space
---------------------------------------------------------------------------

H.ok(m("", ""), "empty field matches empty text")
H.ok(m("", "anything"), "empty field matches everything")
H.eq(span_str("", "anything"), "", "empty field has no spans")
H.ok(m("   ", "x"), "only spaces match everything")
H.ok(m(" foo ", "xfoo"), "leading and trailing spaces are ignored")
H.ok(m("  foo   bar  ", "bar xx foo"), "several spaces split words")
H.ok(not m("foo bar", "foo only"), "every word is required")

H.ok(m("foo\\ bar", "a foo bar b"), "escaped space is a literal space")
H.ok(not m("foo\\ bar", "a foobar b"), "escaped space is not a word separator")
H.eq(span_str("foo\\ bar", "xx foo bar yy"), "3:10", "escaped space span")
H.ok(m("\\ ", " "), "a lone escaped space matches a space")

---------------------------------------------------------------------------
-- literal matching and smart case
---------------------------------------------------------------------------

H.ok(m("a.b", "a.b"), "literal characters match themselves")
H.ok(not m("a.b", "axb"), "literal word is plain, not a pattern")
H.ok(not m("a+b", "aab"), "pattern characters are literal")
H.ok(m("(a)[1]", "x(a)[1]y"), "brackets are literal")
H.ok(m("%b", "x%b"), "percent-b is literal")
H.ok(m("foo", "FOO"), "lowercase field ignores ASCII case")
H.ok(m("Foo", "Foo"), "uppercase field matches exactly")
H.ok(not m("Foo", "FOO"), "uppercase field is case-sensitive")
H.ok(m("Foo", "xFoox"), "uppercase field matches its own case")
H.ok(not m("Foo", "foo"), "uppercase field does not ignore case")
H.ok(m("foo BAR", "BAR x foo"), "smart case applies to the whole field")

---------------------------------------------------------------------------
-- each prefix character: alone, doubled and with !
---------------------------------------------------------------------------

H.ok(m("=", "a=b"), "= alone is literal")
H.ok(not m("=", "ab"), "= alone does not match without a =")
H.ok(m("^", "a^b"), "^ alone is literal")
H.ok(not m("^", "ab"), "^ alone is not an anchor")
H.ok(m(",", "a,b"), ", alone is literal")
H.ok(not m(",", "ab"), ", alone does not match without a comma")
H.ok(m("~", "a~b"), "~ alone is literal")
H.ok(not m("~", "ab"), "~ alone does not match without a tilde")
H.ok(m("!", "a!b"), "! alone is literal")
H.ok(not m("!", "ab"), "! alone is not an exclusion")

H.ok(m("==", "a=b"), "== is a literal =")
H.ok(m("^^", "^start"), "^^ anchors a literal ^")
H.ok(not m("^^", "a^"), "^^ still anchors")
H.ok(m(",,", ",x"), ",, starts words with ,")
H.ok(not m(",,", "a,b"), ",, needs a word start")
H.ok(m("~~", "a~b"), "~~ subsequence of a ~")
H.ok(not m("~~", "ab"), "~~ needs a ~")
H.ok(m("!!", "abc"), "!! excludes a literal !")
H.ok(not m("!!", "a!b"), "!! rejects a !")

H.ok(m("!foo", "bar"), "! excludes a missing word")
H.ok(not m("!foo", "bar foo"), "! rejects a present word")
H.ok(m("!^foo", "xfoo"), "!^ excludes a prefix")
H.ok(not m("!^foo", "foox"), "!^ rejects a matching prefix")
H.ok(m("!=foo", "bar"), "!= excludes a literal word")
H.ok(not m("!=foo", "foo"), "!= rejects a matching literal")
H.ok(not m("!,abc", "a_b_c"), "!, excludes an initialism")
H.ok(m("!,abc", "a_b_x"), "!, accepts a non-initialism")
H.ok(not m("!~abc", "a_b_c"), "!~ excludes a subsequence")
H.ok(m("!~abc", "acb"), "!~ accepts a non-subsequence")
H.ok(not m("!^", "a^b"), "!^ excludes a literal ^")
H.ok(m("!^", "ab"), "!^ accepts text without ^")
H.ok(m("foo !bar", "foo baz"), "exclusion combines with a positive word")
H.ok(not m("foo !bar", "foo bar"), "exclusion rejects when rest matches")
H.ok(m("!foo bar", "bar"), "exclusion combines before a positive word")

---------------------------------------------------------------------------
-- ^, =, initialism
---------------------------------------------------------------------------

H.ok(m("^foo", "foobar"), "^ anchors at the start")
H.ok(not m("^foo", "xfoo"), "^ rejects a later occurrence")
H.ok(not m("^f", ""), "non-empty field rejects empty text")
H.ok(m("=foo", "bar foo"), "= is a literal occurrence")
H.ok(not m("=foo", "bar"), "= needs the word")
H.ok(m("a^b", "xa^by"), "a prefix character later in a word is literal")

H.ok(m(",ffo", "find_file_other"), "initialism starts words in order")
H.ok(not m(",ffo", "find_foo"), "initialism cannot reuse one word")
H.ok(m(",abc", "a_x_b_c"), "initialism skips words")
H.ok(not m(",abc", "abc"), "initialism needs distinct word starts")
H.ok(m(",ac", "a_b_c"), "initialism skips a word in the middle")
H.ok(m(",ab", "a-b"), "initialism after -")
H.ok(m(",ab", "a.b"), "initialism after .")
H.ok(m(",ab", "a/b"), "initialism after /")
H.ok(m(",ab", "a b"), "initialism after space")
H.ok(m(",ab", "a:b"), "initialism after :")
H.ok(not m(",ab", "a+b"), "initialism does not start words at +")
H.ok(m(",ab", "A_B"), "initialism ignores case for lowercase field")
H.ok(m(",Ab", "A_b"), "initialism honours case with uppercase field")
H.ok(not m(",Ab", "a_b"), "initialism rejects wrong case when sensitive")
H.eq(span_str(",abc", "a_x_b_c"), "0:1,4:5,6:7", "initialism spans its characters")
H.eq(span_str(",ac", "a_b_c"), "0:1,4:5", "initialism spans matched words only")

---------------------------------------------------------------------------
-- subsequence and UTF-8
---------------------------------------------------------------------------

H.ok(m("~abc", "a1b2c"), "~ matches characters in order")
H.ok(m("~abc", "abc"), "~ matches contiguous characters")
H.ok(not m("~abc", "acb"), "~ keeps order")
H.ok(not m("~abc", ""), "~ rejects missing characters")
H.ok(m("~é日", "xéy日"), "~ matches whole UTF-8 characters")
H.ok(m("~日本", "日x本"), "~ matches CJK characters in order")
H.ok(not m("~é", "e"), "~ does not match a byte or different character")
H.ok(not m("~é", "è"), "~ compares whole characters")
H.ok(not m("~Abc", "a_b_c"), "~ honours case when field has uppercase")

H.eq(span_str("~fé", "café"), "2:5", "UTF-8 spans merge adjacent characters")
H.eq(span_str("~日本", "x日本y"), "1:7", "CJK spans merge")
H.eq(span_str("~北日", "北本日"), "0:3,6:9", "CJK spans keep gaps")
H.eq(span_str("~é", "xé"), "1:3", "two-byte character span")

---------------------------------------------------------------------------
-- spans: merge, order, case and exclusion
---------------------------------------------------------------------------

H.eq(span_str("foo oo", "foo"), "0:3", "overlapping spans merge")
H.eq(span_str("ab cd", "abcd"), "0:4", "adjacent spans merge")
H.eq(span_str("a c", "abc"), "0:1,2:3", "separate spans stay separate")
H.eq(span_str("foo", "XFOO"), "1:4", "spans point into the original text")
H.eq(span_str("bar foo", "foo_bar"), "0:3,4:7", "spans are sorted across words")
H.eq(span_str("foo !bar", "foo baz"), "0:3", "excluded words give no spans")
H.eq(span_str("^foo", "foobar"), "0:3", "anchored word span")
H.eq(span_str("=oo", "foo"), "1:3", "= word span")
H.eq(span_str("foo", "nothing"), "", "no occurrences give no spans")
H.eq(span_str("^foo", "xfoo"), "", "unmatched prefix gives no spans")
H.eq(span_str("~abc", "acb"), "", "unmatched subsequence gives no spans")
H.eq(span_str(",abc", "abc"), "", "unmatched initialism gives no spans")
H.eq(span_str("foo\\ bar", "foo bar"), "0:7", "literal space span")

---------------------------------------------------------------------------
-- cache
---------------------------------------------------------------------------

local a = orderless.compile("foo")
local b = orderless.compile("foo")
H.ok(a == b, "same field reuses the compiled matcher")
H.ok(orderless.compile("bar") ~= a, "a new field compiles a new matcher")
local c = orderless.compile("foo")
H.ok(c ~= a and orderless.compile("foo") == c, "last field is cached again")
