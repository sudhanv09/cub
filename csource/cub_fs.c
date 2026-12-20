#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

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
int cub_fs_stat(const char* path, int* is_dir, int* mode, long* size, long* mtime_ns)
{
  struct stat st;
  if (stat(path, &st) != 0) return (errno == ENOENT || errno == ENOTDIR) ? 1 : -1;
  *is_dir = S_ISDIR(st.st_mode) ? 1 : 0;
  *mode = (int)(st.st_mode & 07777);
  *size = (long)st.st_size;
  *mtime_ns = (long)st.st_mtim.tv_sec * 1000000000L + (long)st.st_mtim.tv_nsec;
  return 0;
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

// Lists a directory as name-sorted "name\n" / "dir/\n" entries (no trailing newline, no
// . or ..). On success returns 0 and sets *out (malloc'd, free with free()) and *len.
// Returns 1 when the path is missing, 2 when it is not a directory, -1 on other errors.
int cub_fs_list_dir(const char* path, char** out, long* len)
{
  struct stat st;
  if (stat(path, &st) != 0) return (errno == ENOENT || errno == ENOTDIR) ? 1 : -1;
  if (!S_ISDIR(st.st_mode)) return 2;
  DIR* d = opendir(path);
  if (!d) return -1;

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
      buf[pos++] = '\n';
    }
    free(items[i]);
  }
  free(items);
  if (rc != 0) return rc;
  if (pos > 0) pos--; // drop trailing newline
  *out = buf;
  *len = (long)pos;
  return 0;
}
