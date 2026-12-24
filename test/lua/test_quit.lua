-- quit: C-g interrupting stuck Lua without corrupting editor state.
local H = dofile("test/lua/helpers.lua")
local ffi = require "ffi"
local commands = require "commands"
local edit = require "edit"
local hooks = require "hooks"
local quit = require "quit"
local undo = require "undo"

local Q = ffi.C.cub_quit_state()

local function reset_quit()
  ffi.C.cub_quit_test(0)
  Q.quitting = 0
  Q.again = 0
  Q.presses = 0
  Q.raised = 0
  Q.waited = 0
end

-- 1. Tight compiled loop interrupted.
do
  reset_quit()
  local ok, err = quit.call(function()
    local s = 0
    -- Warm up JIT so the loop below runs compiled.
    for i = 1, 5000 do s = s + i end
    ffi.C.cub_quit_test(500)
    while true do s = s + 1 end
    return s
  end)
  H.ok(not ok, "tight compiled loop should be interrupted")
  H.ok(tostring(err):find("^Quit:"), "error should be Quit, got: " .. tostring(err))
  H.eq(Q.quitting, 0, "quitting reset after quit.call")
  H.eq(Q.allow, 0, "allow restored after quit.call")
end

-- 2. Stuck edit loop interrupted + undo restores exact text.
do
  reset_quit()
  H.set_text("hello", 0)
  local b = H.buf()
  commands.run(function()
    ffi.C.cub_quit_test(500)
    while true do
      edit.insert(b, 0, "x")
    end
  end)
  H.ok(#H.text() > 5, "edit loop inserted at least one char before stopping")
  H.eq(H.text():sub(-5), "hello", "original suffix intact")
  H.eq(Q.quitting, 0, "quitting reset after command")
  H.eq(Q.allow, 0, "allow restored after command")
  undo.undo(b)
  H.eq(H.text(), "hello", "undo restores exact text after interrupted edit loop")
end

-- 2b. Stuck edit loop is still interrupted even when a fast user after_change hook is present.
do
  reset_quit()
  H.set_text("hello", 0)
  local b = H.buf()
  local hook_calls = 0
  local h = hooks.add("after_change", function() hook_calls = hook_calls + 1 end)
  commands.run(function()
    ffi.C.cub_quit_test(500)
    while true do
      edit.insert(b, 0, "y")
    end
  end)
  hooks.remove("after_change", h)
  H.ok(#H.text() > 5, "edit loop with user hook inserted before stopping")
  H.ok(hook_calls > 0, "user after_change hook ran")
  undo.undo(b)
  H.eq(H.text(), "hello", "undo restores exact text with user hook")
end

-- 3. Stuck after_change hook during H.type("X") -> text is "aXb" AND point == 2.
do
  reset_quit()
  H.set_text("ab", 1)
  local ran = false
  local h = hooks.add("after_change", function()
    ran = true
    ffi.C.cub_quit_test(200)
    while true do end
  end)
  H.type("X")
  hooks.remove("after_change", h)
  H.ok(ran, "stuck after_change hook ran")
  H.eq(H.text(), "aXb", "typed char remains inserted")
  H.eq(H.point(), 2, "cursor advances past typed char despite stuck after_change hook")
  H.eq(Q.quitting, 0, "quitting reset after typing")
  H.eq(Q.allow, 0, "allow restored after typing")
end

-- 4. Error inside edit.insert / edit.delete does NOT leak Q.allow == -1.
do
  reset_quit()
  H.set_text("abc", 0)
  local b = H.buf()
  local ok_outer, err_outer = quit.call(function()
    H.eq(Q.allow, 1, "open inside quit.call")
    local ok1 = pcall(edit.insert, b, 9999999, "x")
    H.ok(not ok1, "out-of-range insert should fail")
    H.eq(Q.allow, 1, "Q.allow restored to 1 after edit.insert error")
    local ok2 = pcall(edit.delete, b, 0, 9999999)
    H.ok(not ok2, "out-of-range delete should fail")
    H.eq(Q.allow, 1, "Q.allow restored to 1 after edit.delete error")
  end)
  H.ok(ok_outer, "outer quit.call succeeded: " .. tostring(err_outer))
  H.eq(Q.allow, 0, "Q.allow restored to 0")

  local ok3 = pcall(edit.insert, b, 9999999, "x")
  H.ok(not ok3, "out-of-range insert at allow==0 should fail")
  H.eq(Q.allow, 0, "Q.allow stays 0 (not -1) after edit.insert error")
end

-- 5. 2nd and 3rd C-g do NOT interrupt cub's own @lua/ code mid-mutation, nor closed (allow == 0) code.
do
  reset_quit()
  local state = { started = false, after_2nd = false, after_3rd = false, finished = false }
  local internal_mutate = assert(load([[
    local state, cub_quit_test = ...
    state.started = true
    -- 1st C-g
    cub_quit_test(1)
    local s = 0
    for i = 1, 50 do s = s + i end
    -- 2nd C-g while still inside @lua/
    cub_quit_test(1)
    for i = 1, 50 do s = s + i end
    state.after_2nd = true
    -- 3rd C-g while still inside @lua/
    cub_quit_test(1)
    for i = 1, 50 do s = s + i end
    state.after_3rd = true
    state.finished = true
    return s
  ]], "@lua/_test_internal.lua"))

  local ok, err = quit.call(function()
    internal_mutate(state, ffi.C.cub_quit_test)
    -- Back in open user code: the pending quit must interrupt here immediately.
    while true do end
  end)
  H.ok(state.started, "@lua/ function started")
  H.ok(state.after_2nd, "2nd C-g did not interrupt @lua/ mid-mutation")
  H.ok(state.after_3rd, "3rd C-g did not interrupt @lua/ mid-mutation")
  H.ok(state.finished, "@lua/ function ran to completion")
  H.ok(Q.presses >= 3, "all 3 C-g presses were observed")
  H.ok(not ok, "outer open code interrupted after @lua/ returned")
  H.ok(tostring(err):find("^Quit:"), "error should be Quit, got: " .. tostring(err))
  H.eq(Q.quitting, 0, "quitting reset")

  -- Closed code (Q.allow == 0) also survives 3 C-g presses without interrupting.
  reset_quit()
  H.eq(Q.allow, 0, "starts closed")
  local closed_done = false
  local s = 0
  for _ = 1, 3 do
    ffi.C.cub_quit_test(1)
    for i = 1, 50 do s = s + i end
  end
  closed_done = true
  H.ok(closed_done, "closed code (allow == 0) not interrupted by 3 C-g presses")
  H.ok(Q.presses >= 3, "3 C-g presses observed in closed code")
  reset_quit()
end

-- 6. User pcall swallowing Quit still gets interrupted after QUIT_GRACE.
do
  reset_quit()
  local swallowed = 0
  local ok, err = quit.call(function()
    ffi.C.cub_quit_test(100)
    while true do
      local pok = pcall(function()
        local s = 0
        for i = 1, 20000 do s = s + i end
        return s
      end)
      if not pok then swallowed = swallowed + 1 end
    end
  end)
  H.ok(not ok, "swallowing pcall loop should still be interrupted after QUIT_GRACE")
  H.ok(tostring(err):find("^Quit:"), "error should be Quit, got: " .. tostring(err))
  H.ok(swallowed >= 1, "pcall swallowed at least one Quit before grace expired")
  H.eq(Q.quitting, 0, "quitting reset")
  H.eq(Q.allow, 0, "allow restored")
end

reset_quit()
print("test_quit: ok")
