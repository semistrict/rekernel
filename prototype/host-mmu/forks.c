// Phase A: what fork(), exit and a mapping storm cost, and what they cost the *other* guest CPUs, whose
// host threads share the address space and so take part in every TLB flush.
//
//   forks MIB BLOCK_KIB OTHERS
//
// OTHERS threads compute in windows of their own meanwhile (0 for none).
#include "hostmmu.h"

static size_t P, bytes, block;
static int ram_fd;
static char *ram;
static _Atomic int stop_others;
static _Atomic uint64_t other_loops;

static void *other_main(void *arg) {
  // Walks 8 MiB of its own window, one word a page: slow when its TLB entries keep being thrown away.
  size_t len = 8 << 20;
  char *w = must_map(NULL, len, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_POPULATE, ram_fd, (off_t)((size_t)(intptr_t)arg * len));
  uint64_t n = 0, sum = 0;
  while (!atomic_load_explicit(&stop_others, memory_order_relaxed)) {
    for (size_t i = 0; i < len; i += P) sum += (uint64_t)++*(volatile char *)(w + i + (i / P * 64) % P);
    n++;
  }
  atomic_fetch_add(&other_loops, n);
  return (void *)(uintptr_t)sum;
}

static void map_window(char *w, const uint32_t *order, int prot) {
  for (size_t g = 0; g < bytes / block; g++)
    must_map(w + g * block, block, prot, MAP_SHARED | MAP_FIXED | MAP_POPULATE, ram_fd, (off_t)(order[g] * block));
}
static void drop_window(char *w) {
  must_map(w, bytes, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED | MAP_NORESERVE, -1, 0);
}

static double loops_per_ms(double us, uint64_t from) { return (double)(atomic_load(&other_loops) - from) / (us / 1e3); }

static void with_others(int others, void (*body)(void *), void *arg, double *us, double *rate) {
  pthread_t th[MAX_WORKERS];
  atomic_store(&stop_others, 0);
  uint64_t from = atomic_load(&other_loops);
  double t0 = now_us();
  for (int i = 0; i < others; i++) pthread_create(&th[i], NULL, other_main, (void *)(intptr_t)i);
  usleep(20000);
  double t = now_us();
  body(arg);
  *us = now_us() - t;
  atomic_store(&stop_others, 1);
  for (int i = 0; i < others; i++) pthread_join(th[i], NULL);
  *rate = loops_per_ms(now_us() - t0, from);
}

struct storm {
  char *w;
  uint32_t *order;
  double map, protect, unprotect, drop;
};
#define ROUNDS 10
static void storm(void *arg) {
  struct storm *s = arg;
  s->map = s->protect = s->unprotect = s->drop = 0;
  for (int r = 0; r < ROUNDS; r++) {
    double t = now_us(), u;
    map_window(s->w, s->order, PROT_READ | PROT_WRITE);
    for (size_t i = 0; i < bytes; i += P) s->w[i] = 1;
    s->map += (u = now_us()) - t, t = u;
    if (mprotect(s->w, bytes, PROT_READ)) die("mprotect");  // fork(): the parent's pages become read-only
    s->protect += (u = now_us()) - t, t = u;
    if (mprotect(s->w, bytes, PROT_READ | PROT_WRITE)) die("mprotect");
    s->unprotect += (u = now_us()) - t, t = u;
    drop_window(s->w);
    s->drop += (u = now_us()) - t;
  }
}
static void idle(void *arg) {
  (void)arg;
  usleep(200000);
}

int main(int argc, char **argv) {
  if (argc < 4) return 2;
  P = (size_t)getpagesize();
  bytes = strtoul(argv[1], NULL, 0) << 20;
  block = strtoul(argv[2], NULL, 0) << 10;
  int others = atoi(argv[3]);
  size_t reserved = 512ull << 20, blocks = bytes / block;  // for the others' windows
  ram_fd = ram_file(reserved + 2 * bytes);
  ram = must_map(NULL, reserved + 2 * bytes, PROT_READ | PROT_WRITE, MAP_SHARED, ram_fd, 0);
  memset(ram, 1, reserved + 2 * bytes);
  struct storm s = {.w = must_map(NULL, WINDOW_BYTES, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0),
                    .order = malloc(blocks * 4)};
  for (size_t i = 0; i < blocks; i++) s.order[i] = (uint32_t)(reserved / block + 2 * i);  // never adjoining
  uint64_t seed = 88172645463325252ull;
  for (size_t i = blocks - 1; i > 0; i--) {
    size_t j = rnd(&seed) % (i + 1);
    uint32_t t = s.order[i];
    s.order[i] = s.order[j];
    s.order[j] = t;
  }
  double us, quiet = 0, busy = 0;
  if (others) with_others(others, idle, NULL, &us, &quiet);
  with_others(others, storm, &s, &us, &busy);
  printf("%4zu MiB in %4zuK blocks, %2d others: map %8.0f us  fork write-protect %7.0f us  exit %7.0f us", bytes >> 20, block >> 10,
         others, s.map / ROUNDS, s.protect / ROUNDS, s.drop / ROUNDS);
  if (others) printf("   others slowed %4.1f%%", (1 - busy / quiet) * 100);

  // The host's fork() of a process with as much private memory, for comparison: fork, exit, wait.
  if (!others) {
    char *p = must_map(NULL, bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
#ifdef MADV_NOHUGEPAGE
    madvise(p, bytes, MADV_NOHUGEPAGE);
#endif
    memset(p, 1, bytes);
    munmap(ram, reserved + 2 * bytes);
    double t = now_us();
    for (int r = 0; r < ROUNDS; r++) {
      pid_t c = fork();
      if (c < 0) die("fork");
      if (!c) _exit(0);
      waitpid(c, NULL, 0);
    }
    printf("   host fork+exit+wait %6.0f us", (now_us() - t) / ROUNDS);
  }
  printf("\n");
  return 0;
}
