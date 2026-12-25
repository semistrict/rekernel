// Runs prog.c's wasm2c output in memory laid out as today, or in a window. Two builds of the same C:
//   today:   -DWASM_RT_SINGLE_GLOBAL_MEM_BASE=1, private memory filled by the host
//   window:  -DWINDOW, the base read from the instance (or %gs), pages faulted in by a stub guest kernel
// Prints ms for each workload with untouched memory, then again with all of it mapped.
#include "../hostmmu.h"
#include "wasm-rt.h"
#include "wasm-rt-impl.h"
#include "prog.h"

#define GUARD (64ull << 20)
#define RESERVE ((16ull << 30) + GUARD)  // WASM_RT_MEM64_VIRTUAL_SIZE, defined in the generated C only
extern uint8_t *wasm_rt_global_memory_base;
#define RAM (1ull << 30)
struct w2c_env { wasm_rt_shared_memory_t mem; };
wasm_rt_shared_memory_t *w2c_env_memory(struct w2c_env *e) { return &e->mem; }

static char *base;
static long faults;
#ifdef WINDOW
static int ram_fd;
static char *ram;
static size_t blocks_used, mapped;
static uint32_t *order;
static bool ramp;
static uint8_t present[65536];  // one for each 64 KiB of the window
#define PIECE (2ull << 20)
static size_t piece_left, piece_at;
static size_t take(size_t bytes) {  // blocks cut from scattered 2 MiB pieces, every other one, so none adjoin
  if (piece_left < 2 * bytes) {
    if (blocks_used == RAM / PIECE) blocks_used = 0;
    piece_at = order[blocks_used++] * PIECE, piece_left = PIECE;
    if (bytes == PIECE) { piece_left = 0; return piece_at; }
  }
  size_t at = piece_at + PIECE - piece_left;
  piece_left -= 2 * bytes;
  return at;
}
static void on_fault(int sig, siginfo_t *info, void *ctx) {
  (void)ctx;
  char *a = info->si_addr;
  if (a < base || a >= base + (4ull << 30)) {
    signal(sig, SIG_DFL);
    return;
  }
  faults++;
  size_t b = 64 << 10;
  while (ramp && b < PIECE && b * 8 <= mapped) b *= 2;
  size_t off;
  for (;; b /= 2) {  // never over a page the program already has
    off = (size_t)(a - base) & ~(b - 1);
    size_t k = 0;
    while (k < b >> 16 && !present[(off >> 16) + k]) k++;
    if (k == b >> 16) break;
  }
  memset(present + (off >> 16), 1, b >> 16);
  size_t at = take(b);
  memset(ram + at, 0, b);
  if (mmap(base + off, b, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_FIXED | MAP_POPULATE, ram_fd, (off_t)at) == MAP_FAILED) die("mmap");
  mapped += b;
}
#endif

static void clear_memory(void) {
#ifdef WINDOW
  mapped = 0;
  memset(present, 0, sizeof present);
  must_map(base, 4ull << 30, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED | MAP_NORESERVE, -1, 0);
#else
  must_map(base, 4ull << 30, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED | MAP_NORESERVE, -1, 0);
#endif
}

int main(int argc, char **argv) {
  wasm_rt_init();
  base = must_map(NULL, RESERVE, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
#ifdef WINDOW
  ramp = argc > 1 && !strcmp(argv[1], "ramp");
  ram_fd = ram_file(RAM);
  ram = must_map(NULL, RAM, PROT_READ | PROT_WRITE, MAP_SHARED, ram_fd, 0);
  memset(ram, 1, RAM);
  order = malloc(RAM / PIECE * 4);
  for (uint32_t i = 0; i < RAM / PIECE; i++) order[i] = i;
  uint64_t seed = 42;
  for (size_t i = RAM / PIECE - 1; i > 0; i--) {
    size_t j = rnd(&seed) % (i + 1);
    uint32_t t = order[i];
    order[i] = order[j], order[j] = t;
  }
  struct sigaction sa = {0};
  sa.sa_sigaction = on_fault;
  sa.sa_flags = SA_SIGINFO | SA_NODEFER;
  sigaction(SIGSEGV, &sa, NULL);
  sigaction(SIGBUS, &sa, NULL);
  const char *how = ramp ? "window, growing blocks" : "window, 64K blocks";
#else
  (void)argc, (void)argv;
  wasm_rt_global_memory_base = (uint8_t *)base;
  const char *how = "today";
#endif
  struct w2c_env env = {0};
  env.mem.data = (void *)base;
  env.mem.size = 4ull << 30;
  env.mem.pages = env.mem.max_pages = 65536;
  env.mem.is64 = true;
  env.mem.page_size = 65536;
  w2c_prog p;
  clear_memory();
  wasm2c_prog_instantiate(&p, &env);
  static const char *const names[] = {"hash", "sort", "tree"};
  double best[3][2] = {{1e9, 1e9}, {1e9, 1e9}, {1e9, 1e9}};
  u64 sum = 0;
  long f[3] = {0};
  for (int r = 0; r < 5; r++) {
    for (int k = 0; k < 3; k++) {
      clear_memory();
      faults = 0;
      for (int warm = 0; warm < 2; warm++) {
        w2c_prog_reset(&p);
        double t = now_us();
        sum += k == 0 ? w2c_prog_hash(&p, 1000000, 2000000) : k == 1 ? w2c_prog_sort(&p, 2000000) : w2c_prog_tree(&p, 19, 6);
        t = (now_us() - t) / 1e3;
        if (t < best[k][warm]) best[k][warm] = t;
        if (!warm) f[k] = faults;
      }
    }
  }
  printf("%-24s", how);
  for (int k = 0; k < 3; k++) printf("  %s %6.1f ms new, %6.1f ms mapped (%ld faults)", names[k], best[k][0], best[k][1], f[k]);
  bool right = sum == 0xf4fc4def543fbed6ull;
  printf("  %s\n", right ? "results right" : "RESULTS WRONG");
  return !right;
}
