#define _GNU_SOURCE
#include <fcntl.h>
#include <grp.h>
#include <limits.h>
#include <stdint.h>
#include <pwd.h>
#include <stdio.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

#ifndef RENAME_NOREPLACE
#define RENAME_NOREPLACE (1 << 0)
#endif

int cub_get_file_mode(const char* path)
{
  struct stat st;
  if (stat(path, &st) != 0) return -1;
  return (int)(st.st_mode & 07777);
}

int cub_fsync_path(const char* path)
{
  int fd = open(path, O_RDONLY);
  if (fd < 0) return -1;
  int rc = fsync(fd);
  close(fd);
  return rc;
}

#include <dirent.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// stat(path). Returns 0 on success, 1 when the path does not exist, -1 on other errors.
// id (may be NULL): ctime in ns, device, inode.
int cub_fs_stat(const char* path, int* is_dir, int* mode, long* size, long* mtime_ns, long* id)
{
  struct stat st;
  if (stat(path, &st) != 0) return (errno == ENOENT || errno == ENOTDIR) ? 1 : -1;
  *is_dir = S_ISDIR(st.st_mode) ? 1 : 0;
  *mode = (int)(st.st_mode & 07777);
  *size = (long)st.st_size;
  *mtime_ns = (long)st.st_mtim.tv_sec * 1000000000L + (long)st.st_mtim.tv_nsec;
  if (id)
  {
    id[0] = (long)st.st_ctim.tv_sec * 1000000000L + (long)st.st_ctim.tv_nsec;
    id[1] = (long)st.st_dev;
    id[2] = (long)st.st_ino;
  }
  return 0;
}

// fopen(path, "rb") for regular files only: never waits for the other end of a FIFO.
FILE* cub_fopen_regular(const char* path)
{
  int fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
  if (fd < 0) return NULL;
  struct stat st;
  FILE* file = fstat(fd, &st) == 0 && S_ISREG(st.st_mode) ? fdopen(fd, "rb") : NULL;
  if (file == NULL) close(fd);
  return file;
}

// unlink(path). Returns 0, 1 when missing, 2 when it is a directory, -1 otherwise.
int cub_fs_remove(const char* path)
{
  if (unlink(path) == 0) return 0;
  if (errno == ENOENT || errno == ENOTDIR) return 1;
  if (errno == EISDIR) return 2;
  if (errno == EPERM)
  {
    struct stat st;
    if (stat(path, &st) == 0 && S_ISDIR(st.st_mode)) return 2;
  }
  return -1;
}

static int cmp_entry(const void* a, const void* b)
{
  // Entries are [is_dir byte][name\0]; order by name only.
  return strcmp(*(char* const*)a + 1, *(char* const*)b + 1);
}

// Lists a directory as name-sorted NUL-separated "name" / "dir/" entries (no trailing
// separator, no . or ..). On success returns 0 and sets *out (malloc'd, free with free())
// and *len.
// Returns 1 when the path is missing, 2 when it is not a directory, 3 on permission
// denied, -1 on other errors.
int cub_fs_list_dir(const char* path, char** out, long* len)
{
  struct stat st;
  if (stat(path, &st) != 0)
  {
    if (errno == ENOENT || errno == ENOTDIR) return 1;
    if (errno == EACCES || errno == EPERM) return 3;
    return -1;
  }
  if (!S_ISDIR(st.st_mode)) return 2;
  DIR* d = opendir(path);
  if (!d) return (errno == EACCES || errno == EPERM) ? 3 : -1;

  size_t pathlen = strlen(path);
  char** items = NULL;
  size_t count = 0, cap = 0, bytes = 0;
  struct dirent* e;
  int rc = 0;
  while ((e = readdir(d)) != NULL)
  {
    if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
    int is_dir = (e->d_type == DT_DIR);
    if (e->d_type == DT_UNKNOWN || e->d_type == DT_LNK)
    {
      // Follow symlinks so a link to a directory reads as a directory.
      char* full = malloc(pathlen + strlen(e->d_name) + 2);
      if (!full) { rc = -1; break; }
      sprintf(full, "%s/%s", path, e->d_name);
      struct stat es;
      is_dir = (stat(full, &es) == 0 && S_ISDIR(es.st_mode));
      free(full);
    }
    if (count == cap)
    {
      cap = cap ? cap * 2 : 64;
      char** grown = realloc(items, cap * sizeof(char*));
      if (!grown) { rc = -1; break; }
      items = grown;
    }
    size_t n = strlen(e->d_name);
    char* item = malloc(n + 2);
    if (!item) { rc = -1; break; }
    item[0] = (char)is_dir;
    memcpy(item + 1, e->d_name, n + 1);
    items[count++] = item;
    bytes += n + 2; // name, optional '/', separator
  }
  closedir(d);

  char* buf = NULL;
  if (rc == 0)
  {
    qsort(items, count, sizeof(char*), cmp_entry);
    buf = malloc(bytes + 1);
    if (!buf) rc = -1;
  }
  size_t pos = 0;
  for (size_t i = 0; i < count; i++)
  {
    if (rc == 0)
    {
      size_t n = strlen(items[i] + 1);
      memcpy(buf + pos, items[i] + 1, n);
      pos += n;
      if (items[i][0]) buf[pos++] = '/';
      buf[pos++] = '\0';
    }
    free(items[i]);
  }
  free(items);
  if (rc != 0) return rc;
  if (pos > 0) pos--; // drop trailing separator
  *out = buf;
  *len = (long)pos;
  return 0;
}

// ---------------------------------------------------------------------------
// File operations (0.4). Each returns 0 on success or a portable status code from
// cub_fs_error_code; api_text.c3 maps it to CUB_E_*. 8 is a non-regular copy source.
// ---------------------------------------------------------------------------

// Portable status codes shared with api_text.c3.
#define CUB_FS_OK        0
#define CUB_FS_NOT_FOUND 1
#define CUB_FS_EXISTS    2
#define CUB_FS_NOT_EMPTY 3
#define CUB_FS_XDEV      4
#define CUB_FS_PERM      5
#define CUB_FS_IS_DIR    6
#define CUB_FS_IO        7
#define CUB_FS_INVALID   8 // non-regular source for copy

int cub_fs_error_code(int e)
{
  if (e == 0) return CUB_FS_OK;
  if (e == ENOENT || e == ENOTDIR) return CUB_FS_NOT_FOUND;
  if (e == EEXIST) return CUB_FS_EXISTS;
  if (e == ENOTEMPTY) return CUB_FS_NOT_EMPTY;
  if (e == EXDEV) return CUB_FS_XDEV;
  if (e == EACCES || e == EPERM) return CUB_FS_PERM;
  if (e == EISDIR) return CUB_FS_IS_DIR;
  return CUB_FS_IO;
}

int cub_fs_lstat(const char* path, int* type, int* mode, int* nlink, int* uid, int* gid,
  int* target_is_dir, long* size, long* mtime_ns)
{
  struct stat st;
  if (lstat(path, &st) != 0) return cub_fs_error_code(errno);
  int t = 8; // CUB_FT_OTHER
  if (S_ISREG(st.st_mode)) t = 1;
  else if (S_ISDIR(st.st_mode)) t = 2;
  else if (S_ISLNK(st.st_mode)) t = 3;
  else if (S_ISFIFO(st.st_mode)) t = 4;
  else if (S_ISSOCK(st.st_mode)) t = 5;
  else if (S_ISCHR(st.st_mode)) t = 6;
  else if (S_ISBLK(st.st_mode)) t = 7;
  *type = t;
  *mode = (int)(st.st_mode & 07777);
  *nlink = (int)st.st_nlink;
  *uid = (int)st.st_uid;
  *gid = (int)st.st_gid;
  *size = (long)st.st_size;
  *mtime_ns = (long)st.st_mtim.tv_sec * 1000000000L + (long)st.st_mtim.tv_nsec;
  int tid = 0;
  if (t == 3)
  {
    struct stat ts;
    if (stat(path, &ts) == 0) tid = S_ISDIR(ts.st_mode) ? 1 : 0;
    else tid = -1;
  }
  *target_is_dir = tid;
  return 0;
}

// Full link target length in *len; copies into out only when the whole target fits in cap.
int cub_fs_readlink(const char* path, char* out, long cap, long* len)
{
  size_t size = 256;
  char* buf = NULL;
  long n = 0;
  for (;;)
  {
    char* grown = realloc(buf, size);
    if (!grown)
    {
      free(buf);
      return cub_fs_error_code(ENOMEM);
    }
    buf = grown;
    ssize_t r = readlink(path, buf, size);
    if (r < 0)
    {
      int e = errno;
      free(buf);
      return cub_fs_error_code(e);
    }
    if ((size_t)r < size)
    {
      n = (long)r;
      break;
    }
    if (size > (size_t)(1 << 20))
    {
      free(buf);
      return cub_fs_error_code(ENAMETOOLONG);
    }
    size *= 2;
  }
  *len = n;
  if (out != NULL && cap >= n && n > 0) memcpy(out, buf, (size_t)n);
  free(buf);
  return 0;
}

// Never overwrites: renameat2(RENAME_NOREPLACE) where available, else a lstat check
// followed by rename.
int cub_fs_rename(const char* from, const char* to)
{
#ifdef SYS_renameat2
  if (syscall(SYS_renameat2, AT_FDCWD, from, AT_FDCWD, to, RENAME_NOREPLACE) == 0) return 0;
  int e = errno;
  if (e != EINVAL && e != ENOSYS && e != EOPNOTSUPP) return cub_fs_error_code(e);
#else
  (void)from;
  (void)to;
#endif
  struct stat st;
  if (lstat(to, &st) == 0) return cub_fs_error_code(EEXIST);
  if (errno != ENOENT && errno != ENOTDIR) return cub_fs_error_code(errno);
  if (rename(from, to) != 0) return cub_fs_error_code(errno);
  return 0;
}

static int copy_write_all(int fd, const char* buf, size_t len)
{
  while (len > 0)
  {
    ssize_t n = write(fd, buf, len);
    if (n < 0)
    {
      if (errno == EINTR) continue;
      return errno;
    }
    buf += n;
    len -= (size_t)n;
  }
  return 0;
}

// Regular files only, keeps the source mode, never overwrites. Writes to a temp file in
// the target directory and links it into place (rename fallback) so a failure leaves
// nothing behind.
int cub_fs_copy(const char* from, const char* to)
{
  struct stat src;
  if (lstat(from, &src) != 0) return cub_fs_error_code(errno);
  if (!S_ISREG(src.st_mode)) return CUB_FS_INVALID;
  struct stat dst;
  if (lstat(to, &dst) == 0) return cub_fs_error_code(EEXIST);
  if (errno != ENOENT && errno != ENOTDIR) return cub_fs_error_code(errno);

  // O_NONBLOCK keeps a FIFO swapped in after lstat from blocking; fstat verifies the
  // opened descriptor is still a regular file before reading.
  int in = open(from, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
  if (in < 0) return errno == ELOOP ? CUB_FS_INVALID : cub_fs_error_code(errno);
  if (fstat(in, &src) != 0)
  {
    int e = errno;
    close(in);
    return cub_fs_error_code(e);
  }
  if (!S_ISREG(src.st_mode))
  {
    close(in);
    return CUB_FS_INVALID;
  }
  int fl = fcntl(in, F_GETFL);
  if (fl < 0 || fcntl(in, F_SETFL, fl & ~O_NONBLOCK) < 0)
  {
    int e = errno;
    close(in);
    return cub_fs_error_code(e);
  }

  const char* slash = strrchr(to, '/');
  size_t dirlen = slash ? (size_t)(slash - to + 1) : 0;
  if (slash && slash[1] == '\0')
  {
    close(in);
    return CUB_FS_INVALID; // trailing slash names a directory, not a regular file
  }
  size_t tmplen = dirlen + sizeof(".cubtmp.XXXXXX");
  char* tmp = malloc(tmplen);
  if (!tmp)
  {
    close(in);
    return cub_fs_error_code(ENOMEM);
  }
  if (dirlen > 0) memcpy(tmp, to, dirlen);
  strcpy(tmp + dirlen, ".cubtmp.XXXXXX");
  int out = mkstemp(tmp);
  if (out < 0)
  {
    int e = errno;
    free(tmp);
    close(in);
    return cub_fs_error_code(e);
  }

  int rc = 0;
  char buf[65536];
  for (;;)
  {
    ssize_t n = read(in, buf, sizeof buf);
    if (n < 0)
    {
      if (errno == EINTR) continue;
      rc = errno;
      break;
    }
    if (n == 0) break;
    rc = copy_write_all(out, buf, (size_t)n);
    if (rc != 0) break;
  }
  if (rc == 0 && fchmod(out, (mode_t)(src.st_mode & 07777)) != 0) rc = errno;
  if (close(out) != 0 && rc == 0) rc = errno;
  if (close(in) != 0 && rc == 0) rc = errno;

  if (rc == 0)
  {
    if (link(tmp, to) != 0)
    {
      int le = errno;
      if (le == EEXIST)
      {
        rc = EEXIST;
      }
      else if (le == EPERM || le == EOPNOTSUPP || le == ENOSYS || le == EXDEV)
      {
        struct stat st;
        if (lstat(to, &st) == 0) rc = EEXIST;
        else if (errno != ENOENT && errno != ENOTDIR) rc = errno;
        else if (rename(tmp, to) != 0) rc = errno;
      }
      else
      {
        rc = le;
      }
    }
  }
  unlink(tmp);
  free(tmp);
  return cub_fs_error_code(rc);
}

int cub_fs_mkdir(const char* path, int mode)
{
  if (mkdir(path, (mode_t)(mode & 07777)) != 0) return cub_fs_error_code(errno);
  return 0;
}

int cub_fs_rmdir(const char* path)
{
  if (rmdir(path) != 0) return cub_fs_error_code(errno);
  return 0;
}

int cub_fs_chmod(const char* path, int mode)
{
  if (chmod(path, (mode_t)(mode & 07777)) != 0) return cub_fs_error_code(errno);
  return 0;
}

int cub_fs_symlink(const char* target, const char* link)
{
  if (symlink(target, link) != 0) return cub_fs_error_code(errno);
  return 0;
}

// Creates the file when missing; otherwise sets its mtime to now (following symlinks).
int cub_fs_touch(const char* path)
{
  int fd = open(path, O_WRONLY | O_CREAT | O_EXCL, 0644);
  if (fd >= 0)
  {
    if (close(fd) != 0) return cub_fs_error_code(errno);
    return 0;
  }
  int e = errno;
  if (e != EEXIST) return cub_fs_error_code(e);
  if (utimensat(AT_FDCWD, path, NULL, 0) != 0) return cub_fs_error_code(errno);
  return 0;
}

int cub_fs_user_name(int uid, char* out, long cap, long* len)
{
  long size = sysconf(_SC_GETPW_R_SIZE_MAX);
  if (size < 1024) size = 1024;
  char* buf = NULL;
  struct passwd pw;
  struct passwd* res = NULL;
  int rc;
  for (;;)
  {
    char* grown = realloc(buf, (size_t)size);
    if (!grown)
    {
      free(buf);
      return cub_fs_error_code(ENOMEM);
    }
    buf = grown;
    rc = getpwuid_r((uid_t)uid, &pw, buf, (size_t)size, &res);
    if (rc == ERANGE)
    {
      size *= 2;
      continue;
    }
    break;
  }
  if (rc != 0 || !res)
  {
    free(buf);
    return cub_fs_error_code(rc != 0 ? rc : ENOENT);
  }
  size_t n = strlen(pw.pw_name);
  *len = (long)n;
  if (out != NULL && cap >= *len && n > 0) memcpy(out, pw.pw_name, n);
  free(buf);
  return 0;
}

int cub_fs_group_name(int gid, char* out, long cap, long* len)
{
  long size = sysconf(_SC_GETGR_R_SIZE_MAX);
  if (size < 1024) size = 1024;
  char* buf = NULL;
  struct group gr;
  struct group* res = NULL;
  int rc;
  for (;;)
  {
    char* grown = realloc(buf, (size_t)size);
    if (!grown)
    {
      free(buf);
      return cub_fs_error_code(ENOMEM);
    }
    buf = grown;
    rc = getgrgid_r((gid_t)gid, &gr, buf, (size_t)size, &res);
    if (rc == ERANGE)
    {
      size *= 2;
      continue;
    }
    break;
  }
  if (rc != 0 || !res)
  {
    free(buf);
    return cub_fs_error_code(rc != 0 ? rc : ENOENT);
  }
  size_t n = strlen(gr.gr_name);
  *len = (long)n;
  if (out != NULL && cap >= *len && n > 0) memcpy(out, gr.gr_name, n);
  free(buf);
  return 0;
}

// A 64-bit hash of a regular file's bytes, to tell whether its content changed. Returns 0,
// or -1 when it cannot be read or is not a regular file.
int cub_fs_hash(const char* path, long* out)
{
  // O_NONBLOCK: a FIFO must not block the open.
  int fd = open(path, O_RDONLY | O_NONBLOCK);
  if (fd < 0) return -1;
  struct stat st;
  if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode))
  {
    close(fd);
    return -1;
  }
  uint64_t buf[8192];
  uint64_t h = 0xcbf29ce484222325ULL, total = 0;
  for (;;)
  {
    size_t have = 0;
    while (have < sizeof buf)
    {
      ssize_t n = read(fd, (char*)buf + have, sizeof buf - have);
      if (n < 0 && errno == EINTR) continue;
      if (n < 0)
      {
        close(fd);
        return -1;
      }
      if (n == 0) break;
      have += (size_t)n;
    }
    if (have == 0) break;
    total += have;
    memset((char*)buf + have, 0, (8 - have % 8) % 8);
    for (size_t i = 0; i < (have + 7) / 8; i++)
    {
      h ^= buf[i];
      h = ((h << 27) | (h >> 37)) * 0x9e3779b97f4a7c15ULL;
    }
    if (have < sizeof buf) break;
  }
  close(fd);
  *out = (long)((h ^ total) * 0x9e3779b97f4a7c15ULL);
  return 0;
}

// The path a write to `path` should replace: what its chain of symlinks leads to, whether or
// not anything is there yet. Returns 0, or -1 for a loop or a name too long.
int cub_fs_follow(const char* path, char* out, long cap)
{
  if (snprintf(out, (size_t)cap, "%s", path) >= cap) return -1;
  for (int hops = 0; hops < 40; hops++)
  {
    char target[PATH_MAX];
    ssize_t n = readlink(out, target, sizeof target - 1);
    if (n < 0) return 0; // not a link, or nothing there
    target[n] = 0;
    char* slash = strrchr(out, '/');
    size_t keep = target[0] == '/' || !slash ? 0 : (size_t)(slash - out) + 1;
    if (keep + (size_t)n >= (size_t)cap) return -1;
    memcpy(out + keep, target, (size_t)n + 1);
  }
  return -1;
}

// Replaces the (empty) temp file by one made with the permissions of an ordinary new file:
// 0666 less the umask, or what a default ACL says. Returns its descriptor, or -1.
int cub_fs_create_plain(const char* path)
{
  if (unlink(path) != 0) return -1;
  return open(path, O_WRONLY | O_CREAT | O_EXCL, 0666);
}

// 1 when the effective user may write `path` (for a directory: create entries in it),
// 0 otherwise, including a missing path and a read-only filesystem.
int cub_fs_writable(const char* path)
{
  struct stat st;
  if (stat(path, &st) != 0) return 0;
  int mode = S_ISDIR(st.st_mode) ? W_OK | X_OK : W_OK;
  return faccessat(AT_FDCWD, path, mode, AT_EACCESS) == 0 ? 1 : 0;
}

// Canonical name of `path`: symlinks, "." and ".." resolved; when only the last component
// is missing, the resolved directory plus that name. Sets *len to the full length and
// copies into out only when it fits in cap.
int cub_fs_realpath(const char* path, char* out, long cap, long* len)
{
  const char* name = "";
  char* real = realpath(path, NULL);
  if (!real)
  {
    if (errno != ENOENT) return cub_fs_error_code(errno);
    const char* slash = strrchr(path, '/');
    name = slash ? slash + 1 : path;
    if (!*name || !strcmp(name, ".") || !strcmp(name, "..")) return CUB_FS_NOT_FOUND;
    char* dir = !slash ? strdup(".") : strndup(path, slash == path ? 1 : (size_t)(slash - path));
    if (!dir) return CUB_FS_IO;
    real = realpath(dir, NULL);
    int e = errno;
    free(dir);
    if (!real) return cub_fs_error_code(e);
  }
  size_t n = strlen(real);
  size_t name_len = strlen(name);
  size_t sep = name_len > 0 && real[n - 1] != '/' ? 1 : 0;
  *len = (long)(n + sep + name_len);
  if (*len <= cap && out)
  {
    memcpy(out, real, n);
    if (sep) out[n] = '/';
    memcpy(out + n + sep, name, name_len);
  }
  free(real);
  return CUB_FS_OK;
}
