module cub;
import std;
import std::thread;

extern fn int test_kill(int pid, int sig) @cname("kill");

// Leaving cub ends every program with its children, whether the script
// finished or failed.
fn void test_proc_leaving_ends_programs() @test
{
  String path = "build/proc_test_pids";
  defer (void)file::delete(path);
  String[2] modes = { "ok", "fail" };
  foreach (mode : modes)
  {
    (void)file::delete(path);
    int code = lua_run_batch("test/lua/proc_left_running.lua", { path, mode }, jit: false);
    assert(code == (mode == "ok" ? 0 : 1));
    @pool()
    {
      String[] pids = ((String)file::load_temp(path)!!).trim().tsplit(" ");
      assert(pids.len == 2);
      int leader = pids[0].to_int()!!;
      // The group is gone once the child, adopted by init, has been reaped too.
      for (int i = 0; i < 200 && test_kill(-leader, 0) == 0; i++) thread::sleep_ms(5);
      assert(test_kill(-leader, 0) != 0, "programs outlived cub (%s)", mode);
    };
  }
}

fn void test_proc_kill_of_unseen_output_does_not_spin() @test
{
  proc_set_gui();
  assert(lua_run_batch("test/lua/proc_kill_unseen.lua", {}, jit: false) == 0);
}
