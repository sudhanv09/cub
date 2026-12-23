-- cmd.help: M-x, help-mode, *Help*, describe-*, where-is, apropos, lossage, and *Buffer List*.
--
-- Commands (bound in keymap presets, not here)
--   execute_extended_command   M-x     prompt for a command name with completion; preserves prefix_arg
--   describe_key               C-h k   read a key sequence and describe its binding in *Help*
--   describe_function          C-h f   describe a command in *Help*
--   describe_variable          C-h v   describe a variable in *Help* (including buffer-local override)
--   set_variable                       prompt for a variable and a new Lua value; validate and set
--   describe_face                      describe a named face in *Help*
--   list_faces                         list every face, each name drawn in its own face, in *Help*
--   describe_bindings          C-h b   list all active keybindings for the current buffer in *Help*
--   describe_mode              C-h m   describe the current buffer's major and minor modes in *Help*
--   where_is                   C-h w   echo the keybindings of a command
--   apropos_command            C-h a   search command names and docstrings; show matches in *Help*
--   view_lossage               C-h l   show recent keystrokes and commands in *Help*
--   list_buffers               C-x C-b list all open buffers in *Buffer List* (buffer-menu-mode)
--
-- Major modes
--   help-mode          read-only *Help* buffer: q quit, enter follow link, tab/S-tab cycle links
--   buffer-menu-mode   read-only *Buffer List*: enter visit, d mark delete, s mark save,
--                      u unmark, x execute marked saves then kills (confirming modified buffers),
--                      o visit in another window, g refresh, k kill immediately, q quit
local core = require "core"
local commands = require "commands"
local vars = require "vars"
local modes = require "modes"
local keymap = require "keymap"
local buffer = require "buffer"
local view = require "view"
local edit = require "edit"
local undo = require "undo"
local prompt = require "prompt"
local echo = require "echo"
local hooks = require "hooks"
local window = require "window"
local header_line = require "header_line"
local sources = require "completion_sources"
local faces = require "faces"
local format_value = require("cmd.eval").format_value

local M = {}

local HELP_BUF_NAME = "*Help*"
local MENU_BUF_NAME = "*Buffer List*"

---------------------------------------------------------------------------
-- Display, quit, and optional decoration helpers
---------------------------------------------------------------------------

local function apply_help_spans(buf, spans)
  local decor = package.loaded.decor
  if not decor then
    local ok, mod = pcall(require, "decor")
    if ok then decor = mod end
  end
  if decor and type(decor.set) == "function" then
    decor.set(buf, "help", spans)
  end
end

local function show_special_buffer(buf)
  local target_win = window.display_buffer(buf, { select = true })
  if target_win and target_win.view then
    target_win.view:set_point(0)
  end
  return target_win
end

local function quit_special_buffer()
  window.quit_window()
end

local function origin_buffer()
  local cur = buffer.current()
  if cur and cur.major_mode == "help-mode" and cur._help_prev_buf and cur._help_prev_buf.alive then
    return cur._help_prev_buf
  end
  return cur
end

local in_help_render = false

hooks.add("after_change", function(buf)
  if in_help_render or not buf or not buf._help_links then return end
  buf._help_links = nil
  local decor = package.loaded.decor
  if decor and type(decor.clear) == "function" then
    decor.clear(buf, "help")
  end
end)

---------------------------------------------------------------------------
-- Formatting helpers
---------------------------------------------------------------------------

local function format_type(spec)
  if spec == nil then return "any" end
  if type(spec) == "string" then return spec end
  if type(spec) == "table" then
    if spec.nullable ~= nil then
      return format_type(spec.nullable) .. " | nil"
    elseif spec.enum ~= nil then
      local items = {}
      for i = 1, #spec.enum do items[#items + 1] = format_value(spec.enum[i]) end
      return "enum(" .. table.concat(items, ", ") .. ")"
    elseif spec.integer ~= nil then
      local b = spec.integer
      return string.format("integer [%s..%s]", tostring(b.min or "-inf"), tostring(b.max or "inf"))
    elseif spec.number ~= nil then
      local b = spec.number
      return string.format("number [%s..%s]", tostring(b.min or "-inf"), tostring(b.max or "inf"))
    end
  end
  return format_value(spec)
end

local function first_line(doc)
  if type(doc) ~= "string" or doc == "" then return "" end
  return (doc:match("^([^\n]*)")) or ""
end

local function format_source_label(file, line)
  if not file or file == "" then return nil end
  local clean = file:gsub("^@", "")
  if line and line > 0 then
    return clean .. ":" .. tostring(line)
  end
  return clean
end

local function strip_at(path)
  if type(path) ~= "string" then return path end
  return (path:gsub("^@", ""))
end

local function mode_bindings_list(map)
  if not map or type(map.keys) ~= "table" then return {} end
  local out = {}
  local function walk(node, prefix)
    if type(node) ~= "table" or type(node.keys) ~= "table" then return end
    local ks = {}
    for k in pairs(node.keys) do ks[#ks + 1] = k end
    table.sort(ks)
    for i = 1, #ks do
      local k = ks[i]
      local v = node.keys[k]
      local full = prefix == "" and k or (prefix .. " " .. k)
      if type(v) == "table" then
        walk(v, full)
      else
        out[#out + 1] = { keys = full, cmd = v }
      end
    end
  end
  walk(map, "")
  return out
end

---------------------------------------------------------------------------
-- *Help* buffer builder
---------------------------------------------------------------------------

local function normalize_path(path)
  if type(path) ~= "string" then return path end
  local is_abs = path:sub(1, 1) == "/"
  local parts = {}
  for seg in path:gmatch("[^/]+") do
    if seg == ".." then
      if #parts > 0 and parts[#parts] ~= ".." then
        parts[#parts] = nil
      elseif not is_abs then
        parts[#parts + 1] = seg
      end
    elseif seg ~= "." then
      parts[#parts + 1] = seg
    end
  end
  local out = table.concat(parts, "/")
  if is_abs then return "/" .. out end
  return out == "" and "." or out
end

local function is_readable_file(path)
  local st = core.file.stat(path)
  return st ~= nil and not st.is_dir
end

local function resolve_source_path(source_file)
  if type(source_file) ~= "string" or source_file == "" then return nil end
  local raw = strip_at(source_file)
  local norm = normalize_path(raw)
  if is_readable_file(norm) then return norm end
  local root = vars.get("source_dir")
  if type(root) == "string" and root ~= "" and norm:sub(1, 1) ~= "/" then
    local joined = normalize_path(root .. "/" .. norm)
    if is_readable_file(joined) then return joined end
  end
  return nil
end

local function new_builder()
  local b = { parts = {}, pos = 0, spans = {}, links = {} }

  function b:add(text)
    if text == nil or text == "" then return end
    self.parts[#self.parts + 1] = text
    self.pos = self.pos + #text
  end

  function b:add_face(text, face)
    if text == nil or text == "" then return end
    local s = self.pos
    self:add(text)
    self.spans[#self.spans + 1] = { start = s, finish = self.pos, face = face }
  end

  function b:add_link(text, kind, target, line)
    if text == nil or text == "" then return end
    local s = self.pos
    self:add(text)
    self.spans[#self.spans + 1] = { start = s, finish = self.pos, face = "link" }
    self.links[#self.links + 1] = {
      start = s,
      finish = self.pos,
      kind = kind,
      target = target,
      line = line,
    }
  end

  function b:add_source_line(source_file, source_line)
    local label = format_source_label(source_file, source_line)
    if not label then return end
    local resolved = resolve_source_path(source_file)
    self:add("Defined in: ")
    if resolved then
      self:add_link(label, "source", resolved, source_line or 1)
    else
      self:add(label .. " (built-in)")
    end
    self:add("\n")
  end

  function b:add_bindings_table(rows)
    if #rows == 0 then
      self:add("  (none)\n")
      return
    end
    local key_w = 3
    for i = 1, #rows do
      if #rows[i].keys > key_w then key_w = #rows[i].keys end
    end
    local has_source = rows[1].source ~= nil
    local cmd_w = 7
    if has_source then
      for i = 1, #rows do
        local name = type(rows[i].cmd) == "string" and rows[i].cmd or tostring(rows[i].cmd)
        if #name > cmd_w then cmd_w = #name end
      end
    end
    for i = 1, #rows do
      local r = rows[i]
      self:add("  ")
      self:add_face(r.keys, "code")
      self:add(string.rep(" ", key_w - #r.keys + 2))
      if type(r.cmd) == "string" then
        self:add_link(r.cmd, "command", r.cmd)
        if has_source then
          self:add(string.rep(" ", cmd_w - #r.cmd + 2))
        end
      else
        local s = tostring(r.cmd)
        self:add(s)
        if has_source then
          self:add(string.rep(" ", cmd_w - #s + 2))
        end
      end
      if has_source then
        self:add(tostring(r.source))
      end
      self:add("\n")
    end
  end

  function b:text()
    return table.concat(self.parts)
  end

  return b
end

local function show_help(builder, orig_buf)
  local help_buf = buffer.get_or_create(HELP_BUF_NAME, { special = true, read_only = true })
  help_buf.special = true
  help_buf.read_only = true
  if help_buf.major_mode ~= "help-mode" then
    modes.set_major(help_buf, "help-mode")
  end
  if orig_buf and orig_buf ~= help_buf then
    help_buf._help_prev_buf = orig_buf
  end
  local narrow = package.loaded.narrow
  if narrow and narrow.widen then narrow.widen(help_buf) end
  local text = builder:text()
  in_help_render = true
  local ok, err = pcall(buffer.with_writable, help_buf, function()
    edit.replace(help_buf, 0, help_buf:len(), text, { undo = false, force = true })
  end)
  in_help_render = false
  if not ok then error(err, 0) end
  undo.reset(help_buf)
  help_buf._help_links = builder.links
  apply_help_spans(help_buf, builder.spans)
  show_special_buffer(help_buf)
  return help_buf
end

---------------------------------------------------------------------------
-- help-mode navigation and link following
---------------------------------------------------------------------------

local function open_source_link(path, line)
  if not path or path == "" then return end
  local norm = normalize_path(path)
  local target = buffer.find_by_path(norm) or buffer.find_by_path(path)
  if not target then
    local buf = buffer.new()
    local ok, err = buf:load(norm)
    if not ok then
      buffer.kill(buf)
      echo.error("Cannot open source " .. norm .. ": " .. tostring(err))
      return
    end
    target = buf
  end
  local v = view.current()
  if v then v:set_buffer(target) end
  buffer.set_current(target)
  local target_line = math.max(0, math.min((line or 1) - 1, math.max(0, target:line_count() - 1)))
  if v then
    v:set_point(target:line_to_byte(target_line))
  end
end

commands.define("help_quit", function()
  local buf = buffer.current()
  if not buf or (buf.major_mode ~= "help-mode" and buf.major_mode ~= "buffer-menu-mode") then
    echo.show("Not in a help or menu buffer")
    return
  end
  quit_special_buffer()
end, "Close the current help or menu buffer")

commands.define("help_follow", function()
  local buf = buffer.current()
  local v = view.current()
  if not buf or not v or not buf._help_links then return end
  local pos = v:point()
  for i = 1, #buf._help_links do
    local link = buf._help_links[i]
    if pos >= link.start and pos < link.finish then
      if link.kind == "command" then
        return commands.run("describe_function", link.target)
      elseif link.kind == "variable" then
        return commands.run("describe_variable", link.target)
      elseif link.kind == "mode" then
        return commands.run("describe_mode", link.target)
      elseif link.kind == "source" then
        open_source_link(link.target, link.line)
        return
      end
    end
  end
  echo.show("No link at point")
end, "Follow the help link under point")

commands.define("help_next_link", function()
  local buf = buffer.current()
  local v = view.current()
  local links = buf and buf._help_links
  if not links or #links == 0 then
    echo.show("No links in buffer")
    return
  end
  local pos = v:point()
  for i = 1, #links do
    if links[i].start > pos then
      v:set_point(links[i].start)
      return
    end
  end
  v:set_point(links[1].start)
end, "Jump to the next link in *Help*")

commands.define("help_prev_link", function()
  local buf = buffer.current()
  local v = view.current()
  local links = buf and buf._help_links
  if not links or #links == 0 then
    echo.show("No links in buffer")
    return
  end
  local pos = v:point()
  for i = #links, 1, -1 do
    if links[i].start < pos then
      v:set_point(links[i].start)
      return
    end
  end
  v:set_point(links[#links].start)
end, "Jump to the previous link in *Help*")

local help_map = keymap.new()
keymap.bind(help_map, "q", "help_quit")
keymap.bind(help_map, "enter", "help_follow")
keymap.bind(help_map, "tab", "help_next_link")
keymap.bind(help_map, "S-tab", "help_prev_link")

modes.define_major("help-mode", {
  label = "Help",
  keymap = help_map,
  doc = "Major mode for viewing help and documentation buffers. Press Enter on a link to follow it, Tab/S-Tab to move between links, or q to quit.",
})

---------------------------------------------------------------------------
-- M-x (execute_extended_command)
---------------------------------------------------------------------------

commands.define("execute_extended_command", function()
  local saved_prefix = commands.prefix_arg
  local name = prompt.read("M-x", { source = sources.commands() })
  if name == nil or name == "" then return end
  if not commands.get(name) then
    echo.error("Unknown command: " .. name)
    return
  end
  commands.run_after(name, saved_prefix)
end, "Read a command name and execute it, preserving any prefix argument")

---------------------------------------------------------------------------
-- describe-*, where-is, apropos-command, view-lossage
---------------------------------------------------------------------------

commands.define("describe_key", function()
  local orig_buf = buffer.current()
  echo.show("Describe key: ")
  local seq, binding, owner = keymap.read_key_sequence()
  if seq == nil then return end
  if binding == nil then
    echo.show(seq .. " is undefined")
    return
  end
  local b = new_builder()
  b:add_face(seq, "heading")
  b:add(" runs the command ")
  if type(binding) == "string" then
    b:add_link(binding, "command", binding)
  else
    b:add(tostring(binding))
  end
  b:add("\n\n")
  b:add("Map: " .. tostring(owner or "unknown") .. "\n")
  if type(binding) == "string" then
    local keys = keymap.where_is(binding, orig_buf)
    b:add("Bound on: ")
    if #keys > 0 then
      b:add_face(table.concat(keys, ", "), "code")
    else
      b:add("Not bound")
    end
    b:add("\n")
    local info = commands.get(binding)
    if info then
      b:add_source_line(info.source_file, info.source_line)
      b:add("\n")
      b:add((info.doc and info.doc ~= "" and info.doc or "No documentation.") .. "\n")
    end
  end
  show_help(b, orig_buf)
end, "Display documentation for the command bound to a key sequence")

commands.define("describe_function", function(name)
  local orig_buf = origin_buffer()
  if name == nil then
    name = prompt.read("Describe command", { source = sources.commands() })
    if name == nil or name == "" then return end
  end
  local info = commands.get(name)
  if not info then
    echo.error("Unknown command: " .. name)
    return
  end
  local keys = keymap.where_is(name, orig_buf)
  local b = new_builder()
  b:add_face(name, "heading")
  b:add("\n\n")
  b:add("Keybindings: ")
  if #keys > 0 then
    b:add_face(table.concat(keys, ", "), "code")
  else
    b:add("Not bound")
  end
  b:add("\n")
  b:add_source_line(info.source_file, info.source_line)
  b:add("\n")
  b:add((info.doc and info.doc ~= "" and info.doc or "No documentation.") .. "\n")
  show_help(b, orig_buf)
end, "Display documentation for a named command in *Help*")

commands.define("describe_variable", function(name)
  local orig_buf = origin_buffer()
  if name == nil then
    name = prompt.read("Describe variable", { source = sources.variables() })
    if name == nil or name == "" then return end
  end
  local info = vars.info(name)
  if not info then
    echo.error("Unknown variable: " .. name)
    return
  end
  local b = new_builder()
  b:add_face(name, "heading")
  b:add("\n\n")
  b:add("Value:        " .. format_value(info.value) .. "\n")
  if info.buffer_local and orig_buf and orig_buf.locals and orig_buf.locals[name] ~= nil then
    b:add("Local value:  " .. format_value(orig_buf.locals[name]) .. " (in " .. orig_buf.name .. ")\n")
  end
  b:add("Default:      " .. format_value(info.default) .. "\n")
  b:add("Type:         " .. format_type(info.type) .. "\n")
  b:add("Buffer-local: " .. (info.buffer_local and "yes" or "no") .. "\n")
  b:add_source_line(info.source_file, info.source_line)
  b:add("\n")
  b:add((info.doc and info.doc ~= "" and info.doc or "No documentation.") .. "\n")
  show_help(b, orig_buf)
end, "Display documentation and current value of a variable in *Help*")

local function face_color_attr(v)
  if v == nil then return "(default)" end
  return string.format("0x%06x", v)
end

commands.define("set_variable", function(name)
  if name == nil then
    name = prompt.read("Set variable", { source = sources.variables() })
    if name == nil or name == "" then return end
  end
  local info = vars.info(name)
  if not info then
    echo.error("Unknown variable: " .. name)
    return
  end
  local text = prompt.read("Set " .. name .. " (currently " .. format_value(info.value) .. ") to")
  if text == nil then return end
  local fn, cerr = loadstring("return " .. text, "=set_variable")
  if not fn then
    echo.error(cerr)
    return
  end
  local ok, value = pcall(fn)
  if not ok then
    echo.error(tostring(value))
    return
  end
  local set_ok, serr = vars.set(name, value)
  if not set_ok then
    echo.error("Cannot set " .. name .. ": " .. tostring(serr))
    return
  end
  echo.show("Set " .. name .. " to " .. format_value(value))
end, "Prompt for a variable, parse a Lua value expression, validate and set it")

local function face_candidates()
  local out = {}
  local list = faces.list()
  for i = 1, #list do out[i] = list[i].name end
  return out
end

commands.define("describe_face", function(name)
  local orig_buf = origin_buffer()
  if name == nil then
    name = prompt.read("Describe face", { source = sources.names(face_candidates) })
    if name == nil or name == "" then return end
  end
  local info = faces.get(name)
  if not info then
    echo.error("Unknown face: " .. name)
    return
  end
  local spec = info.spec or {}
  local b = new_builder()
  b:add_face(info.name, info.name)
  b:add("\n\n")
  b:add("Id:              " .. tostring(info.id) .. "\n")
  b:add("Foreground:      " .. face_color_attr(spec.fg) .. "\n")
  b:add("Background:      " .. face_color_attr(spec.bg) .. "\n")
  b:add("Underline:       " .. (spec.underline == "wavy" and "wavy" or spec.underline and "yes" or "no") .. "\n")
  b:add("Underline color: " .. face_color_attr(spec.ul_color) .. "\n")
  b:add("Inverse:         " .. (spec.inverse and "yes" or "no") .. "\n")
  b:add("Extend:          " .. (spec.extend and "yes" or "no") .. "\n")
  b:add("Inherit:         " .. (spec.inherit or "(none)") .. "\n")
  if info.theme then b:add("Set by theme:    " .. info.theme .. "\n") end
  b:add_source_line(info.source_file, info.source_line)
  b:add("\n")
  b:add((info.doc and info.doc ~= "" and info.doc or "No documentation.") .. "\n")
  show_help(b, orig_buf)
end, "Display the attributes, source and documentation of a named face in *Help*")

commands.define("list_faces", function()
  local orig_buf = origin_buffer()
  local list = faces.list()
  local name_w = 0
  for i = 1, #list do
    if #list[i].name > name_w then name_w = #list[i].name end
  end
  local b = new_builder()
  b:add_face("Faces", "heading")
  b:add("\n\n")
  if #list == 0 then
    b:add("  (none)\n")
  else
    for i = 1, #list do
      local f = list[i]
      b:add_face(f.name, f.name)
      b:add(string.rep(" ", name_w - #f.name + 2))
      b:add(string.format("%3d", f.id))
      b:add("  ")
      b:add((f.doc and f.doc ~= "" and first_line(f.doc) or ""))
      b:add("\n")
    end
  end
  show_help(b, orig_buf)
end, "List all faces with each name drawn in its own face in *Help*")

commands.define("describe_bindings", function()
  local orig_buf = origin_buffer()
  local bindings = keymap.active_bindings(orig_buf)
  local b = new_builder()
  b:add_face("Active Keybindings", "heading")
  if orig_buf then
    b:add(" (" .. orig_buf.name .. ")")
  end
  b:add("\n\n")
  b:add_bindings_table(bindings)
  show_help(b, orig_buf)
end, "Display all active keybindings for the current buffer in *Help*")

commands.define("describe_mode", function(mode_name)
  local orig_buf = origin_buffer()
  local b = new_builder()

  local function write_mode_section(kind, name, spec)
    b:add_face(name, "heading")
    b:add(" (" .. kind)
    if spec and spec.label and spec.label ~= name then
      b:add(", label: " .. spec.label)
    elseif spec and spec.lighter and spec.lighter ~= "" then
      b:add(", lighter: " .. spec.lighter)
    end
    b:add(")\n")
    if spec then
      b:add_source_line(spec.source_file, spec.source_line)
      b:add((spec.doc and spec.doc ~= "" and spec.doc or "No documentation.") .. "\n")
      local binds = mode_bindings_list(spec.keymap)
      if #binds > 0 then
        b:add("\nBindings:\n")
        b:add_bindings_table(binds)
      end
    end
    b:add("\n")
  end

  if mode_name then
    local major = modes.get_major(mode_name)
    if major then
      write_mode_section("major mode", mode_name, major)
      show_help(b, orig_buf)
      return
    end
    local minor = modes.get_minor(mode_name)
    if minor then
      write_mode_section("minor mode", mode_name, minor)
      show_help(b, orig_buf)
      return
    end
    echo.error("Unknown mode: " .. mode_name)
    return
  end

  local major_name = (orig_buf and orig_buf.major_mode) or "fundamental-mode"
  write_mode_section("major mode", major_name, modes.get_major(major_name))

  local active_minors = {}
  local minors = modes.list_minors()
  for i = 1, #minors do
    local mn = minors[i]
    if modes.is_minor_enabled(orig_buf, mn) then
      active_minors[#active_minors + 1] = mn
    end
  end

  b:add_face("Enabled Minor Modes", "heading")
  b:add("\n\n")
  if #active_minors == 0 then
    b:add("  (none)\n")
  else
    for i = 1, #active_minors do
      local mn = active_minors[i]
      local spec = modes.get_minor(mn)
      b:add("  ")
      b:add_link(mn, "mode", mn)
      if spec and spec.lighter and spec.lighter ~= "" then
        b:add(" [" .. spec.lighter .. "]")
      end
      b:add("\n")
      if spec and spec.doc and spec.doc ~= "" then
        b:add("    " .. spec.doc .. "\n")
      end
      local binds = spec and mode_bindings_list(spec.keymap) or {}
      if #binds > 0 then
        b:add_bindings_table(binds)
      end
    end
  end
  show_help(b, orig_buf)
end, "Display documentation for the current buffer's major and minor modes")

commands.define("where_is", function(name)
  if name == nil then
    name = prompt.read("Where is command", { source = sources.commands() })
    if name == nil or name == "" then return end
  end
  local keys = keymap.where_is(name, buffer.current())
  if #keys > 0 then
    echo.show(name .. " is on " .. table.concat(keys, ", "))
  else
    echo.show(name .. " is not on any key")
  end
end, "Echo the active keybindings for a command")

commands.define("apropos_command", function(query)
  local orig_buf = origin_buffer()
  if query == nil then
    query = prompt.read("Apropos command")
    if query == nil or query == "" then return end
  end
  local q = query:lower()
  local matches = {}
  local names = commands.list()
  for i = 1, #names do
    local name = names[i]
    local info = commands.get(name)
    local doc = info and info.doc or ""
    if name:lower():find(q, 1, true) or doc:lower():find(q, 1, true) then
      matches[#matches + 1] = { name = name, doc = first_line(doc) }
    end
  end
  local b = new_builder()
  b:add_face("Apropos: " .. query, "heading")
  b:add("\n\n")
  if #matches == 0 then
    b:add("No commands match '" .. query .. "'.\n")
  else
    local active = keymap.active_bindings(orig_buf)
    local keys_by_cmd = {}
    for i = 1, #active do
      local entry = active[i]
      if type(entry.cmd) == "string" then
        local ks = keys_by_cmd[entry.cmd]
        if ks then
          ks[#ks + 1] = entry.keys
        else
          keys_by_cmd[entry.cmd] = { entry.keys }
        end
      end
    end
    local name_w = 0
    for i = 1, #matches do
      if #matches[i].name > name_w then name_w = #matches[i].name end
    end
    for i = 1, #matches do
      local m = matches[i]
      local keys = keys_by_cmd[m.name]
      local key_str = (keys and #keys > 0) and table.concat(keys, ", ") or "-"
      b:add("  ")
      b:add_link(m.name, "command", m.name)
      b:add(string.rep(" ", name_w - #m.name + 2))
      b:add_face(key_str, "code")
      if m.doc ~= "" then
        b:add("  " .. m.doc)
      end
      b:add("\n")
    end
  end
  show_help(b, orig_buf)
end, "List commands whose name or docstring matches a query in *Help*")

commands.define("view_lossage", function()
  local orig_buf = buffer.current()
  local entries = keymap.lossage()
  local b = new_builder()
  b:add_face("Recent Keystrokes (Lossage)", "heading")
  b:add("\n\n")
  if #entries == 0 then
    b:add("  (none)\n")
  else
    local key_w = 3
    for i = 1, #entries do
      local k = tostring(entries[i].key or "")
      if #k > key_w then key_w = #k end
    end
    for i = 1, #entries do
      local e = entries[i]
      local k = tostring(e.key or "")
      b:add("  ")
      b:add_face(k, "code")
      b:add(string.rep(" ", key_w - #k + 2))
      if type(e.cmd) == "string" then
        b:add_link(e.cmd, "command", e.cmd)
      elseif e.cmd ~= nil then
        b:add(tostring(e.cmd))
      else
        b:add("-")
      end
      b:add("\n")
    end
  end
  show_help(b, orig_buf)
end, "Display recent keystrokes and commands in *Help*")

---------------------------------------------------------------------------
-- list_buffers (*Buffer List* / buffer-menu-mode)
---------------------------------------------------------------------------

local function menu_marks(menu_buf)
  if not menu_buf._menu_mark_delete then menu_buf._menu_mark_delete = {} end
  if not menu_buf._menu_mark_save then menu_buf._menu_mark_save = {} end
  return menu_buf._menu_mark_delete, menu_buf._menu_mark_save
end

local function render_buffer_list(menu_buf, keep_line)
  local list = buffer.list()
  local rows = {}
  local entries = {}
  local name_w = 6
  local size_w = 4
  local mode_w = 4
  local marks_del, marks_save = menu_marks(menu_buf)
  for b in pairs(marks_del) do if not b.alive then marks_del[b] = nil end end
  for b in pairs(marks_save) do if not b.alive then marks_save[b] = nil end end

  for i = 1, #list do
    local buf = list[i]
    if buf.alive and buf ~= menu_buf and (buf.name == nil or buf.name:sub(1, 1) ~= " ") then
      local mark = marks_del[buf] and "D" or (marks_save[buf] and "S" or " ")
      local flags = mark .. (buf:is_dirty() and "*" or " ") .. (buf.read_only and "%" or " ")
      local name = buf.name or ""
      local size = tostring(buf:len())
      local major_spec = buf.major_mode and modes.get_major(buf.major_mode)
      local mode_label = major_spec and major_spec.label or "Fundamental"
      local path = buf.path or ""
      if #name > name_w then name_w = #name end
      if #size > size_w then size_w = #size end
      if #mode_label > mode_w then mode_w = #mode_label end
      rows[#rows + 1] = { flags = flags, name = name, size = size, mode = mode_label, path = path, buf = buf }
    end
  end

  local lines = {}
  header_line.set(menu_buf, string.format(
    "%s  %-" .. name_w .. "s  %" .. size_w .. "s  %-" .. mode_w .. "s  %s",
    "DMR", "Buffer", "Size", "Mode", "Path"), nil, { hscroll = true })
  for i = 1, #rows do
    local r = rows[i]
    entries[i - 1] = r.buf -- 0-based line number
    lines[#lines + 1] = string.format("%s  %-" .. name_w .. "s  %" .. size_w .. "s  %-" .. mode_w .. "s  %s",
      r.flags, r.name, r.size, r.mode, r.path)
  end

  local narrow = package.loaded.narrow
  if narrow and narrow.widen then narrow.widen(menu_buf) end
  local text = table.concat(lines, "\n") .. "\n"
  buffer.with_writable(menu_buf, function()
    edit.replace(menu_buf, 0, menu_buf:len(), text, { undo = false, force = true })
  end)
  undo.reset(menu_buf)
  menu_buf._menu_entries = entries

  local v = view.current()
  if v and v.buf == menu_buf then
    local target_line = keep_line or 0
    target_line = math.max(0, math.min(target_line, math.max(0, #lines - 1)))
    v:set_point(menu_buf:line_to_byte(target_line))
  end
end

local function menu_line_target(menu_buf, v)
  if not menu_buf or not v or not menu_buf._menu_entries then return nil, nil end
  local line = menu_buf:byte_to_line(v:point())
  local target = menu_buf._menu_entries[line]
  if not target or not target.alive then return nil, line end
  return target, line
end

commands.define("buffer_menu_visit", function()
  local menu_buf = buffer.current()
  local v = view.current()
  local target = menu_line_target(menu_buf, v)
  if not target then
    if menu_buf then echo.show("No buffer on this line") end
    return
  end
  v:set_buffer(target)
  buffer.set_current(target)
end, "Visit the buffer on the current line in *Buffer List*")

commands.define("buffer_menu_kill", function()
  local menu_buf = buffer.current()
  local v = view.current()
  local target, line = menu_line_target(menu_buf, v)
  if not target then
    if menu_buf then echo.show("No buffer on this line") end
    return
  end
  if target:is_dirty() and not target.special then
    if not prompt.yes_no("Kill modified buffer?") then return end
  end
  local was_menu = (target == menu_buf)
  buffer.kill(target)
  if not was_menu and menu_buf.alive then
    render_buffer_list(menu_buf, line)
  end
end, "Kill the buffer on the current line in *Buffer List* and refresh")

commands.define("buffer_menu_mark_delete", function()
  local menu_buf = buffer.current()
  local v = view.current()
  local target, line = menu_line_target(menu_buf, v)
  if not target then
    if menu_buf then echo.show("No buffer on this line") end
    return
  end
  local del, save = menu_marks(menu_buf)
  save[target] = nil
  del[target] = true
  render_buffer_list(menu_buf, line)
end, "Mark the buffer on the current line for deletion and refresh")

commands.define("buffer_menu_mark_save", function()
  local menu_buf = buffer.current()
  local v = view.current()
  local target, line = menu_line_target(menu_buf, v)
  if not target then
    if menu_buf then echo.show("No buffer on this line") end
    return
  end
  if not target.path then
    echo.show("Buffer is not visiting a file")
    return
  end
  local del, save = menu_marks(menu_buf)
  del[target] = nil
  save[target] = true
  render_buffer_list(menu_buf, line)
end, "Mark the buffer on the current line for saving and refresh")

commands.define("buffer_menu_unmark", function()
  local menu_buf = buffer.current()
  local v = view.current()
  local target, line = menu_line_target(menu_buf, v)
  if not target then
    if menu_buf then echo.show("No buffer on this line") end
    return
  end
  local del, save = menu_marks(menu_buf)
  del[target] = nil
  save[target] = nil
  render_buffer_list(menu_buf, line)
end, "Remove the mark from the buffer on the current line and refresh")

commands.define("buffer_menu_refresh", function()
  local menu_buf = buffer.current()
  local v = view.current()
  if not menu_buf or not v or not menu_buf._menu_entries then return end
  render_buffer_list(menu_buf, menu_buf:byte_to_line(v:point()))
end, "Refresh the *Buffer List* contents")

commands.define("buffer_menu_other_window", function()
  local menu_buf = buffer.current()
  local v = view.current()
  local target = menu_line_target(menu_buf, v)
  if not target then
    if menu_buf then echo.show("No buffer on this line") end
    return
  end
  window.display_buffer(target, { select = true, other = true })
end, "Show the buffer on the current line in another window")

commands.define("buffer_menu_execute", function()
  local menu_buf = buffer.current()
  local v = view.current()
  if not menu_buf or not v or not menu_buf._menu_entries then return end
  local line = menu_buf:byte_to_line(v:point())
  local del, save = menu_marks(menu_buf)
  local saves, kills = {}, {}
  for b in pairs(save) do
    if b.alive then saves[#saves + 1] = b end
    save[b] = nil
  end
  for b in pairs(del) do
    if b.alive then kills[#kills + 1] = b end
    del[b] = nil
  end
  table.sort(saves, function(a, b) return a.name < b.name end)
  table.sort(kills, function(a, b) return a.name < b.name end)
  for i = 1, #saves do
    local b = saves[i]
    if b.alive then
      if not b.path then
        echo.show("Buffer is not visiting a file: " .. b.name)
      else
        local prev = buffer.current()
        buffer.set_current(b)
        if commands.get("save") then commands.run("save") end
        if prev and prev.alive then buffer.set_current(prev) end
      end
    end
  end
  for i = 1, #kills do
    local b = kills[i]
    if b.alive then
      local ok = true
      if b:is_dirty() and not b.special then
        if not prompt.yes_no("Kill modified buffer?") then ok = false end
      end
      if ok then buffer.kill(b) end
    end
  end
  if menu_buf.alive then
    local cur = view.current()
    local keep = (cur and cur.buf == menu_buf) and menu_buf:byte_to_line(cur:point()) or line
    render_buffer_list(menu_buf, keep)
  end
end, "Save buffers marked S and kill buffers marked D, confirming modified buffers")

local menu_map = keymap.new()
keymap.bind(menu_map, "enter", "buffer_menu_visit")
keymap.bind(menu_map, "d", "buffer_menu_mark_delete")
keymap.bind(menu_map, "s", "buffer_menu_mark_save")
keymap.bind(menu_map, "u", "buffer_menu_unmark")
keymap.bind(menu_map, "x", "buffer_menu_execute")
keymap.bind(menu_map, "o", "buffer_menu_other_window")
keymap.bind(menu_map, "g", "buffer_menu_refresh")
keymap.bind(menu_map, "k", "buffer_menu_kill")
keymap.bind(menu_map, "q", "help_quit")

modes.define_major("buffer-menu-mode", {
  label = "Buffer Menu",
  keymap = menu_map,
  doc = "Major mode for managing open buffers. Enter visits; d marks deletion, s marks save, u unmarks, x executes, o shows in another window, g refreshes, k kills, q quits.",
})

commands.define("list_buffers", function()
  local orig_buf = buffer.current()
  local menu_buf = buffer.get_or_create(MENU_BUF_NAME, { special = true, read_only = true })
  menu_buf.special = true
  menu_buf.read_only = true
  if menu_buf.major_mode ~= "buffer-menu-mode" then
    modes.set_major(menu_buf, "buffer-menu-mode")
  end
  if orig_buf and orig_buf ~= menu_buf then
    menu_buf._help_prev_buf = orig_buf
  end
  show_special_buffer(menu_buf)
  render_buffer_list(menu_buf)
end, "Display a list of all open buffers in *Buffer List*")

function M.bind(_map) end

return M