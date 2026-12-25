// Phase A, tests 1 and 2: what a guest page fault costs, alone and with many threads at once.
//
//   faults KIND WORKERS thread|proc BATCH contig|scatter MIB_PER_WORKER [populate]
//
// KIND: map       SIGSEGV, then mmap() of guest RAM over the faulting pages
//       zero      the same, with the guest kernel zeroing the pages first (through its own mapping)
//       cow       write to a read-only mapping: copy to a new page, then mmap() over the old one
//       premap    the mmap() alone, no signal (what a kernel that maps ahead of use would pay)
//       hostzero  the host's own zero fill of private memory (4 KiB or 16 KiB pages)
//       hosthuge  the same, letting the host use huge pages
//       hostcow   the host's own copy after fork()
// Prints one line: us per page as each worker sees it, and pages per second of all together.
#include "hostmmu.h"

enum kind { MAP, ZERO, COW, PREMAP, HOSTZERO, HOSTHUGE, HOSTCOW };
static const char *const kind_names[] = {"map", "zero", "cow", "premap", "hostzero", "hosthuge", "hostcow"};

static size_t P, pages, batch;
static enum kind kind;
static int ram_fd, map_flags = MAP_SHARED | MAP_FIXED;
static char *ram;
static int workers;

struct shared {
  _Atomic int ready, go, done;
  double us[MAX_WORKERS];
  double start[MAX_WORKERS], end[MAX_WORKERS];
};
static struct shared *sh;

struct window {
  char *base;
  uint32_t *pfn;  // guest page table: window page -> RAM page, one entry per batch
};
static struct window win[MAX_WORKERS];

static void map_batch(struct window *w, size_t first) {
  size_t pfn = w->pfn[first / batch];
  if (kind == ZERO) memset(ram + pfn * P, 0, batch * P);
  // The source of a copy is the page as mapped now; its number does not matter to the cost.
  if (kind == COW) memcpy(ram + pfn * P, w->base + first * P, batch * P);
  if (mmap(w->base + first * P, batch * P, PROT_READ | PROT_WRITE, map_flags, ram_fd, (off_t)(pfn * P)) == MAP_FAILED)
    die("mmap in fault");
}

static void on_fault(int sig, siginfo_t *info, void *ctx) {
  (void)sig, (void)ctx;
  char *a = info->si_addr;
  for (int i = 0; i < workers; i++) {
    if (a >= win[i].base && a < win[i].base + pages * P) {
      size_t v = (size_t)(a - win[i].base) / P;
      map_batch(&win[i], v - v % batch);
      return;
    }
  }
  static const char msg[] = "fault outside every window\n";
  (void)!write(2, msg, sizeof msg - 1);
  _exit(3);
}

static void wait_go(void) {
  atomic_fetch_add(&sh->ready, 1);
  while (!atomic_load(&sh->go)) {
  }
}

static void touch(char *p) {
  for (size_t i = 0; i < pages; i++) ((volatile char *)p)[i * P] = 1;
}

static void record(int id, double t0, double t1) {
  sh->start[id] = t0;
  sh->end[id] = t1;
}

static void work(int id) {
  struct window *w = &win[id];
  if (kind == HOSTZERO || kind == HOSTHUGE || kind == HOSTCOW) {
    // 2 MiB aligned, so that huge pages can apply.
    char *raw = must_map(NULL, pages * P + (2 << 20), PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    char *p = (char *)(((uintptr_t)raw + (2 << 20) - 1) & ~(uintptr_t)((2 << 20) - 1));
#ifdef MADV_HUGEPAGE
    madvise(p, pages * P, kind == HOSTHUGE ? MADV_HUGEPAGE : MADV_NOHUGEPAGE);
#endif
    if (kind == HOSTCOW) {
      touch(p);
      pid_t child = fork();
      if (child < 0) die("fork");
      if (child) {
        waitpid(child, NULL, 0);
        return;
      }
    }
    wait_go();
    double t = now_us();
    touch(p);
    record(id, t, now_us());
    if (kind == HOSTCOW) _exit(0);
    return;
  }
  wait_go();
  double t = now_us();
  if (kind == PREMAP) {
    for (size_t v = 0; v < pages; v += batch) map_batch(w, v);
  } else {
    touch(w->base);
  }
  record(id, t, now_us());
}

static void *thread_main(void *arg) {
  work((int)(intptr_t)arg);
  return NULL;
}

int main(int argc, char **argv) {
  if (argc < 7) {
    fprintf(stderr, "usage: faults KIND WORKERS thread|proc BATCH contig|scatter MIB [populate]\n");
    return 2;
  }
  P = (size_t)getpagesize();
  int k = -1;
  for (int i = 0; i < 7; i++)
    if (!strcmp(argv[1], kind_names[i])) k = i;
  if (k < 0) return 2;
  kind = (enum kind)k;
  workers = atoi(argv[2]);
  bool procs = !strcmp(argv[3], "proc");
  batch = strtoul(argv[4], NULL, 0);
  bool scatter = !strcmp(argv[5], "scatter");
  pages = strtoul(argv[6], NULL, 0) * (1 << 20) / P;
  pages -= pages % batch;
  bool populate = argc > 7 && !strcmp(argv[7], "populate");
  if (populate) map_flags |= MAP_POPULATE;
  sh = shared_zeroed(sizeof *sh);

  bool windows = kind <= PREMAP;
  if (windows) {
    size_t groups = pages / batch, all = groups * (size_t)workers;
    size_t copies = kind == COW ? 2 : 1;  // COW needs the old pages too
    ram_fd = ram_file(all * copies * batch * P);
    ram = must_map(NULL, all * copies * batch * P, PROT_READ | PROT_WRITE, MAP_SHARED, ram_fd, 0);
    memset(ram, 1, all * copies * batch * P);
    uint32_t *order = malloc(all * copies * sizeof *order);
    for (size_t i = 0; i < all * copies; i++) order[i] = (uint32_t)(i * batch);
    if (scatter) {
      uint64_t seed = 88172645463325252ull;
      for (size_t i = all * copies - 1; i > 0; i--) {
        size_t j = rnd(&seed) % (i + 1);
        uint32_t t = order[i];
        order[i] = order[j];
        order[j] = t;
      }
    }
    for (int w = 0; w < workers; w++) {
      win[w].base = must_map(NULL, WINDOW_BYTES, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
      win[w].pfn = order + (size_t)w * groups;
      if (kind == COW) {  // the state after fork(): every page mapped, read-only
        uint32_t *old = order + all + (size_t)w * groups;
        for (size_t g = 0; g < groups; g++)
          must_map(win[w].base + g * batch * P, batch * P, PROT_READ, MAP_SHARED | MAP_FIXED, ram_fd, (off_t)(old[g] * P));
        volatile char sink = 0;
        for (size_t i = 0; i < pages; i++) sink += win[w].base[i * P];
        (void)sink;
      }
    }
    struct sigaction sa = {0};
    sa.sa_sigaction = on_fault;
    sa.sa_flags = SA_SIGINFO | SA_NODEFER;
    sigaction(SIGSEGV, &sa, NULL);
    sigaction(SIGBUS, &sa, NULL);
  }

  pthread_t th[MAX_WORKERS];
  for (int i = 0; i < workers; i++) {
    if (procs) {
      pid_t p = fork();
      if (p < 0) die("fork");
      if (!p) {
        work(i);
        _exit(0);
      }
    } else if (pthread_create(&th[i], NULL, thread_main, (void *)(intptr_t)i)) {
      die("pthread_create");
    }
  }
  while (atomic_load(&sh->ready) < workers) usleep(1000);
  usleep(20000);
  atomic_store(&sh->go, 1);
  for (int i = 0; i < workers; i++) {
    if (procs) {
      int st;
      if (wait(&st) < 0 || st) die("worker");
    } else {
      pthread_join(th[i], NULL);
    }
  }
  double first = 1e300, last = 0, sum = 0;
  for (int i = 0; i < workers; i++) {
    if (sh->start[i] < first) first = sh->start[i];
    if (sh->end[i] > last) last = sh->end[i];
    sum += sh->end[i] - sh->start[i];
  }
  double per = sum / workers / (double)pages;
  printf("%-8s workers=%-2d %-6s batch=%-3zu %-7s %-8s %8.3f us/page %8.2f us/fault %9.0f pages/ms-all\n", kind_names[kind],
         workers, procs ? "proc" : "thread", batch, windows ? (scatter ? "scatter" : "contig") : "-",
         populate ? "populate" : "-", per, per * (double)batch, (double)(pages * (size_t)workers) / ((last - first) / 1e3));
  return 0;
}
