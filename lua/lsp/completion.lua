-- lsp.completion: the "lsp" source of the completion popup (lua/completion_popup.lua).
--
-- It takes part where a language server of the buffer can complete: at a word, and right
-- after one of the server's trigger characters (".", "->", "::" ...), which open the popup
-- with nothing typed. It asks when the popup opens; further letters only filter the answer,
-- except after an incomplete one. Nothing waits for the server: the words of the buffers
-- are there at once and the server's items join when they arrive, which then replace the
-- words they offer too.
--
-- An answer of more than SLICE items is joined in an event of its own, after the one that
-- decoded it.
--
-- A candidate shows the label (with labelDetails), the kind and the detail; deprecated ones
-- are dimmed. Documentation is that of the item, asked for with completionItem/resolve when
-- the server resolves. Taking one applies its textEdit (InsertReplaceEdit: the insert
-- range), insertText or label and its additionalTextEdits in one undo step. When those may
-- still be missing they are asked for and added when the answer comes within RESOLVE_MS and
-- the text has not changed since. Snippets are not supported; one sent anyway is inserted
-- as plain text with point at its first stop.
local core = require "core"
local echo = require "echo"
local json = require "json"
local lsp = require "lsp"
local popup = require "completion_popup"
local text = require "lsp.text"
local timer = require "timer"
local undo = require "undo"
local words = require "completion_words"

local M = {}

local METHOD = "textDocument/completion"
local RESOLVE = "completionItem/resolve"
local RESOLVE_MS = 500
local SLICE = 1000

local KINDS = {
  "text", "method", "fn", "ctor", "field", "var", "class", "iface", "module", "prop", "unit",
  "value", "enum", "kw", "snip", "color", "file", "ref", "dir", "member", "const", "struct",
  "event", "op", "type",
}

local function str(x) return type(x) == "string" and x or nil end
local function tbl(x) return type(x) == "table" and x ~= json.null and x or nil end

-- The clients of buf that can be asked, a starting one included.
local function completing(buf)
  local list = lsp.clients(buf)
  for i = 1, #list do
    local c = list[i]
    if c.state == "starting" or (c.state == "ready" and c:supports(METHOD)) then return list end
  end
end

-- The trigger character of one of `list` that ends at pos. ">" and ":" count only as the
-- second half of "->" and "::", "." not after a number.
local function trigger(list, buf, pos)
  if pos == 0 then return nil end
  local from = math.max(0, pos - 2)
  local before = buf:read(from, pos - from)
  local ch = before:sub(-1)
  if ch == ">" and before ~= "->" then return nil end
  if ch == ":" and before ~= "::" then return nil end
  if ch == "." and before:find("^%d") then return nil end
  if ch:find("^[%s%w_]") then return nil end
  for i = 1, #list do
    local provider = tbl(list[i].capabilities and list[i].capabilities.completionProvider)
    for _, t in ipairs(provider and tbl(provider.triggerCharacters) or {}) do
      if t == ch then return ch end
    end
  end
end

---------------------------------------------------------------------------
-- Items
---------------------------------------------------------------------------

local function range_of(text_edit) return text_edit.range or text_edit.insert end

local function deprecated(item)
  if item.deprecated == true then return true end
  for _, tag in ipairs(tbl(item.tags) or {}) do
    if tag == 1 then return true end
  end
  return false
end

-- Appends the candidates of one server's answer. `at` = { buf, start, character }: where the
-- word starts, in the server's units.
local function convert(out, result, c, at)
  local items = tbl(result.items) or result
  for i = 1, #items do
    local item = items[i]
    local label = str(item.label)
    if label then
      label = label:match("^%s*(.*)$")
      local extra = tbl(item.labelDetails)
      local shown = extra and str(extra.detail) and label .. extra.detail or label
      local cand = {
        text = shown,
        match = str(item.filterText) or label,
        kind = KINDS[item.kind],
        detail = str(item.detail) or extra and str(extra.description),
        deprecated = deprecated(item),
        preselect = item.preselect == true,
        order = str(item.sortText) or label,
        commit = tbl(item.commitCharacters),
        item = item,
        client = c,
      }
      local te = tbl(item.textEdit)
      if te then
        local from = range_of(te).start
        if from.character ~= at.character then
          cand.from = text.offset(at.buf, from.line, from.character, c.encoding)
        end
      end
      out[#out + 1] = cand
    end
  end
end

-- "${1:name}" -> name, "$0" -> nothing; returns the text and the byte offset of the first
-- stop (nil without one).
function M.plain_snippet(s)
  local out, i, n, stop, first = {}, 1, #s, nil, math.huge
  local length = 0
  local function add(piece)
    out[#out + 1] = piece
    length = length + #piece
  end
  local function mark(number)
    number = tonumber(number)
    if number == 0 then number = 1e9 end -- the final stop, when there is no other
    if number < first then first, stop = number, length end
  end
  local depth = 0
  while i <= n do
    local ch = s:sub(i, i)
    local escaped = ch == "\\" and s:match("^[$}\\]", i + 1)
    local number, after = s:match("^%$(%d+)()", i)
    if not number then number, after = s:match("^%${(%d+)}()", i) end
    if escaped then
      add(escaped)
      i = i + 2
    elseif number then
      mark(number)
      i = after
    elseif s:find("^%${%d+:", i) then
      number, after = s:match("^%${(%d+):()", i)
      mark(number)
      depth, i = depth + 1, after
    elseif s:find("^%${%d+|", i) then
      local choice
      number, choice, after = s:match("^%${(%d+)|([^,|]*)[^}]*}()", i)
      mark(number or 0)
      add(choice or "")
      i = after or n + 1
    elseif ch == "}" and depth > 0 then
      depth, i = depth - 1, i + 1
    else
      add(ch)
      i = i + 1
    end
  end
  return table.concat(out), stop
end

local function documentation(item)
  local doc = item.documentation
  local value, markdown = str(doc), false
  if tbl(doc) then value, markdown = str(doc.value), doc.kind == "markdown" end
  if not value then return nil end
  if markdown then
    value = value:gsub("\r", ""):gsub("```[^\n]*\n?", ""):gsub("\\(%p)", "%1")
  end
  return (value:gsub("^%s+", ""):gsub("%s+$", ""))
end

---------------------------------------------------------------------------
-- Resolve
---------------------------------------------------------------------------

local function resolves(c)
  return c.state == "ready" and c:supports(RESOLVE)
end

-- Asks for the rest of cand's item once; calls fn() when it is there.
local function resolve(cand, fn)
  if cand.resolved then return fn() end
  if cand.waiting then
    cand.waiting[#cand.waiting + 1] = fn
    return
  end
  cand.waiting = { fn }
  local function answer(err, item)
    local waiting = cand.waiting
    cand.waiting = nil
    if err or not tbl(item) then return end
    cand.resolved = true
    for k, v in pairs(item) do cand.item[k] = v end
    for i = 1, #waiting do waiting[i]() end
  end
  if not cand.client:request(RESOLVE, cand.item, answer, { timeout = RESOLVE_MS }) then
    cand.waiting = nil
  end
end

local function select(cand, ready)
  cand.doc = documentation(cand.item)
  if not resolves(cand.client) then return end
  resolve(cand, function()
    cand.doc = documentation(cand.item)
    ready()
  end)
end

---------------------------------------------------------------------------
-- Taking
---------------------------------------------------------------------------

local function add_later(buf, cand, mark)
  local gen, sent = buf.gen, cand.item.additionalTextEdits
  resolve(cand, function()
    local extra = tbl(cand.item.additionalTextEdits)
    if not extra or extra == sent or #extra == 0 then return end
    if not buf.alive or buf.gen ~= gen then
      echo.show("Completion: the text changed before " .. cand.match .. " could be imported")
      return
    end
    local ok, message = lsp.apply_text_edits(buf, extra, cand.client.encoding)
    if not ok then
      echo.error("Completion: " .. message)
      return
    end
    undo.amalgamate(buf, mark)
  end)
end

local function accept(at, cand)
  local buf, item, encoding = at.buf, cand.item, cand.client.encoding
  local te = tbl(item.textEdit)
  local start = at.start
  local finish = at.point
  if te then
    local r = range_of(te)
    start = text.offset(buf, r.start.line, r.start.character, encoding)
    local te_end = text.offset(buf, r["end"].line, r["end"].character, encoding)
    finish = math.max(at.point, te_end)
    if finish < start then finish = start end
  end
  local is_crlf = core.buf.crlf(buf.id)
  local new = te and te.newText or str(item.insertText) or str(item.label):match("^%s*(.*)$")
  if is_crlf then new = new:gsub("\r\n", "\n") end
  local stop
  if item.insertTextFormat == 2 then new, stop = M.plain_snippet(new) end

  local function position(pos)
    local line, character = text.position(buf, pos, encoding)
    return { line = line, character = character }
  end
  local edits = { { range = { start = position(start), ["end"] = position(finish) }, newText = new } }
  local shift = 0
  for _, extra in ipairs(tbl(item.additionalTextEdits) or {}) do
    edits[#edits + 1] = extra
    local from, to = extra.range.start, extra.range["end"]
    local s = text.offset(buf, from.line, from.character, encoding)
    local f = text.offset(buf, to.line, to.character, encoding)
    if f <= start then
      local etext = is_crlf and extra.newText:gsub("\r\n", "\n") or extra.newText
      shift = shift + #etext - (f - s)
    end
  end

  local mark = undo.mark(buf)
  -- Asked before the text changes, so that the server answers for what it saw.
  local later = #edits == 1 and not cand.resolved and resolves(cand.client)
  if later and not cand.waiting then resolve(cand, function() end) end
  local ok, message = lsp.apply_text_edits(buf, edits, encoding)
  if not ok then
    echo.error("Completion: " .. message)
    return
  end
  at.view:set_point(start + shift + (stop or #new))
  if later then add_later(buf, cand, mark) end
end

---------------------------------------------------------------------------
-- Source
---------------------------------------------------------------------------

local handle -- of the request under way

local function cancel()
  if handle then
    handle:cancel()
    handle = nil
  end
end

popup.register("lsp", {
  priority = 5,
  keep = true,
  supersedes = "words",
  range = function(buf, pos)
    local list = completing(buf)
    if not list then return nil end
    local start = words.word_start(buf, pos)
    if start < pos then
      local first = buf:read(start, 1):byte()
      if first >= 48 and first <= 57 then return nil end
    end
    if trigger(list, buf, start) then return start, math.huge end
    return start
  end,
  candidates = function(buf, start, pos, done, ctx)
    cancel()
    local context = { triggerKind = ctx.incomplete and 3 or 1 }
    local ch = start == pos and trigger(lsp.clients(buf), buf, pos)
    if ch then context = { triggerKind = 2, triggerCharacter = ch } end
    local all, incomplete = {}, false
    handle = lsp.request(buf, METHOD, function(c)
      local params = lsp.position_params(c, buf, pos)
      params.context = context
      return params
    end, function(result, c, pending)
      local function join()
        if tbl(result) and buf.alive then
          if result.isIncomplete == true then incomplete = true end
          local _, character = text.position(buf, start, c.encoding)
          convert(all, result, c, { buf = buf, character = character })
        end
        done(all, incomplete, pending > 0)
      end
      local items = tbl(result) and (tbl(result.items) or result)
      if items and #items > SLICE then
        timer.after(0, join)
      else
        join()
      end
    end)
    if not handle then return {} end
  end,
  cancel = cancel,
  select = select,
  accept = accept,
})

return M
