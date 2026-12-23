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
