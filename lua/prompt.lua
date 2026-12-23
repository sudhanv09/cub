-- prompt: the 0.2 prompt API, a thin layer over the minibuffer (lua/minibuffer.lua).
--
-- API
--   prompt.read(label, opts) -> text|nil   only inside a command (it yields until answered;
--                                          raises outside a command); = minibuffer.read
--     opts.initial                 starting text
--     opts.complete(text) -> text  Tab completion (nil or the same text changes nothing)
--     opts.source                  completion source (lua/completion.lua): the live
--                                  candidate list under the prompt and its keys
--                                  (lua/minibuffer.lua)
--     opts.on_change(text, state)  after every edit of the text (incremental search); it may set
--                                  state.error = true to show the prompt in the error face
--                                  (reset to false before each call)
--     opts.on_select(text, state)  once when the prompt opens and whenever what Enter would
--                                  take changes: the selected candidate completed, or the
--                                  typed text when the typed text is selected (preview).
--                                  Third argument: the selected candidate or nil. Candidates
--                                  with the same text need different `id` fields to be told apart
--     opts.on_done(state)          when the prompt ends, accepted or not, before the window gets
--                                  the focus back; afterwards state.choice is the accepted
--                                  candidate, nil for typed text
--     opts.remember_input = true   the history keeps what was typed, not the candidate taken
--     opts.keys = { [key] = function(state) }   extra bindings (key notation, may override the
--                                  defaults); state = { text, error, label, accept(), cancel(),
--                                  older(), newer() }.
--                                  Assigning state.text replaces the text (on_change runs);
--                                  state.label changes the displayed label only.
--     opts.exclusive = true        single-key mode: no text editing, unbound keys ignored
--     The text is edited in the minibuffer with the ordinary editing commands. Enter accepts,
--     Escape / C-g cancel (nil), Up / Down (M-p / M-n) cycle through the history of this
--     label (state.older()/newer()); accepted non-empty text is added to it. The prompt "label: " is drawn before the
--     text and redrawn after every on_change call and opts.keys handler.
--   prompt.yes_no(label) -> bool          prompt "label (y/n): "; single answer y / n (either
--                                          case); Escape and C-g answer false; other keys are
--                                          ignored
--   prompt.active() -> bool               a minibuffer session is open
local minibuffer = require "minibuffer"

local M = {}

M.read = minibuffer.read

function M.yes_no(label)
  local answer = false
  local function yes(state)
    answer = true
    state.accept()
  end
  local function no(state) state.cancel() end
  minibuffer.read(label .. " (y/n)", {
    exclusive = true,
    keys = { y = yes, ["S-y"] = yes, n = no, ["S-n"] = no, escape = no, ["C-g"] = no },
  })
  return answer
end

function M.active() return minibuffer.active() ~= nil end

return M
