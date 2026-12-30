module cub;
import std, libc;
import std::net::os;
import std::thread;

// Background programs (ABI in api_types.c3, Lua side in lua/proc.lua).
//
// The main thread starts programs, queues input, asks for kills and takes
// output; one reader thread owns every descriptor after the start: it polls the
// pipes and a pidfd per program, writes queued input, reads output into a
// bounded ring per stream (a full ring is not polled, so the pipe fills and the
// program waits), reaps, and wakes the main loop. Everything below g_proc_mu is
// shared. The thread allocates nothing through the C3 allocators.

const int MAX_PROCS = 256;
const sz PROC_PENDING_CAP = 256 * 1024; // output held per stream
const sz PROC_READ_MAX = 64 * 1024;
const double PROC_GRACE_MS = 100.0;     // for pipes left open after the program ended
const double PROC_KILL_MS = 2000.0;     // from TERM to KILL
const double PROC_QUIT_MS = 200.0;      // from TERM to KILL when cub leaves
const double PROC_FRAME_MS = 8.0;       // between two deliveries in the window

struct CubChild
{
  int pid;
  int pidfd;
  int[3] fd;
}

extern fn void cub_os_close(int fd);
extern fn int cub_os_wake_pipe(int* fds);
extern fn void cub_os_signals();
extern fn int cub_os_spawn(char* args, long args_len, char* env, long env_len, char* cwd, int want_stdin,
                           CubPtySize* pty, CubChild* child, char* err, long errcap);
extern fn int cub_os_pty_resize(int fd, CubPtySize* size);
extern fn int cub_os_pty_busy(int fd, int pid);
extern fn long cub_os_read(int fd, char* buf, long len);
extern fn long cub_os_write(int fd, char* buf, long len);
extern fn long cub_os_readable(int fd);
extern fn int cub_os_reap(int pid, int block, int* code, int* sig);
extern fn int cub_os_term_group(int pgrp, int pty);
extern fn void cub_os_kill_group(int pgrp);
extern fn int cub_os_group_alive(int pgrp);

// The size of a pseudo-terminal, in cells and in pixels.
struct CubPtySize
{
  int cols;
  int rows;
  int width;
  int height;
}

struct ProcRing
{
  char* data; // PROC_PENDING_CAP bytes, allocated by the first output
  sz head;
  sz len;
}

struct Proc
{
  bool used;
  int pid;            // also the process group
  int pidfd;          // -1 once reaped
  int[3] fd;          // stdin, stdout, stderr; -1 once closed
  ProcRing[2] out;    // stdout, stderr
  long[2] owed;       // bytes that were in the pipes when the program ended
  char* input;        // queued for stdin: input[input_head .. input_head + input_len]
  sz input_head;
  sz input_len;
  sz input_cap;
  bool input_close;
  bool killed;
  bool exited;
  int code;
  int sig;
  double drain_at;    // after the end, open pipes are closed from this time on
  int turn;           // stream to deliver next
  bool pty;           // stdin and stdout are a terminal; there is no stderr
  Term* term;         // takes the output (api_term.c3); main thread only
}

// A killed group that gets KILL at `kill_at`, whether or not its handle is still in use.
struct ProcDoomed
{
  int pgrp;
  double kill_at;
}

// Whether the main thread knows that something is waiting for it.
enum ProcSignal : char
{
  IDLE, // nothing was waiting when it last looked
  SENT, // it was woken and has not looked since
  SEEN,
}

struct ProcWatch
{
  int slot;
  int kind; // index into Proc.fd, or 3 for the pidfd
}

Mutex g_proc_mu;
Thread g_proc_thread;
bool g_proc_running;  // the thread exists
bool g_proc_stop;
bool g_proc_gui;      // wake gfx::wait
bool g_proc_atexit;
int[2] g_proc_ctl;    // main -> thread: look again
int[2] g_proc_note;   // thread -> cub_proc_wait
ProcSignal g_proc_signal;
double g_proc_rewake_at;
double g_proc_rewake_ms;
double g_proc_next_frame;
Proc[MAX_PROCS] g_procs;
uint[MAX_PROCS] g_proc_gens;
ProcDoomed[MAX_PROCS] g_doomed;
int g_doomed_len;
int g_proc_cursor;    // slot served last
char[PROC_READ_MAX] g_proc_discard;

fn double proc_now() => (double)(ulong)clock::now() / 1.0e6;

fn CInt proc_clamp_poll_ms(double ms)
{
  if (ms <= 0.0) return 0;
  if (ms >= (double)(CInt::max - 1)) return CInt::max;
  return (CInt)ms + 1;
}

// EINTR-safe poll() against a monotonic deadline (proc_now() ms).
fn CInt proc_poll_eintr(Posix_pollfd* fds, Posix_nfds_t nfds, double deadline, bool has_deadline)
{
  bool first = true;
  while (true)
  {
    CInt ms = -1;
    if (has_deadline)
    {
      double left = deadline - proc_now();
      if (left <= 0.0)
      {
        if (!first) return 0;
        ms = 0;
      }
      else
      {
        ms = proc_clamp_poll_ms(left);
      }
    }
    first = false;
    CInt r = os::poll(fds, nfds, ms);
    if (r < 0 && libc::errno() == CUB_EINTR) continue;
    return r;
  }
}

fn void proc_wake_pipe(int fd)
{
  char b = 1;
  cub_os_write(fd, &b, 1); // a full pipe wakes just as well
}

fn void proc_drain_pipe(int fd)
{
  char[64] buf;
  while (cub_os_read(fd, &buf, buf.len) > 0) {}
}

fn bool Proc.finished(&self) => self.exited && self.fd[0] < 0 && self.fd[1] < 0 && self.fd[2] < 0;

fn void Proc.close_fd(&self, int i)
{
  cub_os_close(self.fd[i]);
  self.fd[i] = -1;
}

fn void Proc.drop_input(&self)
{
  libc::free(self.input);
  self.input = null;
  self.input_head = 0;
  self.input_len = 0;
  self.input_cap = 0;
  self.input_close = true;
}

fn void Proc.drop_output(&self)
{
  foreach (&ring : self.out)
  {
    libc::free(ring.data);
    *ring = {};
  }
}

// Closes and frees everything and retires the handle.
fn void proc_release(int slot)
{
  Proc* p = &g_procs[slot];
  cub_os_close(p.pidfd);
  for (int i = 0; i < 3; i++) p.close_fd(i);
  p.drop_input();
  p.drop_output();
  *p = {};
  g_proc_gens[slot]++;
}

fn Proc* proc_get(long handle)
{
  long slot = handle_slot(&g_proc_gens, handle);
  return slot >= 0 && g_procs[slot].used ? &g_procs[slot] : null;
}

// ---------------------------------------------------------------------------
// Reader thread
// ---------------------------------------------------------------------------

fn void proc_reap(Proc* p, double now)
{
  if (cub_os_reap(p.pid, 0, &p.code, &p.sig) == 0) return;
  p.exited = true;
  cub_os_close(p.pidfd);
  p.pidfd = -1;
  // Everything the program wrote is in the pipes; that much is still delivered
  // however long it takes, more only from others during the grace.
  for (int s = 0; s < 2; s++) p.owed[s] = p.fd[s + 1] >= 0 ? cub_os_readable(p.fd[s + 1]) : 0;
  p.drain_at = now + PROC_GRACE_MS;
  p.drop_input();
  // A killed group with nothing left needs no KILL later, nor the wakeup for it.
  if (p.killed && cub_os_group_alive(p.pid) == 0) proc_forget_doomed(p.pid);
}

fn void proc_forget_doomed(int pgrp)
{
  for (int i = g_doomed_len - 1; i >= 0; i--)
  {
    if (g_doomed[i].pgrp == pgrp) g_doomed[i] = g_doomed[--g_doomed_len];
  }
}

fn void proc_read(Proc* p, int s)
{
  ProcRing* ring = &p.out[s];
  char* dst = &g_proc_discard;
  sz space = PROC_READ_MAX;
  bool keep = !p.killed;
  if (keep)
  {
    if (ring.data == null) ring.data = libc::malloc((usz)PROC_PENDING_CAP);
    if (ring.data == null)
    {
      // Allocation failed: drain into g_proc_discard so poll() does not spin forever.
      keep = false;
    }
    else
    {
      if (ring.len == 0) ring.head = 0;
      sz tail = (ring.head + ring.len) % PROC_PENDING_CAP;
      space = tail < ring.head ? ring.head - tail : PROC_PENDING_CAP - tail;
      if (space > PROC_READ_MAX) space = PROC_READ_MAX;
      dst = ring.data + tail;
    }
  }
  long n = cub_os_read(p.fd[s + 1], dst, space);
  if (n == 0)
  {
    p.close_fd(s + 1);
    return;
  }
  if (n < 0) return;
  if (keep) ring.len += (sz)n;
  p.owed[s] -= n;
}

fn void proc_write_input(Proc* p)
{
  long n = cub_os_write(p.fd[0], p.input + p.input_head, p.input_len);
  if (n < 0)
  {
    // The program closed its end.
    p.close_fd(0);
    p.drop_input();
    return;
  }
  p.input_head += (sz)n;
  p.input_len -= (sz)n;
}

fn void proc_housekeeping(double now)
{
  foreach (&p : g_procs)
  {
    if (!p.used) continue;
    if (p.fd[0] >= 0 && p.input_close && p.input_len == 0)
    {
      p.close_fd(0);
      p.drop_input();
    }
    if (p.exited && now >= p.drain_at)
    {
      for (int s = 0; s < 2; s++)
      {
        if (p.fd[s + 1] >= 0 && p.owed[s] <= 0) p.close_fd(s + 1);
      }
    }
  }
  for (int i = g_doomed_len - 1; i >= 0; i--)
  {
    if (now < g_doomed[i].kill_at) continue;
    cub_os_kill_group(g_doomed[i].pgrp);
    g_doomed[i] = g_doomed[--g_doomed_len];
  }
}

fn bool proc_deliverable()
{
  foreach (&p : g_procs)
  {
    if (p.used && (p.out[0].len > 0 || p.out[1].len > 0 || p.finished())) return true;
  }
  return false;
}

// Wakes the main thread once per batch of news. In the window the wake is
// repeated until the loop has looked: gfx::wake from another thread can be lost
// on Wayland (the reply may be dispatched before its listener is in place).
fn void proc_notify(double now)
{
  if (g_proc_signal == SEEN) return;
  if (!proc_deliverable())
  {
    g_proc_signal = IDLE; // a kill dropped what was announced
    return;
  }
  if (g_proc_signal == IDLE)
  {
    g_proc_signal = SENT;
    g_proc_rewake_ms = 50.0;
    proc_wake_pipe(g_proc_note[1]);
  }
  else
  {
    if (!g_proc_gui || now < g_proc_rewake_at) return;
    if (g_proc_rewake_ms < 1000.0) g_proc_rewake_ms *= 2.0;
  }
  g_proc_rewake_at = now + g_proc_rewake_ms;
  if (g_proc_gui) gfx::wake();
}

fn void proc_nearer(double* next, double at)
{
  if (*next < 0.0 || at < *next) *next = at;
}

// poll() timeout until the nearest deadline; -1 (no wakeups) when there is none.
fn int proc_poll_timeout(double now)
{
  double next = -1.0; // nearest deadline
  foreach (&p : g_procs)
  {
    if (p.used && p.exited && (p.fd[1] >= 0 || p.fd[2] >= 0) && p.drain_at > now) proc_nearer(&next, p.drain_at);
  }
  for (int i = 0; i < g_doomed_len; i++) proc_nearer(&next, g_doomed[i].kill_at);
  if (g_proc_gui && g_proc_signal == SENT) proc_nearer(&next, g_proc_rewake_at);
  if (next < 0.0) return -1;
  return proc_clamp_poll_ms(next - now);
}

fn int proc_thread_main(void* arg)
{
  Posix_pollfd[1 + 4 * MAX_PROCS] fds;
  ProcWatch[1 + 4 * MAX_PROCS] watch;

  g_proc_mu.lock();
  // One reading for the housekeeping and the timeout after it: a deadline that
  // passed in between would be neither acted on nor waited for.
  double now = proc_now();
  while (!g_proc_stop)
  {
    fds[0] = { .fd = g_proc_ctl[0], .events = os::POLLIN };
    int n = 1;
    for (int slot = 0; slot < MAX_PROCS; slot++)
    {
      Proc* p = &g_procs[slot];
      if (!p.used) continue;
      if (p.pidfd >= 0)
      {
        fds[n] = { .fd = p.pidfd, .events = os::POLLIN };
        watch[n++] = { slot, 3 };
      }
      if (p.fd[0] >= 0 && p.input_len > 0)
      {
        fds[n] = { .fd = p.fd[0], .events = os::POLLOUT };
        watch[n++] = { slot, 0 };
      }
      for (int s = 0; s < 2; s++)
      {
        if (p.fd[s + 1] < 0 || (!p.killed && p.out[s].len == PROC_PENDING_CAP)) continue;
        fds[n] = { .fd = p.fd[s + 1], .events = os::POLLIN };
        watch[n++] = { slot, s + 1 };
      }
    }
    int timeout = proc_poll_timeout(now);
    double deadline = timeout >= 0 ? now + (double)timeout : 0.0;

    g_proc_mu.unlock();
    CInt ready = proc_poll_eintr(&fds, (Posix_nfds_t)n, deadline, timeout >= 0);
    g_proc_mu.lock();
    if (g_proc_stop) break;

    now = proc_now();
    if (ready > 0)
    {
      if (fds[0].revents != 0) proc_drain_pipe(g_proc_ctl[0]);
      for (int i = 1; i < n; i++)
      {
        if (fds[i].revents == 0) continue;
        // Only this thread closes descriptors, and the main thread releases a
        // slot only when all of them are closed: a match is the same program.
        Proc* p = &g_procs[watch[i].slot];
        int kind = watch[i].kind;
        if (!p.used || (kind == 3 ? p.pidfd : p.fd[kind]) != fds[i].fd) continue;
        switch (kind)
        {
          case 0: proc_write_input(p);
          case 3: proc_reap(p, now);
          default: proc_read(p, kind - 1);
        }
      }
    }
    proc_housekeeping(now);
    proc_notify(now);
  }
  g_proc_mu.unlock();
  return 0;
}

// ---------------------------------------------------------------------------
// Main thread
// ---------------------------------------------------------------------------

// Whatever ends the process (os.exit in a script), no program is left behind.
fn void proc_at_exit()
{
  if (!g_proc_running) return;
  g_proc_mu.lock();
  foreach (&p : g_procs)
  {
    if (p.used && !p.exited) cub_os_kill_group(p.pid);
  }
  for (int i = 0; i < g_doomed_len; i++) cub_os_kill_group(g_doomed[i].pgrp);
  g_proc_mu.unlock();
}

fn bool proc_start_thread()
{
  if (g_proc_running) return true;
  cub_os_signals();
  if (cub_os_wake_pipe(&g_proc_ctl) != 0) return false;
  if (cub_os_wake_pipe(&g_proc_note) != 0)
  {
    cub_os_close(g_proc_ctl[0]);
    cub_os_close(g_proc_ctl[1]);
    return false;
  }
  g_proc_stop = false;
  g_proc_signal = IDLE;
  if (catch g_proc_mu.init()) return false;
  if (catch g_proc_thread.create(&proc_thread_main, null))
  {
    cub_os_close(g_proc_ctl[0]);
    cub_os_close(g_proc_ctl[1]);
    cub_os_close(g_proc_note[0]);
    cub_os_close(g_proc_note[1]);
    return false;
  }
  if (!g_proc_atexit)
  {
    g_proc_atexit = true;
    libc::atexit(&proc_at_exit);
  }
  g_proc_running = true;
  return true;
}

// Ends every program and joins the thread. Harmless when nothing was started.
fn void proc_shutdown()
{
  g_proc_next_frame = 0.0;
  if (!g_proc_running)
  {
    g_proc_gui = false;
    return;
  }
  g_proc_mu.lock();
  g_proc_stop = true;
  g_proc_gui = false;
  proc_wake_pipe(g_proc_ctl[1]);
  g_proc_mu.unlock();
  g_proc_thread.join();

  // Alone from here on. TERM, a short wait for the programs, then KILL.
  foreach (&p : g_procs)
  {
    if (p.used && !p.finished()) cub_os_term_group(p.pid, p.pty ? 1 : 0);
  }
  double deadline = proc_now() + PROC_QUIT_MS;
  foreach (&p : g_procs)
  {
    if (!p.used || p.exited) continue;
    Posix_pollfd fd = { .fd = p.pidfd, .events = os::POLLIN };
    proc_poll_eintr(&fd, 1, deadline, true);
  }
  for (int slot = 0; slot < MAX_PROCS; slot++)
  {
    Proc* p = &g_procs[slot];
    if (!p.used) continue;
    if (!p.finished()) cub_os_kill_group(p.pid);
    if (!p.exited) cub_os_reap(p.pid, 1, &p.code, &p.sig);
    proc_release(slot);
  }
  for (int i = 0; i < g_doomed_len; i++) cub_os_kill_group(g_doomed[i].pgrp);
  g_doomed_len = 0;

  cub_os_close(g_proc_ctl[0]);
  cub_os_close(g_proc_ctl[1]);
  cub_os_close(g_proc_note[0]);
  cub_os_close(g_proc_note[1]);
  (void)g_proc_mu.destroy();
  g_proc_running = false;
}

// Window mode: news also interrupts gfx::wait. Cleared by proc_shutdown, which
// must run before gfx is finalized.
fn void proc_set_gui() { g_proc_gui = true; }

// Whether output or an exit is waiting; the main loop asks before it sleeps.
fn bool proc_pending()
{
  if (!g_proc_running) return false;
  g_proc_mu.lock();
  bool pending = proc_deliverable();
  g_proc_signal = pending ? SEEN : IDLE;
  g_proc_mu.unlock();
  return pending;
}

// Milliseconds until the window may deliver again (0 now), -1 when nothing waits.
fn double proc_delivery_wait_ms()
{
  if (!proc_pending()) return -1.0;
  double left = g_proc_next_frame - proc_now();
  return left > 0.0 ? left : 0.0;
}

// True when a PROC event is due; at most one per frame.
fn bool proc_take_due()
{
  if (proc_delivery_wait_ms() != 0.0) return false;
  g_proc_next_frame = proc_now() + PROC_FRAME_MS;
  return true;
}

fn long cub_proc_start(char* args, long args_len, char* env, long env_len, char* cwd, int want_stdin,
                       char* err, long errcap) @export("cub_proc_start")
{
  return proc_launch(args, args_len, env, env_len, cwd, want_stdin, null, null, err, errcap);
}

// With `pty` the program runs on a terminal of that size and `term` takes its output.
fn long proc_launch(char* args, long args_len, char* env, long env_len, char* cwd, int want_stdin,
                    CubPtySize* pty, Term* term, char* err, long errcap)
{
  if (args_len <= 0 || args == null || args[args_len - 1] != 0 || !valid_text(env, env_len)) return CUB_E_INVALID;
  if (env_len > 0 && env[env_len - 1] != 0) return CUB_E_INVALID;
  if (err == null || errcap <= 0) return CUB_E_INVALID;

  // Only the main thread claims and releases slots.
  int slot = 0;
  while (slot < MAX_PROCS && g_procs[slot].used) slot++;
  if (slot == MAX_PROCS || !proc_start_thread())
  {
    String why = slot == MAX_PROCS ? "too many programs are running" : "cannot start the reader thread";
    sz len = why.len < (sz)errcap ? why.len : (sz)errcap - 1;
    mem::copy(err, why.ptr, (usz)len);
    err[len] = 0;
    return CUB_E_IO;
  }

  CubChild child;
  if (cub_os_spawn(args, args_len, env, env_len, cwd, want_stdin, pty, &child, err, errcap) != 0) return CUB_E_IO;

  g_proc_mu.lock();
  g_procs[slot] = { .used = true, .pid = child.pid, .pidfd = child.pidfd, .fd = child.fd, .pty = pty != null, .term = term };
  proc_wake_pipe(g_proc_ctl[1]);
  g_proc_mu.unlock();
  return handle_encode(&g_proc_gens, slot);
}

fn int cub_proc_pid(long handle) @export("cub_proc_pid")
{
  Proc* p = proc_get(handle);
  return p == null ? CUB_E_BAD_HANDLE : p.pid;
}

// Queues `data` for stdin. CUB_E_IO when stdin is closed or was never open.
fn int cub_proc_write(long handle, char* data, long len) @export("cub_proc_write")
{
  if (!valid_text(data, len)) return CUB_E_INVALID;
  Proc* p = proc_get(handle);
  if (p == null) return CUB_E_BAD_HANDLE;
  g_proc_mu.lock();
  defer g_proc_mu.unlock();
  if (p.fd[0] < 0 || p.input_close) return CUB_E_IO;
  if (len == 0) return CUB_OK;
  if (p.input_head + p.input_len + (sz)len > p.input_cap)
  {
    if (p.input_len > 0) libc::memmove(p.input, p.input + p.input_head, (usz)p.input_len);
    p.input_head = 0;
    sz need = p.input_len + (sz)len;
    if (need > p.input_cap)
    {
      sz cap = need > 2 * p.input_cap ? need : 2 * p.input_cap;
      char* grown = libc::realloc(p.input, (usz)cap);
      if (grown == null) return CUB_E_IO;
      p.input = grown;
      p.input_cap = cap;
    }
  }
  mem::copy(p.input + p.input_head + p.input_len, data, (usz)len);
  p.input_len += (sz)len;
  proc_wake_pipe(g_proc_ctl[1]);
  return CUB_OK;
}

// Bytes queued for stdin and not written yet; -1 when the handle is unknown.
fn long cub_proc_pending(long handle) @export("cub_proc_pending")
{
  Proc* p = proc_get(handle);
  if (p == null) return -1;
  g_proc_mu.lock();
  defer g_proc_mu.unlock();
  return (long)p.input_len;
}
// Closes stdin once the queued input is written.
fn int cub_proc_close_stdin(long handle) @export("cub_proc_close_stdin")
{
  Proc* p = proc_get(handle);
  if (p == null) return CUB_E_BAD_HANDLE;
  g_proc_mu.lock();
  p.input_close = true;
  proc_wake_pipe(g_proc_ctl[1]);
  g_proc_mu.unlock();
  return CUB_OK;
}

// TERM to the group now, KILL after PROC_KILL_MS. Pending and later output and
// input are thrown away; the exit is still delivered.
fn int cub_proc_kill(long handle) @export("cub_proc_kill")
{
  Proc* p = proc_get(handle);
  if (p == null) return CUB_E_BAD_HANDLE;
  g_proc_mu.lock();
  defer g_proc_mu.unlock();
  if (p.killed) return CUB_OK;
  p.killed = true;
  p.drop_output();
  p.drop_input();
  if (cub_os_term_group(p.pid, p.pty ? 1 : 0) == 0)
  {
    if (g_doomed_len == MAX_PROCS)
    {
      cub_os_kill_group(g_doomed[0].pgrp);
      g_doomed[0] = g_doomed[--g_doomed_len];
    }
    g_doomed[g_doomed_len++] = { p.pid, proc_now() + PROC_KILL_MS };
  }
  proc_wake_pipe(g_proc_ctl[1]);
  return CUB_OK;
}

// Takes the next piece of output (copied to `out`, at most `cap` bytes) or the
// next exit, going round the programs. 0 when nothing is waiting. The output of a
// program on a terminal goes there.
fn int cub_proc_next(CubProcEvent* ev, char* out, long cap) @export("cub_proc_next")
{
  if (ev == null || out == null || cap <= 0) return CUB_E_INVALID;
  if (!g_proc_running) return 0;
  Term* term;
  int rc = proc_next(ev, out, cap, &term);
  if (term == null) return rc;
  if (ev.kind == CUB_PROC_EXIT)
  {
    term.proc = 0;
    return rc;
  }
  // Not under the lock: the terminal answers the program (cub_proc_write).
  term.feed(out[:(sz)ev.len]);
  ev.kind = CUB_PROC_TERM;
  double next = proc_now() + TERM_FRAME_MS;
  if (next > g_proc_next_frame) g_proc_next_frame = next;
  return rc;
}

fn int proc_next(CubProcEvent* ev, char* out, long cap, Term** term)
{
  g_proc_mu.lock();
  defer g_proc_mu.unlock();
  for (int k = 1; k <= MAX_PROCS; k++)
  {
    int slot = (g_proc_cursor + k) % MAX_PROCS;
    Proc* p = &g_procs[slot];
    if (!p.used) continue;
    for (int t = 0; t < 2; t++)
    {
      int s = (p.turn + t) & 1;
      ProcRing* ring = &p.out[s];
      if (ring.len == 0) continue;
      sz n = ring.len;
      if (n > PROC_PENDING_CAP - ring.head) n = PROC_PENDING_CAP - ring.head;
      if (n > (sz)cap) n = (sz)cap;
      mem::copy(out, ring.data + ring.head, (usz)n);
      if (ring.len == PROC_PENDING_CAP) proc_wake_pipe(g_proc_ctl[1]); // it was not being read
      ring.head = (ring.head + n) % PROC_PENDING_CAP;
      ring.len -= n;
      p.turn = s ^ 1;
      g_proc_cursor = slot;
      *ev = { .handle = handle_encode(&g_proc_gens, slot), .kind = s == 0 ? CUB_PROC_STDOUT : CUB_PROC_STDERR, .len = (long)n };
      *term = p.term;
      return 1;
    }
    if (p.finished())
    {
      *ev = { .handle = handle_encode(&g_proc_gens, slot), .kind = CUB_PROC_EXIT, .code = p.code, .signal = p.sig };
      *term = p.term;
      proc_release(slot);
      g_proc_cursor = slot;
      return 1;
    }
  }
  g_proc_signal = IDLE;
  return 0;
}

// Real monotonic time, also under the screen driver's clock.
fn double cub_proc_now() @export("cub_proc_now")
{
  return proc_now();
}

// The terminal is going away: its program is told to end, and nothing of it is delivered but the exit.
fn void proc_drop_term(long handle)
{
  Proc* p = proc_get(handle);
  if (p == null) return;
  p.term = null;
  cub_proc_kill(handle);
}

fn void proc_resize_pty(long handle, CubPtySize* size)
{
  Proc* p = proc_get(handle);
  if (p == null) return;
  g_proc_mu.lock();
  if (p.fd[1] >= 0) cub_os_pty_resize(p.fd[1], size);
  g_proc_mu.unlock();
}

fn bool proc_pty_busy(long handle)
{
  Proc* p = proc_get(handle);
  if (p == null) return false;
  g_proc_mu.lock();
  defer g_proc_mu.unlock();
  return !p.exited && p.fd[1] >= 0 && cub_os_pty_busy(p.fd[1], p.pid) != 0;
}

// For runs without a window: sleeps until something is waiting (1), or until
// `timeout_ms` passed or no program is left (0). A negative timeout is none.
fn int cub_proc_wait(double timeout_ms) @export("cub_proc_wait")
{
  if (timeout_ms != timeout_ms) timeout_ms = 0.0; // NaN -> non-blocking check
  bool has_deadline = timeout_ms >= 0.0;
  double deadline = has_deadline ? proc_now() + timeout_ms : 0.0;
  while (true)
  {
    if (proc_pending()) return 1;
    bool left_any = false;
    foreach (&p : g_procs) left_any = left_any || p.used;
    if (!left_any) return 0;
    if (has_deadline && proc_now() >= deadline) return 0;
    Posix_pollfd fd = { .fd = g_proc_note[0], .events = os::POLLIN };
    CInt r = proc_poll_eintr(&fd, 1, deadline, has_deadline);
    if (r > 0)
    {
      proc_drain_pipe(g_proc_note[0]);
    }
    else if (r < 0)
    {
      return 0;
    }
  }
}
