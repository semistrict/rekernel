// Phase A, test 2 in context: a `ninja -jN` made of jobs that compute, touch new memory as they go,
// and exit. How much slower is it when all jobs share one host address space?
//
//   jobs host|window WORKERS JOBS_PER_WORKER MIB_PER_JOB US_COMPUTE_PER_MIB BLOCK_KIB|ramp
//
// host:   each job is a forked process with private memory (how native images work today)
// window: each job is a thread's window; blocks of guest RAM come from one scattered pool, are zeroed by
//         the "guest kernel", mapped with mmap(), and the whole window is dropped at exit
// ramp:   64 KiB blocks at first, growing with what the job has touched, up to 2 MiB
#include "hostmmu.h"

static size_t P, job_bytes, block, pool_blocks;
static bool windows, ramp;
static int workers, jobs, ram_fd;
static char *ram;
static double iters_per_us;
static double us_per_mib;
#define POOL_BLOCK (64u << 10)
#define MAX_BLOCK (2u << 20)

struct worker {
  char *base;
  uint32_t *free_blocks;  // this worker's share of the pool, in units of the block being mapped
  size_t next;
  size_t mapped;
  long faults;
  char pad[128];
};
static struct worker wk[MAX_WORKERS];
static _Thread_local struct worker *me;

static uint64_t spin(uint64_t n) {
  uint64_t x = n | 1;
  for (uint64_t i = 0; i < n; i++) {
    x = x * 6364136223846793005ull + 1442695040888963407ull;
    __asm__ volatile("" : "+r"(x));
  }
  return x;
}

static void on_fault(int sig, siginfo_t *info, void *ctx) {
  (void)sig, (void)ctx;
  struct worker *w = me;
  size_t off = (size_t)((char *)info->si_addr - w->base);
  if ((char *)info->si_addr < w->base || off >= job_bytes) {
    static const char msg[] = "fault outside the window\n";
    (void)!write(2, msg, sizeof msg - 1);
    _exit(3);
  }
  size_t b = block;
  if (ramp) {
    b = POOL_BLOCK;
    while (b < MAX_BLOCK && b * 8 <= w->mapped) b *= 2;
  }
  // Never over pages the job already has: it touches them in order, so the first of `b` must be the new one.
  off -= off % block;
  while (off % b) b /= 2;
  // Blocks are cut from 2 MiB pieces, which are scattered; blocks smaller than that never adjoin.
  size_t slot = w->next++;
  size_t per = MAX_BLOCK / b, piece = w->free_blocks[(slot * 7 + 3) % pool_blocks];
  size_t ram_off = piece * MAX_BLOCK + (slot * 5 % per) * b;
  memset(ram + ram_off, 0, b);
  if (mmap(w->base + off, b, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_FIXED | MAP_POPULATE, ram_fd, (off_t)ram_off) == MAP_FAILED)
    die("mmap in fault");
  w->mapped += b;
  w->faults++;
}

static void job(char *p) {
  uint64_t per_page = (uint64_t)(us_per_mib * iters_per_us * (double)P / (1 << 20));
  for (size_t i = 0; i < job_bytes; i += P) {
    ((volatile char *)p)[i] = 1;
    spin(per_page);
  }
}

static void *worker_main(void *arg) {
  struct worker *w = arg;
  me = w;
  for (int j = 0; j < jobs; j++) {
    if (windows) {
      w->mapped = 0;
      job(w->base);
      must_map(w->base, job_bytes + MAX_BLOCK, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED | MAP_NORESERVE, -1, 0);
    } else {
      pid_t c = fork();
      if (c < 0) die("fork");
      if (!c) {
        char *p = must_map(NULL, job_bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
#ifdef MADV_NOHUGEPAGE
        madvise(p, job_bytes, MADV_NOHUGEPAGE);
#endif
        job(p);
        _exit(0);
      }
      waitpid(c, NULL, 0);
    }
  }
  return NULL;
}

int main(int argc, char **argv) {
  if (argc < 7) return 2;
  P = (size_t)getpagesize();
  windows = !strcmp(argv[1], "window");
  workers = atoi(argv[2]);
  jobs = atoi(argv[3]);
  job_bytes = strtoul(argv[4], NULL, 0) << 20;
  us_per_mib = atof(argv[5]);
  ramp = !strcmp(argv[6], "ramp");
  block = ramp ? POOL_BLOCK : strtoul(argv[6], NULL, 0) << 10;
  double t = now_us();
  spin(100000000);
  iters_per_us = 1e8 / (now_us() - t);
  if (windows) {
    pool_blocks = 64;  // pieces of 2 MiB for each worker: RAM is reused, as a guest reuses freed pages
    ram_fd = ram_file(pool_blocks * (size_t)workers * MAX_BLOCK);
    ram = must_map(NULL, pool_blocks * (size_t)workers * MAX_BLOCK, PROT_READ | PROT_WRITE, MAP_SHARED, ram_fd, 0);
    memset(ram, 1, pool_blocks * (size_t)workers * MAX_BLOCK);
    for (int i = 0; i < workers; i++) {
      char *raw = must_map(NULL, WINDOW_BYTES, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
      wk[i].base = (char *)(((uintptr_t)raw + MAX_BLOCK - 1) & ~(uintptr_t)(MAX_BLOCK - 1));
      wk[i].free_blocks = malloc(pool_blocks * sizeof(uint32_t));
      for (size_t k = 0; k < pool_blocks; k++) wk[i].free_blocks[k] = (uint32_t)((size_t)i * pool_blocks + k);
    }
    struct sigaction sa = {0};
    sa.sa_sigaction = on_fault;
    sa.sa_flags = SA_SIGINFO | SA_NODEFER;
    sigaction(SIGSEGV, &sa, NULL);
    sigaction(SIGBUS, &sa, NULL);
  }
  pthread_t th[MAX_WORKERS];
  t = now_us();
  for (int i = 0; i < workers; i++) {
    if (windows) {
      pthread_create(&th[i], NULL, worker_main, &wk[i]);
    } else {
      pid_t c = fork();  // a parent per worker, so that fork() of one job never waits for another's
      if (c < 0) die("fork");
      if (!c) {
        worker_main(&wk[i]);
        _exit(0);
      }
    }
  }
  for (int i = 0; i < workers; i++) {
    if (windows) pthread_join(th[i], NULL);
    else wait(NULL);
  }
  double ms = (now_us() - t) / 1e3, compute = us_per_mib * (double)(job_bytes >> 20) * jobs / 1e3;
  printf("%-6s workers=%-2d block=%-5s %8.1f ms, %8.1f ms of it compute, overhead %6.1f%%\n", argv[1], workers, argv[6], ms, compute,
         (ms / compute - 1) * 100);
  return 0;
}
