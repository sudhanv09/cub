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
