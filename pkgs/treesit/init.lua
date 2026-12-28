-- treesit: installs tree-sitter grammars that are not compiled into cub, in the background.
--
--   cub.use("treesit", {
--     grammars = {
--       "python", "rust",      -- cub knows where these are: c, c3, go, python, rust
--       bash = {               -- any other one
--         url = "https://github.com/tree-sitter/tree-sitter-bash",
--         rev = "v0.25.0",     -- commit or tag; when it changes, the grammar is built again
--         dir = "grammars/x",  -- where src/ is, for a repository with several grammars
--         query = "~/bash.scm",-- colours; without it the repository's queries/highlights.scm
--         mode = { auto_mode = { "%.sh$" }, comment_start = "#" },
--       },                     -- defines bash-mode; the fields are those of cub.modes.define_major
--     },
--   })
--
-- Needs git and a C compiler ($CC or cc). A grammar is fetched and built once, into
-- ~/.local/share/cub/grammars, where cub also finds it without this package. Files that are open
-- get their colours when it is done. Taking a name off the list does not delete anything.
local N = require "treesit.needs"

local KNOWN = {
  c = { url = "https://github.com/tree-sitter/tree-sitter-c", rev = "b780e47fc780ddc8da13afa35a3f4ed5c157823d" },
  c3 = { url = "https://github.com/c3lang/tree-sitter-c3", rev = "c2545c2817e5c43a2caf1a7c455ce86737eb3959" },
  go = { url = "https://github.com/tree-sitter/tree-sitter-go", rev = "1547678a9da59885853f5f5cc8a99cc203fa2e2c" },
  python = { url = "https://github.com/tree-sitter/tree-sitter-python", rev = "293fdc02038ee2bf0e2e206711b69c90ac0d413f" },
  rust = { url = "https://github.com/tree-sitter/tree-sitter-rust", rev = "77a3747266f4d621d0757825e6b11edcbf991ca5" },
}

-- Arguments: out lang url rev dir query. The library is moved into place last but for the
-- revision, so an interrupted build is started again. -z defs: a scanner in C++ fails here, with
-- a message, and not when cub loads it. unset: as the editor of `git commit`, cub has variables
-- that would make these commands work on that repository.
local BUILD = [[
set -e
out=$1 lang=$2 url=$3 rev=$4 dir=$5 query=$6
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
trap 'exit 1' HUP INT TERM
unset $(git rev-parse --local-env-vars)
git init -q "$tmp/repo"
cd "$tmp/repo"
if git fetch -q --depth 1 "$url" "$rev" 2>/dev/null; then git checkout -q FETCH_HEAD
else git fetch -q "$url" '+refs/*:refs/fetched/*'; git checkout -q "$rev"; fi
[ -f "$dir/src/parser.c" ] || { echo "no $dir/src/parser.c in $url at $rev" >&2; exit 1; }
set -- "$dir/src/parser.c"
[ -f "$dir/src/scanner.c" ] && set -- "$@" "$dir/src/scanner.c"
"${CC:-cc}" -shared -fPIC -O2 -w -Wl,-z,defs -I"$dir/src" "$@" -o "$tmp/$lang.so"
if [ -z "$query" ]; then
  for query in "$dir/queries/highlights.scm" queries/highlights.scm ""; do [ -f "$query" ] && break; done
fi
mkdir -p "$out"
if [ -n "$query" ]; then cp "$query" "$tmp/$lang.scm"; mv -f "$tmp/$lang.scm" "$out/"; fi
mv -f "$tmp/$lang.so" "$out/libtree-sitter-$lang.so"
printf '%s\n' "$rev" > "$out/$lang.rev"
]]

local function grammar_dir()
  local data = os.getenv("XDG_DATA_HOME")
  if not data or data:sub(1, 1) ~= "/" then data = os.getenv("HOME") .. "/.local/share" end
  return data .. "/cub/grammars"
end

local function installed_rev(out, lang)
  local f = N.stat(out .. "/libtree-sitter-" .. lang .. ".so") and io.open(out .. "/" .. lang .. ".rev")
  if not f then return end
  local rev = f:read("*l")
  f:close()
  return rev
end

local function install(lang, spec)
  local out, rev = grammar_dir(), spec.rev or "HEAD"
  if installed_rev(out, lang) == rev then return end
  local query = (spec.query or ""):gsub("^~/", os.getenv("HOME") .. "/")
  local errors = {}
  local process, message = N.start {
    cmd = { "sh", "-c", BUILD, "sh", out, lang, spec.url, rev, spec.dir or ".", query },
    env = { GIT_TERMINAL_PROMPT = "0" }, -- a wrong address must fail, not ask for a password
    on_stderr = function(data) errors[#errors + 1] = data end,
    on_exit = function(code)
      if code ~= 0 then
        local text = table.concat(errors)
        cub.echo.error("treesit: " .. lang .. " not installed: "
          .. (text:match("[^\n]*error[^\n]*") or text:match("[^\n]+") or "exit status " .. code))
        return
      end
      for _, buf in ipairs(cub.buffer.list()) do
        if buf.treesit_lang == lang then -- the old one stays loaded
          cub.echo.show("treesit: updated " .. lang .. "; restart cub to use it")
          return
        end
      end
      if not N.available(lang) then
        cub.echo.error("treesit: " .. lang .. " was built, but cub cannot load it")
        return
      end
      cub.echo.show("treesit: installed " .. lang)
      for _, buf in ipairs(cub.buffer.list()) do
        local mode = cub.modes.get_major(buf.major_mode)
        if mode and mode.treesit == lang then N.attach(buf) end
      end
    end,
  }
  if process then
    cub.echo.show("treesit: installing " .. lang .. " ...")
  else
    cub.echo.error("treesit: " .. lang .. " not installed: " .. message)
  end
end

local function define_mode(lang, fields)
  local spec = { treesit = lang }
  for k, v in pairs(fields) do spec[k] = v end
  cub.modes.define_major(lang .. "-mode", spec)
  -- Files named on the command line are open before init.lua runs.
  for _, buf in ipairs(cub.buffer.list()) do
    if buf.path and buf.major_mode == "fundamental-mode" then cub.modes.auto_mode(buf) end
  end
end

return {
  doc = "Installs tree-sitter grammars",
  setup = function(_, opts)
    for key, value in pairs(opts.grammars or {}) do
      local lang = type(key) == "string" and key or value
      local spec = type(key) == "string" and value or KNOWN[lang]
      if type(lang) ~= "string" or not lang:match("^[%w_]+$") then
        cub.echo.error("treesit: not a grammar name: " .. tostring(lang))
      elseif spec and (type(spec) ~= "table" or type(spec.url) ~= "string") then
        cub.echo.error("treesit: " .. lang .. " needs a url")
      elseif spec then
        if spec.mode then define_mode(lang, spec.mode) end
        install(lang, spec)
      elseif not N.available(lang) then
        cub.echo.error("treesit: cub does not know where to get " .. lang .. "; give its url")
      end
    end
  end,
}
