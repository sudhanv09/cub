// OS primitives for background programs (src/api_proc.c3): spawning, the pipes,
// reaping and signals. Kept in C for the system structures and constants.
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <spawn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <termios.h>
#include <unistd.h>

extern char** environ;

typedef struct
{
  int pid;
  int pidfd;
  int fd[3]; // our ends of stdin, stdout, stderr; -1 when there is none
} CubChild;

// The size of a pseudo-terminal, in cells and in pixels.
typedef struct
{
  int cols;
  int rows;
  int width;
  int height;
} CubPtySize;

void cub_os_close(int fd)
{
  if (fd >= 0) close(fd);
}

// Close-on-exec pipe whose ends are never 0..2, so the dup2s in the child
// cannot overwrite one another when cub was started with a closed descriptor.
static int cloexec_pipe(int fds[2])
{
  if (pipe2(fds, O_CLOEXEC) != 0) return -1;
  for (int i = 0; i < 2; i++)
  {
    if (fds[i] > 2) continue;
    int moved = fcntl(fds[i], F_DUPFD_CLOEXEC, 3);
    if (moved < 0)
    {
      close(fds[0]);
      close(fds[1]);
      return -1;
    }
    close(fds[i]);
    fds[i] = moved;
  }
  return 0;
}

static void nonblocking(int fd)
{
  fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
}

// Non-blocking close-on-exec pipe, for waking a thread.
int cub_os_wake_pipe(int fds[2])
{
  if (cloexec_pipe(fds) != 0) return -1;
  nonblocking(fds[0]);
  nonblocking(fds[1]);
  return 0;
}

static void ignore_signal(int sig) { (void)sig; }

void cub_os_signals(void)
{
  // A handler rather than SIG_IGN: exec resets it, so programs keep the default.
  signal(SIGPIPE, ignore_signal);
  // An inherited SIG_IGN would reap children behind our back.
  signal(SIGCHLD, SIG_DFL);
}

// `list` is `len` bytes of NUL-terminated strings; returns a NULL-terminated
// vector pointing into it with `extra` more free entries, and its count.
static char** split(const char* list, int64_t len, size_t extra, size_t* count)
{
  size_t n = 0;
  for (int64_t i = 0; i < len; i++) n += list[i] == '\0';
  char** v = malloc((n + extra + 1) * sizeof *v);
  if (!v) return NULL;
  const char* s = list;
  for (size_t i = 0; i < n; i++, s += strlen(s) + 1) v[i] = (char*)s;
  v[n] = NULL;
  *count = n;
  return v;
}

// Our environment with the NAME=value entries of `over` replacing or adding.
static char** merge_env(const char* over, int64_t len)
{
  size_t have = 0, n = 0;
  while (environ[have]) have++;
  char** add = split(over, len, 0, &n);
  if (!add) return NULL;
  char** envp = malloc((have + n + 1) * sizeof *envp);
  if (envp)
  {
    size_t out = 0;
    for (size_t i = 0; i < have; i++)
    {
      int replaced = 0;
      for (size_t j = 0; j < n && !replaced; j++)
      {
        size_t name = strcspn(add[j], "=") + 1; // with the '='
        replaced = strncmp(environ[i], add[j], name) == 0;
      }
      if (!replaced) envp[out++] = environ[i];
    }
    for (size_t j = 0; j < n; j++) envp[out++] = add[j];
    envp[out] = NULL;
  }
  free(add);
  return envp;
}

int cub_os_pty_resize(int fd, const CubPtySize* size)
{
  struct winsize ws = { .ws_row = (unsigned short)size->rows, .ws_col = (unsigned short)size->cols,
                        .ws_xpixel = (unsigned short)size->width, .ws_ypixel = (unsigned short)size->height };
  return ioctl(fd, TIOCSWINSZ, &ws);
}

// Opens a pseudo-terminal: our end twice, for writing and for reading, as if it were two
// pipes, and the name of the program's end. Returns 0 or an errno.
static int open_pty(const CubPtySize* size, int* in, int* out, char* name, size_t cap)
{
  int fd = posix_openpt(O_RDWR | O_NOCTTY | O_CLOEXEC);
  if (fd < 0) return errno;
  *out = fcntl(fd, F_DUPFD_CLOEXEC, 3);
  *in = fcntl(fd, F_DUPFD_CLOEXEC, 3);
  int rc = *out < 0 || *in < 0 || grantpt(fd) != 0 || unlockpt(fd) != 0 ? errno : ptsname_r(fd, name, cap);
  struct termios tio;
  if (!rc && tcgetattr(fd, &tio) == 0)
  {
    tio.c_iflag |= IUTF8; // so that the line editing of the kernel erases whole characters
    tcsetattr(fd, TCSANOW, &tio);
  }
  if (!rc && cub_os_pty_resize(fd, size) != 0) rc = errno;
  close(fd);
  return rc;
}

// The program in the foreground of the terminal is not the one it was started with.
int cub_os_pty_busy(int fd, int pid)
{
  pid_t front = tcgetpgrp(fd);
  return front > 0 && front != pid;
}

// Starts argv[0] (looked up in PATH) in its own process group; with `pty` in a session of its
// own on a new terminal of that size, which is then all three of its streams. Returns 0, or -1
// with the reason in `err`.
int cub_os_spawn(const char* args, int64_t args_len, const char* env, int64_t env_len, const char* cwd,
                 int want_stdin, const CubPtySize* pty, CubChild* child, char* err, int64_t errcap)
{
  char tty[64];
  size_t argc = 0;
  char** argv = split(args, args_len, 0, &argc);
  char** envp = merge_env(env, env_len);
  int in[2] = { -1, -1 }, out[2] = { -1, -1 }, errp[2] = { -1, -1 };
  int rc = 0;
  pid_t pid = -1;
  int pidfd = -1;

  if (!argv || !envp) rc = ENOMEM;
  if (!rc && cwd)
  {
    // Checked here so the message can say that the directory is at fault.
    struct stat st;
    if (stat(cwd, &st) != 0) rc = errno;
    else if (!S_ISDIR(st.st_mode)) rc = ENOTDIR;
    else if (access(cwd, X_OK) != 0) rc = errno;
    if (rc)
    {
      snprintf(err, (size_t)errcap, "cannot run %s in %s: %s", argv[0], cwd, strerror(rc));
      goto done;
    }
  }
  if (!rc && pty)
  {
    rc = open_pty(pty, &in[1], &out[0], tty, sizeof tty);
  }
  else if (!rc && ((want_stdin && cloexec_pipe(in) != 0) || cloexec_pipe(out) != 0 || cloexec_pipe(errp) != 0))
  {
    rc = errno;
  }
  if (!rc)
  {
    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attr;
    posix_spawn_file_actions_init(&actions);
    posix_spawnattr_init(&attr);

    // Opened after setsid, the terminal becomes the controlling one.
    if (pty) rc = posix_spawn_file_actions_addopen(&actions, 0, tty, O_RDWR, 0);
    else if (want_stdin) rc = posix_spawn_file_actions_adddup2(&actions, in[0], 0);
    else rc = posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0);
    if (!rc) rc = posix_spawn_file_actions_adddup2(&actions, pty ? 0 : out[1], 1);
    if (!rc) rc = posix_spawn_file_actions_adddup2(&actions, pty ? 0 : errp[1], 2);
    if (!rc && cwd) rc = posix_spawn_file_actions_addchdir_np(&actions, cwd);
    if (!rc) rc = posix_spawn_file_actions_addclosefrom_np(&actions, 3);

    sigset_t all, none;
    sigfillset(&all);
    sigemptyset(&none);
    posix_spawnattr_setsigdefault(&attr, &all);
    posix_spawnattr_setsigmask(&attr, &none);
    posix_spawnattr_setpgroup(&attr, 0);
    posix_spawnattr_setflags(&attr, (short)((pty ? POSIX_SPAWN_SETSID : POSIX_SPAWN_SETPGROUP) | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK));

    // Reports the failure of exec and of the file actions as its result.
    if (!rc) rc = posix_spawnp(&pid, argv[0], &actions, &attr, argv, envp);
    posix_spawn_file_actions_destroy(&actions);
    posix_spawnattr_destroy(&attr);
  }
  // The child has its ends. Closed before pidfd_open, so that at the descriptor
  // limit there is one for it and a started program is not killed again.
  cub_os_close(in[0]);
  cub_os_close(out[1]);
  cub_os_close(errp[1]);
  in[0] = out[1] = errp[1] = -1;
  if (!rc)
  {
    pidfd = (int)syscall(SYS_pidfd_open, pid, 0);
    if (pidfd < 0)
    {
      rc = errno;
      kill(-pid, SIGKILL);
      while (waitpid(pid, NULL, 0) < 0 && errno == EINTR) {}
    }
  }
  if (rc) snprintf(err, (size_t)errcap, "cannot run %s: %s", argv ? argv[0] : "program", strerror(rc));

done:
  // Still open only when the directory check failed or a pipe could not be made.
  cub_os_close(in[0]);
  cub_os_close(out[1]);
  cub_os_close(errp[1]);
  free(argv);
  free(envp);
  if (rc)
  {
    cub_os_close(in[1]);
    cub_os_close(out[0]);
    cub_os_close(errp[0]);
    return -1;
  }
  child->pid = pid;
  child->pidfd = pidfd;
  child->fd[0] = in[1];
  child->fd[1] = out[0];
  child->fd[2] = errp[0];
  for (int i = 0; i < 3; i++)
    if (child->fd[i] >= 0) nonblocking(child->fd[i]);
  return 0;
}

// Bytes read, 0 at end of file or on error, -1 when there is nothing yet.
int64_t cub_os_read(int fd, char* buf, int64_t len)
{
  ssize_t n;
  do n = read(fd, buf, (size_t)len);
  while (n < 0 && errno == EINTR);
  if (n >= 0) return n;
  return errno == EAGAIN ? -1 : 0;
}

// Bytes written, 0 when the pipe is full, -1 when it cannot be written any more.
int64_t cub_os_write(int fd, const char* buf, int64_t len)
{
  ssize_t n;
  do n = write(fd, buf, (size_t)len);
  while (n < 0 && errno == EINTR);
  if (n >= 0) return n;
  return errno == EAGAIN ? 0 : -1;
}

int64_t cub_os_readable(int fd)
{
  int n = 0;
  return ioctl(fd, FIONREAD, &n) == 0 ? n : 0;
}

// 1 when `pid` ended and was reaped (`code` is its exit status, or 128 + signal),
// 0 while it runs.
int cub_os_reap(int pid, int block, int* code, int* sig)
{
  int status = 0;
  pid_t r;
  do r = waitpid(pid, &status, block ? 0 : WNOHANG);
  while (r < 0 && errno == EINTR);
  if (r == 0) return 0;
  *sig = r > 0 && WIFSIGNALED(status) ? WTERMSIG(status) : 0;
  *code = r < 0 ? 255 : *sig ? 128 + *sig : WEXITSTATUS(status);
  return 1;
}

// Asks the group to end; an interactive shell ignores TERM, but not that its terminal hung up.
// 0 when the group had a member.
int cub_os_term_group(int pgrp, int pty) { return kill(-pgrp, pty ? SIGHUP : SIGTERM); }
void cub_os_kill_group(int pgrp) { kill(-pgrp, SIGKILL); }
int cub_os_group_alive(int pgrp) { return kill(-pgrp, 0) == 0; }
