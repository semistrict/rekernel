// Phase A, test 5: bounce a byte through two pipes, inside one of today's native images.
// Between processes: today's switch, always to another CPU, since every process has a CPU to itself.
// Between threads: they share one CPU today, so this is a real guest kernel switching by swapping native
// stacks, which is what the new design would do between processes (plus loading a window base).
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define ROUNDS 20000
static int there[2], back[2];

static double now_us(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return t.tv_sec * 1e6 + t.tv_nsec / 1e3;
}
static void *echo(void *arg) {
  char c;
  for (int i = 0; i < ROUNDS; i++)
    if (read(there[0], &c, 1) != 1 || write(back[1], &c, 1) != 1) _exit(1);
  return arg;
}
static double bounce(void) {
  char c = 'x';
  double t = now_us();
  for (int i = 0; i < ROUNDS; i++)
    if (write(there[1], &c, 1) != 1 || read(back[0], &c, 1) != 1) exit(1);
  return (now_us() - t) / ROUNDS / 2;
}

int main(void) {
  if (pipe(there) || pipe(back)) return 1;
  for (int r = 0; r < 5; r++) {
    char c = 'x';
    double t = now_us();
    for (int i = 0; i < ROUNDS; i++)
      if (write(there[1], &c, 1) != 1 || read(there[0], &c, 1) != 1) return 1;
    double alone = (now_us() - t) / ROUNDS;
    pthread_t th;
    if (pthread_create(&th, NULL, echo, NULL)) return 1;
    double threads = bounce();
    pthread_join(th, NULL);
    pid_t p = fork();
    if (p < 0) return 1;
    if (!p) {
      echo(NULL);
      _exit(0);
    }
    double procs = bounce();
    waitpid(p, NULL, 0);
    printf("one way: threads %.2f us, processes %.2f us (write+read alone, no switch: %.2f us)\n", threads, procs, alone);
  }
  return 0;
}
