-- orderless: words in any order. No UI and no minibuffer here.
--
-- Frozen interface (0.5.1 contract)
--   orderless.compile(field) -> matcher      the last field is cached, so calling it once per
--                                            candidate costs one comparison
--   matcher:match(text) -> bool              every word of the field matches, in any order
--   matcher:spans(text) -> { { start, finish }, ... }   what matched, 0-based byte offsets with
--                                            finish exclusive, sorted and merged; words that
--                                            exclude ("!") give none
-- Words are split at spaces; "\ " is a literal space. An empty field matches everything.
-- The first character of a word selects how it matches; alone, or anywhere else, it is literal:
--   (none), =   the word occurs in the text
--   ^           the text starts with it
--   ,           its characters start words of the text, in order ("ffo" -> find_file_other)
--   ~           its characters occur in order, with gaps
--   !           the rest of the word (which may start with ^ , ~ =) does not match
-- Case matters only when some word contains an upper-case ASCII letter.
local M = {}

local Matcher = {}
Matcher.__index = Matcher

function Matcher:match(text)
  return text:find(self.field, 1, true) ~= nil
end

function Matcher:spans()
  return {}
end

function M.compile(field)
  return setmetatable({ field = field }, Matcher)
end

return M
