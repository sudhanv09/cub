-- treesit: Tree-sitter integration layer.
--
-- Manages grammar attachment per major mode (spec.treesit), face id sync,
-- configuration vars (treesit_max_bytes, treesit_extra_load_path), one-shot
-- quiet messages for missing grammars / size limit / budget exhaustion, and
-- pause-before-retry scheduling after a parse hits its total budget.
local core = require "core"
local faces = require "faces"
local hooks = require "hooks"
local vars = require "vars"
local modes = require "modes"
local buffer = require "buffer"
local echo = require "echo"
local timer = require "timer"
local commands = require "commands"
local view = require "view"
local fold = require "fold"

local M = {}

local SYNTAX_CAPS = {
  "comment", "doc_comment", "keyword", "string", "escape", "number",
  "constant", "function", "builtin", "type", "variable", "parameter",
  "property", "operator", "punctuation", "module", "attribute", "tag", "label",
}

local MARKUP_CAPS = {
  heading = "heading",
  emphasis = "emphasis",
  strong = "strong",
  code = "code",
  link = "link",
}

vars.define("treesit_max_bytes", {
  default = 2 * 1024 * 1024,
  type = "integer",
  min = 0,
  doc = "Maximum buffer size in bytes for tree-sitter parsing (default 2 MB). Above this, text stays plain; 0 disables tree-sitter.",
})

vars.define("treesit_extra_load_path", {
  default = "",
  type = "string",
  doc = "Extra directory searched first for tree-sitter grammar shared libraries.",
})

local warned_missing = {}
local last_face_gen = -1
local last_max_bytes
local last_extra_path
local retry_timers = setmetatable({}, { __mode = "k" })

local function sync_config()
  local mb = vars.get("treesit_max_bytes")
  if mb ~= last_max_bytes then
    last_max_bytes = mb
    core.ts.set_max_bytes(mb)
  end
  local ep = vars.get("treesit_extra_load_path") or ""
  if ep ~= last_extra_path then
    last_extra_path = ep
    warned_missing = {}
    core.ts.set_extra_path(ep)
  end
end

function M.sync_faces()
  local fgen = faces.gen()
  if fgen == last_face_gen then return end
  last_face_gen = fgen
  for i = 1, #SYNTAX_CAPS do
    local cap = SYNTAX_CAPS[i]
    local fid = faces.id("syntax_" .. cap) or 0
    core.ts.set_face_id(cap, fid)
  end
  for cap, fname in pairs(MARKUP_CAPS) do
    local fid = faces.id(fname) or 0
    core.ts.set_face_id(cap, fid)
  end
end

local function drain_messages(buf)
  if buf and buf.id then
    local msg = core.ts.take_message(buf.id)
    if msg ~= "" then echo.show(msg) end
  end
  local gmsg = core.ts.take_message(0)
  if gmsg ~= "" then echo.show(gmsg) end
end

local function schedule_retry_if_needed(buf)
  if not buf or not buf.alive or not buf.id then return end
  if not core.ts.needs_retry(buf.id) then return end
  local prev = retry_timers[buf]
  if prev then timer.cancel(prev) end
  retry_timers[buf] = timer.after(500, function()
    retry_timers[buf] = nil
    if buf.alive and buf.id then
      core.ts.retry(buf.id)
      core.ts.step(4000)
      drain_messages(buf)
      core.ui.redraw()
    end
  end)
end

function M.attach(buf, lang)
  if not buf or not buf.alive or not buf.id then return nil, "invalid_buffer" end
  if not lang or lang == "" then return M.detach(buf) end
  sync_config()
  M.sync_faces()
  local ok, err = core.ts.attach(buf.id, lang)
  if not ok then
    if not warned_missing[lang] then
      warned_missing[lang] = true
      local status = core.ts.grammar_status(lang)
      if status == "abi" then
        echo.show("treesit: grammar '" .. lang .. "' has unsupported ABI version")
      elseif status == "symbol" then
        echo.show("treesit: grammar '" .. lang .. "' is missing tree_sitter_" .. lang)
      else
        echo.show("treesit: grammar '" .. lang .. "' not found; in init.lua: cub.use(\"treesit\", { grammars = { \""
          .. lang .. "\" } })")
      end
    end
    drain_messages(buf)
    buf.treesit_lang = nil
    return nil, err
  end
  buf.treesit_lang = lang
  drain_messages(buf)
  return true
end

function M.detach(buf)
  if not buf or not buf.id then return end
  local prev = retry_timers[buf]
  if prev then
    timer.cancel(prev)
    retry_timers[buf] = nil
  end
  if buf.alive then
    core.ts.detach(buf.id)
  end
  buf.treesit_lang = nil
end

function M.apply_mode(buf, mode_name)
  if not buf or not buf.alive then return end
  local spec = mode_name and modes.get_major(mode_name)
  if spec and spec.treesit then
    M.attach(buf, spec.treesit)
  elseif buf.treesit_lang then
    M.detach(buf)
  end
end

function M.reset_warnings()
  warned_missing = {}
end

hooks.add("major_mode_changed", function(buf, mode_name)
  M.apply_mode(buf, mode_name)
end)

hooks.add("buffer_killed", function(buf)
  local prev = retry_timers[buf]
  if prev then
    timer.cancel(prev)
    retry_timers[buf] = nil
  end
end)

hooks.add("post_event", function()
  sync_config()
  M.sync_faces()
  local buf = buffer.current()
  if buf and buf.treesit_lang then
    drain_messages(buf)
    schedule_retry_if_needed(buf)
  end
end)

-- Node motion helper used by cmd.sexp (0=fwd, 1=bwd, 2=up, 3=down).
function M.node_motion(buf, pos, kind)
  if not buf or not buf.treesit_lang or not buf.id then return nil end
  return core.ts.node_motion(buf.id, pos, kind)
end

-- Expand / contract region by syntax node.
local expand_stacks = setmetatable({}, { __mode = "k" })

commands.define("expand_region", function()
  local buf, v = buffer.current(), view.current()
  if not buf then return end
  local pt = v:point()
  local s, e = pt, pt
  if v.mark_active then
    local mk = v:mark()
    s, e = math.min(pt, mk), math.max(pt, mk)
  end
  local ns, ne
  if buf.treesit_lang then
    ns, ne = core.ts.node_expand(buf.id, s, e)
  else
    ns, ne = require("things").around(buf, s, e)
  end
  if not ns then return end
  local stack = expand_stacks[v]
  if not stack then
    stack = {}
    expand_stacks[v] = stack
  end
  stack[#stack + 1] = {
    buf = buf, gen = buf.gen, point = pt, mark = v:mark(), active = v.mark_active,
    s = ns, e = ne,
  }
  v:set_mark(ns)
  v:set_point(ne)
  v.mark_active = true
end, "Expand the region to the syntax node around it; without a grammar to the word, string, brackets, line ...")

commands.define("contract_region", function()
  local v = view.current()
  local buf = v.buf
  local stack = expand_stacks[v]
  if not stack or #stack == 0 then return end
  local prev = stack[#stack]
  local pt, mk = v:point(), v.mark_active and v:mark() or nil
  if prev.buf ~= buf or not buf or prev.gen ~= buf.gen or not v.mark_active
    or not mk or math.min(pt, mk) ~= prev.s or math.max(pt, mk) ~= prev.e
  then
    expand_stacks[v] = nil
    return
  end
  table.remove(stack)
  v:set_point(prev.point)
  if prev.mark ~= nil then v:set_mark(prev.mark) end
  v.mark_active = prev.active
  if #stack == 0 then expand_stacks[v] = nil end
end, "Contract the selected region to its previous expand_region state.")

commands.define("treesit_inspect", function()
  local buf, v = buffer.current(), view.current()
  if not buf or not buf.id then return end
  local text = core.ts.status_info(buf.id)
  if buf.treesit_lang then
    local ninfo = core.ts.node_info(buf.id, v:point())
    if ninfo ~= "" then text = text .. "\n" .. ninfo end
  end
  local ibuf
  for _, b in ipairs(buffer.list()) do
    if b.name == "*Treesit*" then ibuf = b; break end
  end
  if not ibuf then
    ibuf = buffer.new("*Treesit*")
  end
  local edit = require "edit"
  ibuf.read_only = false
  if ibuf:len() > 0 then edit.delete(ibuf, 0, ibuf:len()) end
  edit.insert(ibuf, 0, text)
  ibuf.read_only = true
  ibuf.saved_gen = ibuf.gen
  v:set_buffer(ibuf)
  buffer.set_current(ibuf)
  v:set_point(0)
end, "Inspect tree-sitter grammar, query diagnostics, and syntax node at point.")

-- Fold provider (priority 25: above delimiter=20 and indent=10, below marker=30).
fold.register_provider("treesit", {
  priority = 25,
  all_ranges = function(buf)
    if not buf or not buf.treesit_lang or not buf.id then return {} end
    return core.ts.fold_ranges(buf.id)
  end,
  range_at = function(buf, line)
    if not buf or not buf.treesit_lang or not buf.id then return nil end
    local ranges = core.ts.fold_ranges(buf.id)
    local best_s, best_e
    for i = 1, #ranges do
      local s, e = ranges[i][1], ranges[i][2]
      if s <= line and e >= line then
        if not best_s or (e - s) < (best_e - best_s) then
          best_s, best_e = s, e
        end
      end
    end
    if best_s then return best_s, best_e end
    return nil
  end,
})

M.sync_faces()

return M
