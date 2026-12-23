-- marginalia: notes beside completion candidates. No UI and no minibuffer here.
--
-- Frozen interface (0.5.1 contract)
--   marginalia.register(category, fn)
--       fn(cand, env) -> array of fields, or nil for no note
--       field: { text = string, face = name?, width = columns?, right = bool? }
--         width pads and cuts the field (right: aligned right); without it the text is as long
--         as it is. Fields are separated by two spaces.
--   marginalia.annotate(source, cand, env) -> { { text, face | nil }, ... } | nil
--       The note as segments whose texts join to one line of at most env.cols display columns,
--       cut on a character boundary with "…". Fields with a width line up between candidates.
--       source.annotate(cand, env), when present, replaces the annotator of source.category.
--       nil when completion_annotations is off, nothing is registered or the annotator failed.
--   env: { full = the input with cand inserted, cols = columns left for the note,
--          buf = the buffer the prompt was opened from }
-- Called for the visible candidates only, on every change of the list.
local M = {}

function M.register() end

function M.annotate()
  return nil
end

return M
