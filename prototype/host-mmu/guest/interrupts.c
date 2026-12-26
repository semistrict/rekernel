// A guest program for host.c, about what it does with a program that never asks for interrupts: interrupts [ROUNDS]
// Run it with GUEST_TICK_US=50 as well, which stops it at many more places.
#define _GNU_SOURCE
#include <errno.h>
#include <pthread.h>
#include <setjmp.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/time.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static int rounds = 20, failed;
static void check(const char *name, int ok) {
  printf("%s %s\n", ok ? "ok" : "NOT OK", name);
  fflush(stdout);
  failed |= !ok;
}
static double now(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return t.tv_sec + t.tv_nsec / 1e9;
}

static volatile sig_atomic_t alarms;
static double scratch[64];
static void on_alarm(int sig) {  // uses the stack, floating point, a system call and errno
  volatile char frame[4096];
  memset((void *)frame, sig, sizeof frame);
  for (int i = 0; i < 64; i++) scratch[i] = scratch[i] * 0.5 + alarms;
  (void)getppid();
  errno = EDOM;
  alarms++;
}
static void timer(long us) {
  struct itimerval t = {{0, us}, {0, us}};
  setitimer(ITIMER_REAL, &t, NULL);
}

// A leaf function with locals in the red zone below the stack pointer, and all registers in use.
__attribute__((noinline)) static uint64_t leaf(uint64_t x, int n) {
  volatile uint64_t s[12];
  for (int i = 0; i < 12; i++) s[i] = x + (uint64_t)i;
  double a = 1.0, b = 0.5;
  for (int i = 0; i < n; i++) {
    x ^= x << 13, x ^= x >> 7, x ^= x << 17;
    s[i % 12] += x;
    a = a * 0.999 + b, b = b * 0.5 + (double)(x & 7);
  }
  for (int i = 0; i < 12; i++) x += s[i];
  return x + (uint64_t)(a * 1000) + (uint64_t)(b * 1000);
}
static void computes(void) {
  uint64_t want = leaf(88172645463325252ull, 1000000);
  int ok = 1, before = alarms;
  timer(200);
  for (int i = 0; i < rounds * 4; i++) ok &= leaf(88172645463325252ull, 1000000) == want;
  timer(0);
  check("the same results with signal handlers in between", ok && alarms > before + 10);
}

// fork() winds the whole stack up and down again. No handler may run meanwhile.
__attribute__((noinline)) static int deep(int n, int *depth) {
  int local[4] = {n, n + 1, n + 2, n + 3};
  int r;
  if (!n) {
    pid_t child = fork();
    if (!child) _exit(7);
    int status;
    while (waitpid(child, &status, 0) < 0 && errno == EINTR) {}
    r = child > 0 && WIFEXITED(status) && WEXITSTATUS(status) == 7;
  } else r = deep(n - 1, depth);
  if (local[0] != n || local[3] != n + 3) return 0;
  ++*depth;
  return r;
}
static void forks(void) {
  int ok = 1, before = alarms;
  timer(100);
  for (int i = 0; i < rounds * 10; i++) {
    int depth = 0;
    ok &= deep(200, &depth) && depth == 201;
  }
  timer(0);
  check("fork() from deep down with signal handlers in between", ok && alarms > before);
}

static sigjmp_buf out;
static void on_leave(int sig) { siglongjmp(out, sig); }
static void leaves(void) {
  signal(SIGALRM, on_leave);
  volatile int in_loop = 0, before = 0, wrong = 0;
  for (volatile int i = 0; i < rounds * 10; i++) {
    volatile uint64_t spin = 0;
    int sig = sigsetjmp(out, 1);
    if (!sig) {
      ualarm(300, 0);
      for (;;) spin++;
    }
    if (sig != SIGALRM) wrong++;
    else if (spin) in_loop++;
    else before++;  // on the way out of ualarm()
  }
  signal(SIGALRM, on_alarm);
  printf("%d handlers left the loop, %d came before it began, %d were wrong\n", in_loop, before, wrong);
  check("handlers that leave an endless loop with siglongjmp()", !wrong && in_loop > before && in_loop + before == rounds * 10);
}

// longjmp() is an exception of wasm. Another task's may come between its throw and its catch.
__attribute__((noinline)) static void thrower(jmp_buf env, int value) { longjmp(env, value); }
static void *throws(void *arg) {
  long ok = 1;
  for (volatile int i = 1; i < rounds * 5000; i++) {
    jmp_buf env;
    volatile int got = setjmp(env);
    if (!got) thrower(env, i + (int)(long)arg);
    ok &= got == i + (int)(long)arg;
  }
  return (void *)ok;
}
static void exceptions(void) {
  pthread_t t[8];
  long ok = 1;
  timer(200);
  for (long i = 0; i < 8; i++) pthread_create(&t[i], NULL, throws, (void *)(i << 20));
  for (int i = 0; i < 8; i++) {
    void *r;
    pthread_join(t[i], &r);
    ok &= (long)r;
  }
  timer(0);
  check("longjmp() in 8 threads", ok);
}

// Threads that spin, more than there are CPUs: each waits for the one before, without a system call.
static _Atomic int turn;
static void *spins(void *arg) {
  while (atomic_load_explicit(&turn, memory_order_relaxed) != (int)(long)arg) {}
  atomic_fetch_add(&turn, 1);
  return NULL;
}
static void spinners(void) {
  enum { n = 9 };
  pthread_t t[n];
  double from = now();
  for (long i = 0; i < n; i++) pthread_create(&t[i], NULL, spins, (void *)(n - 1 - i));
  for (int i = 0; i < n; i++) pthread_join(t[i], NULL);
  printf("%d threads that spin took turns in %.0f ms\n", n, (now() - from) * 1e3);
  check("threads that spin get off the CPU", turn == n);
}

static void kills(void) {
  int ok = 1;
  double worst = 0;
  for (int i = 0; i < rounds; i++) {
    _Atomic int *up = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
    pid_t child = fork();
    if (!child) for (*up = 1;;) {}
    while (!*up) usleep(100);
    double from = now();
    kill(child, i & 1 ? SIGKILL : SIGTERM);
    int status;
    waitpid(child, &status, 0);
    if (now() - from > worst) worst = now() - from;
    ok &= WIFSIGNALED(status) && WTERMSIG(status) == (i & 1 ? SIGKILL : SIGTERM);
    munmap(up, 4096);
  }
  printf("a process in an endless loop was gone %.1f ms after kill(), at worst\n", worst * 1e3);
  check("kill() ends an endless loop", ok);
}

int main(int argc, char **argv) {
  if (argc > 1) rounds = atoi(argv[1]);
  struct sigaction sa = {.sa_handler = on_alarm, .sa_flags = SA_RESTART};
  sigaction(SIGALRM, &sa, NULL);
  computes();
  forks();
  leaves();
  exceptions();
  spinners();
  kills();
  printf("%d signal handlers ran\n", (int)alarms);
  return failed;
}
