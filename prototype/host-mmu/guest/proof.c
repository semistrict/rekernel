// What a program needs from its address space, on a real guest kernel, with times. Built apart from the kernel for the
// new host, linked into the image for today's: the same source, so that the two compare.
//
//   proof [THREADS [SLEEPERS]]
#define _GNU_SOURCE
#include <errno.h>
#include <pthread.h>
#include <sched.h>
#include <spawn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern char **environ;

static double now_us(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return t.tv_sec * 1e6 + t.tv_nsec / 1e3;
}
static void result(const char *name, int ok, const char *format, double value) {
  printf("%-8s %-39s ", ok ? "ok" : "NOT OK", name);
  printf(format, value);
  putchar('\n');
  fflush(stdout);
}
static int wait_for(pid_t pid) {
  int status;
  while (waitpid(pid, &status, 0) != pid)
    if (errno != EINTR) return -1;
  return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}

// ---- Page faults ----

static void faults(size_t mib, int read_first) {
  size_t size = mib << 20;
  double t = now_us();
  char *p = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
  int ok = p != MAP_FAILED;
  for (size_t i = 0; ok && read_first && i < size; i += 4096) ok = p[i] == 0;
  for (size_t i = 0; ok && i < size; i += 4096) p[i] = (char)(i >> 12);
  t = now_us() - t;
  for (size_t i = 0; ok && i < size; i += 4096) ok = p[i] == (char)(i >> 12) && p[i + 1] == 0;
  double again = now_us();
  for (size_t i = 0; ok && i < size; i += 4096) p[i]++;
  again = now_us() - again;
  double unmap = now_us();
  munmap(p, size);
  unmap = now_us() - unmap;
  if (read_first) {
    result("memory first read, then written", ok, "%.0f us per MiB", t / mib);
    return;
  }
  result("memory first written", ok, "%.0f us per MiB", t / mib);
  result("  once more", ok, "%.1f us per MiB", again / mib);
  result("  munmap", ok, "%.1f us per MiB", unmap / mib);
}

// As malloc() does: a page at a time. What was given back has to come as new memory again.
static void heap(int mib) {
  char *start = (char *)syscall(SYS_brk, 0), *end = start;
  start += -(uintptr_t)start & 4095;
  int ok = 1;
  double t = 0;
  for (int round = 0; round < 3; round++) {
    double from = now_us();
    for (end = start; ok && end < start + ((size_t)mib << 20); end += 4096) {
      ok = (char *)syscall(SYS_brk, end + 4096) == end + 4096 && end[0] == 0 && end[4095] == 0;
      memset(end, 5, 4096);
    }
    t = now_us() - from;
    for (char *p = start; ok && p < end; p += 4096) ok = p[0] == 5 && p[4095] == 5;
    char *keep = round ? start + 5 * 4096 : start + (((size_t)mib << 20) - 3 * 4096);
    ok = ok && (char *)syscall(SYS_brk, keep) == keep && keep[-1] == 5;
    for (char *p = keep; ok && p < end; p += 4096) {
      ok = (char *)syscall(SYS_brk, p + 4096) == p + 4096 && p[0] == 0 && p[4095] == 0;
      memset(p, 6, 4096);
    }
    ok = ok && (char *)syscall(SYS_brk, start) == start;
  }
  result("heap grown a page at a time", ok, "%.0f us per MiB", t / mib);
}

// ---- fork ----

#define DEPTH 200
static uint32_t *shared;  // tells the parent what the child saw
// Values in the frames of the native call stack, which fork() has to copy: checked on the way out.
__attribute__((noinline)) static int deep(int n, uint32_t seed, pid_t *pid) {
  volatile uint32_t mine = seed * 2654435761u + (uint32_t)n;
  uint32_t live = seed ^ (uint32_t)n;
  int bad = n ? deep(n - 1, seed * 31 + 7, pid) : ((*pid = fork()), 0);
  return bad + (mine != seed * 2654435761u + (uint32_t)n) + (live != (seed ^ (uint32_t)n));
}
static int value = 1;
static void forks(int rounds) {
  char *heap = malloc(1 << 20);
  memset(heap, 7, 1 << 20);
  int ok = 1;
  double t = 0, plain;
  for (int i = 0; i < rounds; i++) {
    pid_t pid;
    double start = now_us();
    int bad = deep(DEPTH, (uint32_t)i, &pid);
    if (pid == 0) {
      value = 2;  // copy on write: the parent must not see these
      memset(heap, 8, 1 << 20);
      _exit(bad ? 1 : heap[12345] == 8 && value == 2 ? 42 : 2);
    }
    if (pid < 0 || bad) ok = 0;
    if (wait_for(pid) != 42) ok = 0;
    t += now_us() - start;
    for (int k = 0; k < 1 << 20; k += 512) ok &= heap[k] == 7;
    ok &= value == 1;
  }
  result("fork 200 calls deep, copy on write", ok, "%.0f us with exit and wait", t / rounds);
  plain = now_us();
  for (int i = 0; i < rounds; i++) {
    pid_t pid = fork();
    if (pid == 0) _exit(3);
    ok &= wait_for(pid) == 3;
  }
  result("fork, exit, wait", ok, "%.0f us", (now_us() - plain) / rounds);
  free(heap);
}

// ---- execve ----

static void execs(int rounds) {
  int ok = 1;
  double t = now_us();
  for (int i = 0; i < rounds; i++) {
    pid_t pid = fork();
    if (pid == 0) {
      char *argv[] = {"proof", "child", "with an argument", NULL}, *env[] = {"PROOF=yes", NULL};
      execve("/bin/proof", argv, env);
      _exit(1);
    }
    ok &= wait_for(pid) == 77;
  }
  result("fork, execve, exit, wait", ok, "%.0f us", (now_us() - t) / rounds);
  t = now_us();
  for (int i = 0; i < rounds; i++) {
    char *argv[] = {"proof", "child", "with an argument", NULL}, *env[] = {"PROOF=yes", NULL};
    pid_t pid = 0;
    ok &= posix_spawn(&pid, "/bin/proof", NULL, NULL, argv, env) == 0;
    ok &= pid > 0 && wait_for(pid) == 77;
  }
  result("posix_spawn, exit, wait", ok, "%.0f us", (now_us() - t) / rounds);
}

// ---- Threads ----

static uint32_t table[1 << 16];
static uint64_t work(uint64_t seed, long rounds) {  // loads and stores to memory that all threads read
  uint64_t x = seed | 1, sum = 0;
  uint32_t *own = calloc(1 << 12, 4);
  for (long i = 0; i < rounds; i++) {
    x ^= x << 13, x ^= x >> 7, x ^= x << 17;
    own[x & 4095] += table[x >> 48];
    sum += own[x >> 20 & 4095];
  }
  free(own);
  return sum;
}
static long rounds_of_work = 60000000;
static uint64_t work_and_say_where(long i) {
  uint64_t sum = work((uint64_t)i, rounds_of_work);
  unsigned cpu = 0;
  syscall(SYS_getcpu, &cpu, NULL, NULL);
  shared[64 + i] = cpu;
  return (uint32_t)sum;
}
static void *worker(void *arg) { return (void *)(uintptr_t)work_and_say_where((long)arg); }
static int cpus_used;
static double compute(int threads, int processes, uint64_t *sums) {
  pthread_t t[64];
  pid_t p[64];
  double start = now_us();
  for (long i = 0; i < threads; i++) pthread_create(&t[i], NULL, worker, (void *)(i + 1));
  for (long i = 0; i < processes; i++)
    if ((p[i] = fork()) == 0) {
      shared[i] = (uint32_t)work_and_say_where(i + 1);
      _exit(0);
    }
  for (int i = 0; i < threads; i++) {
    void *sum;
    pthread_join(t[i], &sum);
    sums[i] = (uint32_t)(uintptr_t)sum;
  }
  for (int i = 0; i < processes; i++) wait_for(p[i]), sums[i] = shared[i];
  start = (now_us() - start) / 1000;
  uint64_t cpus = 0;
  for (int i = 1; i <= threads + processes; i++) cpus |= 1ull << shared[64 + i];
  cpus_used = __builtin_popcountll(cpus);
  return start;
}
static void parallel(int n) {
  uint64_t one[64], many[64], split[64];
  for (int i = 0; i < 1 << 16; i++) table[i] = (uint32_t)i * 2654435761u;
  double a = compute(1, 0, one);
  result("1 thread computes", 1, "%.0f ms", a);
  for (int k = 2; k <= n; k *= 2) {
    char name[64];
    double b = compute(k, 0, many);
    int cpus_b = cpus_used;
    double c = compute(0, k, split);
    int ok = many[0] == one[0] && !memcmp(many, split, (size_t)k * sizeof *many);
    snprintf(name, sizeof name, "%d threads on %d CPUs, each the same", k, cpus_b);
    result(name, ok, "%.0f ms", b);
    snprintf(name, sizeof name, "%d processes on %d CPUs, each the same", k, cpus_used);
    result(name, ok, "%.0f ms", c);
  }
}

// ---- More sleeping processes than CPUs ----

__attribute__((noinline)) static int sleep_deep(int n, int in, int out, uint32_t seed) {
  volatile uint32_t mine = seed + (uint32_t)n * 40503u;
  int bad = 0;
  if (n) bad = sleep_deep(n - 1, in, out, seed * 33);
  else
    for (uint32_t got; read(in, &got, 4) == 4;) {
      got = got * 3 + 1;
      if (write(out, &got, 4) != 4) return 1000;
    }
  return bad + (mine != seed + (uint32_t)n * 40503u);
}
static void sleepers(int n, int rounds) {
  int (*to)[2] = calloc((size_t)n, sizeof *to), (*from)[2] = calloc((size_t)n, sizeof *from), ok = 1;
  pid_t *pid = calloc((size_t)n, sizeof *pid);
  for (int i = 0; i < n; i++) {
    if (pipe(to[i]) || pipe(from[i])) ok = 0;
    if ((pid[i] = fork()) == 0) {
      for (int k = 0; k <= i; k++) close(to[k][1]), close(from[k][0]);
      _exit(sleep_deep(20 + i % 50, to[i][0], from[i][1], (uint32_t)i) ? 1 : 0);
    }
    ok &= pid[i] > 0;
    close(to[i][0]), close(from[i][1]);
  }
  double t = now_us();
  uint32_t order = 1;
  for (int i = 0; i < n * rounds; i++) {
    order = order * 1664525 + 1013904223;
    int k = (int)(order >> 8) % n;
    uint32_t v = (uint32_t)i, back = 0;
    ok &= write(to[k][1], &v, 4) == 4 && read(from[k][0], &back, 4) == 4 && back == v * 3 + 1;
  }
  t = (now_us() - t) / (n * rounds);
  for (int i = 0; i < n; i++) close(to[i][1]);
  for (int i = 0; i < n; i++) ok &= wait_for(pid[i]) == 0;
  char name[64];
  snprintf(name, sizeof name, "%d live processes asleep", n);
  result(name, ok, "%.1f us to wake one and hear back", t);
}

int main(int argc, char **argv) {
  if (argc == 3 && !strcmp(argv[1], "child"))
    return !strcmp(argv[2], "with an argument") && getenv("PROOF") && !getenv("PATH") ? 77 : 1;
  int threads = argc > 1 ? atoi(argv[1]) : 4, asleep = argc > 2 ? atoi(argv[2]) : 100;
  shared = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
  double t = now_us();
  for (int i = 0; i < 200000; i++) syscall(SYS_getppid);
  result("system call", 1, "%.3f us", (now_us() - t) / 200000);
  faults(256, 0);
  faults(256, 0);  // RAM that the host has already given
  faults(256, 1);
  heap(64);
  forks(100);
  execs(100);
  sleepers(asleep, 50);
  parallel(threads);
  return 0;
}
