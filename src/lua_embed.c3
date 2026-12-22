module cub;
import std;

// Lua modules compiled into the executable. `name` is the require() name: the
// path under lua/ without ".lua", with '/' replaced by '.'. Adding a module is
// one line: its name and $embed of its file ($embed paths are relative to this file).
struct LuaModule
{
  String name;
  char[] source;
}

const LuaModule[*] LUA_MODULES = {
  { "main", $embed("../lua/main.lua") },
  { "core", $embed("../lua/core.lua") },
  { "hooks", $embed("../lua/hooks.lua") },
  { "echo", $embed("../lua/echo.lua") },
  { "buffer", $embed("../lua/buffer.lua") },
  { "edit", $embed("../lua/edit.lua") },
  { "undo", $embed("../lua/undo.lua") },
  { "keymap", $embed("../lua/keymap.lua") },
  { "which_key", $embed("../lua/which_key.lua") },
  { "commands", $embed("../lua/commands.lua") },
  { "prompt", $embed("../lua/prompt.lua") },
  { "timer", $embed("../lua/timer.lua") },
  { "view", $embed("../lua/view.lua") },
  { "fonts", $embed("../lua/fonts.lua") },
  { "faces", $embed("../lua/faces.lua") },
  { "decor", $embed("../lua/decor.lua") },
  { "dired", $embed("../lua/dired.lua") },
  { "fileops", $embed("../lua/fileops.lua") },
  { "window", $embed("../lua/window.lua") },
  { "mouse", $embed("../lua/mouse.lua") },
  { "minibuffer", $embed("../lua/minibuffer.lua") },
  { "completion", $embed("../lua/completion.lua") },
  { "completion_list", $embed("../lua/completion_list.lua") },
  { "completion_sources", $embed("../lua/completion_sources.lua") },
  { "state", $embed("../lua/state.lua") },
  { "editorconfig", $embed("../lua/editorconfig.lua") },
  { "autorevert", $embed("../lua/autorevert.lua") },
  { "config", $embed("../lua/config.lua") },
  { "vars", $embed("../lua/vars.lua") },
  { "modes", $embed("../lua/modes.lua") },
  { "init", $embed("../lua/init.lua") },
  { "bindings", $embed("../lua/bindings.lua") },
  { "keys.emacs", $embed("../lua/keys/emacs.lua") },
  { "keys.cua", $embed("../lua/keys/cua.lua") },
  { "cmd.basic", $embed("../lua/cmd/basic.lua") },
  { "cmd.buffers", $embed("../lua/cmd/buffers.lua") },
  { "cmd.help", $embed("../lua/cmd/help.lua") },
  { "cmd.kill", $embed("../lua/cmd/kill.lua") },
  { "cmd.search", $embed("../lua/cmd/search.lua") },
  { "cmd.files", $embed("../lua/cmd/files.lua") },
  { "cmd.word", $embed("../lua/cmd/word.lua") },
  { "cmd.dabbrev", $embed("../lua/cmd/dabbrev.lua") },
  { "cmd.line", $embed("../lua/cmd/line.lua") },
  { "cmd.indent", $embed("../lua/cmd/indent.lua") },
  { "cmd.nav", $embed("../lua/cmd/nav.lua") },
  { "cmd.windows", $embed("../lua/cmd/windows.lua") },
  { "cmd.fonts", $embed("../lua/cmd/fonts.lua") },
  { "cmd.dired", $embed("../lua/cmd/dired.lua") },
  { "cmd.pairs", $embed("../lua/cmd/pairs.lua") },
  { "cmd.comment", $embed("../lua/cmd/comment.lua") },
  { "cmd.text", $embed("../lua/cmd/text.lua") },
  { "cmd.sexp", $embed("../lua/cmd/sexp.lua") },
  { "cmd.occur", $embed("../lua/cmd/occur.lua") },
  { "cmd.macro", $embed("../lua/cmd/macro.lua") },
  { "cmd.register", $embed("../lua/cmd/register.lua") },
  { "cmd.rect", $embed("../lua/cmd/rect.lua") },
  { "cmd.file_ops", $embed("../lua/cmd/file_ops.lua") },
  { "cmd.wdired", $embed("../lua/cmd/wdired.lua") },
  { "cmd.wrap", $embed("../lua/cmd/wrap.lua") },
  { "cmd.eval", $embed("../lua/cmd/eval.lua") },
};
