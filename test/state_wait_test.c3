module cub;
import std;

// Event-loop wait: a pending parse slice must never make the window sleep longer.
fn void test_state_wait_pending_shortens_timer() @test
{
  assert(state_wait_time(true, 120000.0, -1.0, -1.0) == time::us(100), "pending wait must not be lengthened by the timer");
  assert(state_wait_time(false, 120000.0, -1.0, -1.0) == time::us(120000001), "idle wait follows the timer");
  assert(state_wait_time(true, 0.05, -1.0, -1.0) == time::us(51), "a shorter timer still shortens the pending wait");
  assert(state_wait_time(false, -1.0, 2.0, 0.5) == time::us(501), "smallest deadline wins");
  assert(state_wait_time(false, -1.0, -1.0, -1.0) == gfx::WAIT_FOREVER, "nothing armed waits forever");
  assert(state_wait_time(false, 120000.0, -1.0, -1.0, 8.0) == time::us(8001), "output waiting for its frame bounds the wait");
}

fn void test_state_wait_clamps_huge_and_nonfinite() @test
{
  double inf = 1.0 / 0.0;
  double nan = 0.0 / 0.0;
  Duration d_inf = state_wait_time(false, inf, -1.0, -1.0);
  assert(d_inf > time::us(0) && d_inf != gfx::WAIT_FOREVER, "+Inf deadline must clamp to positive finite wait");
  Duration d_huge = state_wait_time(false, 1.0e30, -1.0, -1.0);
  assert(d_huge == d_inf, "huge deadline clamps identically without overflow");
  assert(state_wait_time(false, nan, -1.0, -1.0) == gfx::WAIT_FOREVER, "NaN deadline is ignored");
  assert(state_wait_time(false, inf, 5.0, -1.0) == time::us(5001), "finite shorter deadline beats +Inf");
}
