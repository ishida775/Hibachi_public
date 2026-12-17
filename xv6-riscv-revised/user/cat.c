#include "kernel/types.h"
#include "kernel/fcntl.h"
#include "user/user.h"

char buf[512];

// catが現状のSUIUだと崩れるので,応急処置的にtouchbufを入れる
// TODO:lsuで順番が崩れている？
static volatile char cat_sink;

static void
touchbuf(char *p, int n)
{
  char v = 0;

  for (int i = 0; i < n; i++)
    v ^= p[i];
  cat_sink = v;
}

void cat(int fd)
{
  int n;

  while ((n = read(fd, buf, sizeof(buf))) > 0)
  {
    touchbuf(buf, n);
    if (write(1, buf, n) != n)
    {
      fprintf(2, "cat: write error\n");
      exit(1);
    }
  }
  if (n < 0)
  {
    fprintf(2, "cat: read error\n");
    exit(1);
  }
}

int main(int argc, char *argv[])
{
  int fd, i;

  if (argc <= 1)
  {
    cat(0);
    exit(0);
  }

  for (i = 1; i < argc; i++)
  {
    if ((fd = open(argv[i], O_RDONLY)) < 0)
    {
      fprintf(2, "cat: cannot open %s\n", argv[i]);
      exit(1);
    }
    cat(fd);
    close(fd);
  }
  exit(0);
}
