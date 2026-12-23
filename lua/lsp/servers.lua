-- lsp.servers: which language servers serve a major mode.
--
-- A server is { name, cmd, root_markers, settings, init_options, features, language_id }:
--   name          identifies it: one process per (name, root)
--   cmd           an argv array, or an array of them: the first program that exists is used
--   root_markers  file names that mark the project root, most telling first: the nearest
--                 directory above the file holding the first of them, else the second, ...;
--                 with none, the file's directory
--   settings      answers workspace/configuration and is sent as didChangeConfiguration
--   init_options  initializationOptions of initialize
--   features      what the server is asked for, e.g. { "diagnostics", "format" }; nil: all.
--                 One of "completion", "hover", "signature_help", "definition",
--                 "references", "symbols", "diagnostics", "format", "rename",
--                 "code_action", "highlight"
--   language_id   languageId of didOpen (default: the mode's name without "-mode")
--
-- API
--   servers.defaults            major mode -> array of servers
--   servers.for_mode(mode) -> array
--       the defaults, or cub.config.lsp_servers[mode] instead when set (false: none).
--       An entry there with the name of a default server takes over every field the
--       entry does not set: { name = "clangd", settings = ... } only changes settings.
local vars = require "vars"

local M = {}

local C_MARKERS = { "compile_commands.json", "compile_flags.txt", ".clangd", ".git" }
local PYTHON_MARKERS = { "pyproject.toml", "pyrightconfig.json", "setup.py", "setup.cfg", "requirements.txt", ".git" }

M.defaults = {
  ["c-mode"] = {
    { name = "clangd", cmd = { "clangd" }, root_markers = C_MARKERS },
  },
  ["c3-mode"] = {
    { name = "c3lsp", cmd = { { "c3lsp" }, { "c3-lsp" } }, root_markers = { "project.json", ".git" } },
  },
  ["lua-mode"] = {
    { name = "lua-language-server", cmd = { "lua-language-server" },
      root_markers = { ".luarc.json", ".luarc.jsonc", ".stylua.toml", ".git" } },
  },
  ["python-mode"] = {
    { name = "pyright", cmd = { { "basedpyright-langserver", "--stdio" }, { "pyright-langserver", "--stdio" } },
      root_markers = PYTHON_MARKERS,
      settings = {
        python = { analysis = { autoSearchPaths = true, useLibraryCodeForTypes = true } },
        basedpyright = { analysis = { autoSearchPaths = true, useLibraryCodeForTypes = true } },
      } },
    { name = "ruff", cmd = { "ruff", "server" }, root_markers = { "pyproject.toml", "ruff.toml", ".ruff.toml", ".git" },
      features = { "diagnostics", "format", "code_action" } },
  },
  ["rust-mode"] = {
    { name = "rust-analyzer", cmd = { "rust-analyzer" },
      root_markers = { "Cargo.lock", "rust-project.json", "Cargo.toml", ".git" } },
  },
  ["go-mode"] = {
    { name = "gopls", cmd = { "gopls" }, root_markers = { "go.work", "go.mod", ".git" } },
  },
  ["json-mode"] = {
    { name = "json-languageserver",
      cmd = { { "vscode-json-language-server", "--stdio" }, { "vscode-json-languageserver", "--stdio" } },
      root_markers = { ".git" }, init_options = { provideFormatter = true } },
  },
  ["yaml-mode"] = {
    { name = "yaml-language-server", cmd = { "yaml-language-server", "--stdio" }, root_markers = { ".git" } },
  },
  ["toml-mode"] = {
    { name = "taplo", cmd = { "taplo", "lsp", "stdio" }, root_markers = { "taplo.toml", ".taplo.toml", ".git" } },
  },
}

local function valid_server(s)
  return type(s) == "table" and type(s.name) == "string" and (s.cmd == nil or type(s.cmd) == "table")
end

vars.define("lsp_servers", {
  default = {},
  type = "table",
  doc = "Language servers per major mode, replacing the defaults of lua/lsp/servers.lua for the "
    .. "modes named: { [\"c-mode\"] = { { name = \"clangd\", cmd = { \"clangd\", \"--background-index\" } } } }; "
    .. "false for none.",
  validate = function(value)
    for mode, list in pairs(value) do
      if type(mode) ~= "string" then return false, "keys are major mode names" end
      if list ~= false then
        if type(list) ~= "table" then return false, mode .. ": expected an array of servers" end
        for _, server in ipairs(list) do
          if not valid_server(server) then return false, mode .. ": every server needs a name" end
        end
      end
    end
    return true
  end,
})

local function default_named(mode, name)
  for _, server in ipairs(M.defaults[mode] or {}) do
    if server.name == name then return server end
  end
end

function M.for_mode(mode)
  local user = vars.get("lsp_servers")[mode]
  if user == nil then return M.defaults[mode] or {} end
  local list = {}
  for _, entry in ipairs(user or {}) do
    local server = {}
    for k, v in pairs(default_named(mode, entry.name) or {}) do server[k] = v end
    for k, v in pairs(entry) do server[k] = v end
    if server.cmd then list[#list + 1] = server end
  end
  return list
end

return M
