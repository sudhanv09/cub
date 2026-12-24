module cub;
import std;

// ============================================================================
// LuaJIT C API bindings and the Lua runtime (state, startup, per-event dispatch).
//
// C3 enters Lua in exactly two ways: startup (module load + cub_dispatch lookup)
// and one lua_pcall per event. Every Lua error is caught here, printed to stderr
// with a traceback and shown (first line) in the echo area; the editor keeps
// running. Nothing in the cub_* ABI ever calls back into Lua.
// ============================================================================

alias LuaState = void; // opaque lua_State

const int LUA_GLOBALSINDEX = -10002;
const int LUA_REGISTRYINDEX = -10000;
const int LUA_MULTRET = -1;
const int LUA_OK = 0;
const int LUA_NOREF = -2;
const int LUA_TFUNCTION = 6;

alias LuaCFunction = fn int(LuaState* l);

extern fn LuaState* luaL_newstate();
extern fn void luaL_openlibs(LuaState* l);
extern fn void lua_close(LuaState* l);
extern fn int luaL_loadbuffer(LuaState* l, char* buf, usz len, ZString name);
extern fn int luaL_loadfile(LuaState* l, ZString path);
extern fn int lua_pcall(LuaState* l, int nargs, int nresults, int errfunc);
extern fn void lua_call(LuaState* l, int nargs, int nresults);
extern fn int lua_error(LuaState* l);
extern fn ZString lua_tolstring(LuaState* l, int idx, usz* len);
extern fn sz lua_tointeger(LuaState* l, int idx);
extern fn int lua_type(LuaState* l, int idx);
extern fn void lua_settop(LuaState* l, int idx);
extern fn int lua_gettop(LuaState* l);
extern fn void lua_insert(LuaState* l, int idx);
extern fn void lua_remove(LuaState* l, int idx);
extern fn void lua_getfield(LuaState* l, int idx, ZString key);
extern fn void lua_setfield(LuaState* l, int idx, ZString key);
extern fn void lua_pushboolean(LuaState* l, CInt b);
extern fn void lua_pushinteger(LuaState* l, sz n);
extern fn void lua_pushcclosure(LuaState* l, LuaCFunction func, int n);
extern fn void lua_pushlightuserdata(LuaState* l, void* p);
extern fn void lua_pushlstring(LuaState* l, char* s, usz len);
extern fn void lua_pushstring(LuaState* l, ZString s);
extern fn void lua_createtable(LuaState* l, int narr, int nrec);
extern fn void lua_rawseti(LuaState* l, int idx, int n);
extern fn void lua_rawgeti(LuaState* l, int idx, int n);
extern fn int luaL_ref(LuaState* l, int t);
extern fn void luaL_unref(LuaState* l, int t, int ref);
extern fn int luaJIT_setmode(LuaState* l, int idx, int mode);

const int LUAJIT_MODE_ENGINE_OFF = 0; // LUAJIT_MODE_ENGINE | LUAJIT_MODE_OFF

// Macros from lua.h.
macro void lua_pop(LuaState* l, int n) => lua_settop(l, -n - 1);
macro void lua_getglobal(LuaState* l, ZString name) => lua_getfield(l, LUA_GLOBALSINDEX, name);
macro void lua_setglobal(LuaState* l, ZString name) => lua_setfield(l, LUA_GLOBALSINDEX, name);
macro bool lua_isfunction(LuaState* l, int idx) => lua_type(l, idx) == LUA_TFUNCTION;
macro int lua_upvalueindex(int i) => LUA_GLOBALSINDEX - i;

struct LuaRt
{
  LuaState* l;
  int dispatch_ref; // registry ref of the global cub_dispatch, LUA_NOREF if absent
  int traceback_ref; // registry ref of debug.traceback, the pcall error handler
}

// Creates the state, registers the embedded modules, sets `cub_args`, requires
// "main" and binds cub_dispatch. Returns false after reporting the error; the
// state stays open (and usable for run_file) so the caller must still close().
// jit = false runs the interpreter only: the C3 test runner's tracking allocator
// captures a backtrace on every allocation and cannot unwind through JIT frames.
// `cli` becomes the global cub_options: { clean, init, piped }, empty without it.
fn bool LuaRt.init(&self, String[] args, bool jit = true, Cli* cli = null)
{
  self.dispatch_ref = LUA_NOREF;
  self.traceback_ref = LUA_NOREF;
  self.l = luaL_newstate();
  if (self.l == null)
  {
    io::eprintfn("cub: cannot create Lua state");
    return false;
  }
  luaL_openlibs(self.l);
  if (!jit) luaJIT_setmode(self.l, 0, LUAJIT_MODE_ENGINE_OFF);

  lua_getglobal(self.l, "debug");
  lua_getfield(self.l, -1, "traceback");
  self.traceback_ref = luaL_ref(self.l, LUA_REGISTRYINDEX);
  lua_pop(self.l, 1);

  lua_createtable(self.l, (int)args.len, 0);
  foreach (i, a : args)
  {
    lua_pushlstring(self.l, a.ptr, a.len);
    lua_rawseti(self.l, -2, (int)i + 1);
  }
  lua_setglobal(self.l, "cub_args");

  lua_createtable(self.l, 0, 3);
  if (cli != null)
  {
    lua_pushboolean(self.l, (CInt)cli.clean);
    lua_setfield(self.l, -2, "clean");
    if (cli.init.len > 0)
    {
      lua_pushlstring(self.l, cli.init.ptr, cli.init.len);
      lua_setfield(self.l, -2, "init");
    }
    if (cli.piped)
    {
      lua_pushlstring(self.l, cli.piped_text.ptr, cli.piped_text.len);
      lua_setfield(self.l, -2, "piped");
    }
  }
  lua_setglobal(self.l, "cub_options");

  if (!self.register_modules()) return false;

  lua_getglobal(self.l, "require");
  lua_pushstring(self.l, "main");
  if (!self.call(1, 0)) return false;

  return self.bind_dispatch();
}

// Closing the state also frees every buffer: buffers are created by Lua and
// nothing can reference them once the state is gone.
fn void LuaRt.close(&self)
{
  if (self.l != null)
  {
    lua_close(self.l);
    api_buf_release_all();
  }
  self.l = null;
  self.dispatch_ref = LUA_NOREF;
  self.traceback_ref = LUA_NOREF;
}

// (Re)reads the global cub_dispatch into a registry ref. Fails (after
// reporting) when it is not a function.
fn bool LuaRt.bind_dispatch(&self)
{
  if (self.dispatch_ref != LUA_NOREF) luaL_unref(self.l, LUA_REGISTRYINDEX, self.dispatch_ref);
  self.dispatch_ref = LUA_NOREF;
  lua_getglobal(self.l, "cub_dispatch");
  if (!lua_isfunction(self.l, -1))
  {
    lua_pop(self.l, 1);
    self.report("global cub_dispatch is not a function");
    return false;
  }
  self.dispatch_ref = luaL_ref(self.l, LUA_REGISTRYINDEX);
  return true;
}

// One lua_pcall per event: cub_dispatch(lightuserdata(CubEvent*)). Returns
// false when Lua raised an error (already reported); the caller carries on.
// Without a dispatch function (startup failed, the error is already reported)
// no Lua can decide to quit, so a window CLOSE quits directly and the window
// stays closable; every other event is dropped.
fn bool LuaRt.dispatch(&self, CubEvent* ev)
{
  if (self.l == null || self.dispatch_ref == LUA_NOREF)
  {
    if (ev.kind == CUB_EV_CLOSE) cub_sys_quit();
    return false;
  }
  lua_rawgeti(self.l, LUA_REGISTRYINDEX, self.dispatch_ref);
  lua_pushlightuserdata(self.l, ev);
  return self.call(1, 0);
}

fn bool LuaRt.run_file(&self, String path)
{
  bool ok;
  @pool()
  {
    ZString p = path.zstr_tcopy();
    if (luaL_loadfile(self.l, p) != LUA_OK)
    {
      self.report_top();
      ok = false;
    }
    else
    {
      ok = self.call(0, 0);
    }
  };
  return ok;
}

// Calls the function sitting below `nargs` arguments on the stack under
// debug.traceback as the error handler. Leaves the stack as it found it
// (minus the call); results are discarded unless nres > 0.
fn bool LuaRt.call(&self, int nargs, int nres)
{
  lua_rawgeti(self.l, LUA_REGISTRYINDEX, self.traceback_ref);
  int handler = lua_gettop(self.l) - nargs - 1;
  lua_insert(self.l, handler);
  quit_begin(self.l);
  int status = lua_pcall(self.l, nargs, nres, handler);
  quit_end();
  lua_remove(self.l, handler);
  if (status != LUA_OK)
  {
    self.report_top();
    return false;
  }
  return true;
}

// Lazy loader for embedded modules: parses the source on first require()
// instead of compiling every embedded file at startup.
fn int lua_load_embedded(LuaState* l)
{
  sz idx = lua_tointeger(l, lua_upvalueindex(1));
  if (idx < 0 || (usz)idx >= LUA_MODULES.len)
  {
    lua_pushstring(l, "invalid embedded module index");
    return lua_error(l);
  }
  LuaModule m = LUA_MODULES[idx];
  int nargs = lua_gettop(l);
  int status;
  @pool()
  {
    // Chunk name "@lua/a/b.lua" makes tracebacks point at the source path.
    DString chunk = dstring::temp("@lua/");
    foreach (c : m.name) chunk.append_char(c == '.' ? '/' : c);
    chunk.append(".lua");
    status = luaL_loadbuffer(l, m.source.ptr, m.source.len, chunk.zstr_view());
  };
  // Call outside @pool() so a Lua error unwinding past here never skips pool cleanup.
  if (status != LUA_OK) return lua_error(l);
  lua_insert(l, 1);
  lua_call(l, nargs, LUA_MULTRET);
  return lua_gettop(l);
}

// Registers every embedded module as a lazy package.preload loader.
fn bool LuaRt.register_modules(&self)
{
  lua_getglobal(self.l, "package");
  lua_getfield(self.l, -1, "preload");
  foreach (i, m : LUA_MODULES)
  {
    @pool()
    {
      lua_pushinteger(self.l, (sz)i);
      lua_pushcclosure(self.l, &lua_load_embedded, 1);
      lua_setfield(self.l, -2, m.name.zstr_tcopy());
    };
  }
  lua_pop(self.l, 2);
  return true;
}

// The source of an embedded module, by require() name: static data and its length in `size`,
// or null.
fn char* cub_lua_source(char* name, long len, long* size) @export("cub_lua_source")
{
  foreach (m : LUA_MODULES)
  {
    if (len >= 0 && m.name == (String)name[:len])
    {
      *size = m.source.len;
      return m.source.ptr;
    }
  }
  return null;
}

// Reports the error message on top of the stack and pops it.
fn void LuaRt.report_top(&self)
{
  usz len;
  ZString msg = lua_tolstring(self.l, -1, &len);
  if (msg == null)
  {
    self.report("(non-string error object)");
  }
  else
  {
    self.report((String)(msg[:len]));
  }
  lua_pop(self.l, 1);
}

// Full text (with traceback) to stderr; its first line to the echo area.
fn void LuaRt.report(&self, String msg)
{
  io::eprintfn("cub: %s", msg);
  sz first = msg.len;
  foreach (i, c : msg)
  {
    if (c == '\n')
    {
      first = i;
      break;
    }
  }
  cub_ui_set_echo(msg.ptr, (long)first, 1);
}
