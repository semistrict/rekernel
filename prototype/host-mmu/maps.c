// Phase A, test 3: how many host mappings do the windows of 16 programs need?
//
// Runs a buddy allocator (Linux's orders and split/merge rules) over 16 GiB of guest RAM, ages it, lets 16
// programs of 100 to 500 MiB fault their memory in at the same time, and counts runs of window pages whose
// RAM is contiguous: neighbouring mappings with contiguous offsets are one mapping to Linux.
//   maps          the table
//   maps check    also makes one of the layouts with real mmap() calls and counts them in /proc/self/maps
#include "hostmmu.h"

#define PAGE 4096ull
#define RAM_PAGES ((16ull << 30) / PAGE)
#define ORDERS 11
#define PROGS 16
#define NONE 0xffffffffu

static uint32_t head[ORDERS], *nxt, *prv;
static int8_t *free_order;
static uint64_t seed;

static void push(uint32_t p, int o) {
  free_order[p] = (int8_t)o;
  nxt[p] = head[o];
  prv[p] = NONE;
  if (head[o] != NONE) prv[head[o]] = p;
  head[o] = p;
}
static void unlink_block(uint32_t p, int o) {
  if (prv[p] != NONE) nxt[prv[p]] = nxt[p];
  else head[o] = nxt[p];
  if (nxt[p] != NONE) prv[nxt[p]] = prv[p];
  free_order[p] = -1;
}
static uint32_t take(int order) {
  for (int o = order; o < ORDERS; o++) {
    if (head[o] == NONE) continue;
    uint32_t p = head[o];
    unlink_block(p, o);
    while (o > order) {
      o--;
      push(p + (1u << o), o);
    }
    return p;
  }
  return NONE;
}
static void give(uint32_t p, int o) {
  for (; o < ORDERS - 1; o++) {
    uint32_t buddy = p ^ (1u << o);
    if (free_order[buddy] != o) break;
    unlink_block(buddy, o);
    p &= ~(1u << o);
  }
  push(p, o);
}

static void reset_ram(double cached, double kept) {
  for (int o = 0; o < ORDERS; o++) head[o] = NONE;
  memset(free_order, -1, RAM_PAGES);
  for (uint32_t p = 0; p < RAM_PAGES; p += 1u << (ORDERS - 1)) push(p, ORDERS - 1);
  // Age it: fill `cached` of RAM with single pages (page cache), then free all but `kept` of them at random.
  size_t n = (size_t)((double)RAM_PAGES * cached);
  uint32_t *held = malloc((n + 1) * sizeof *held);
  for (size_t i = 0; i < n; i++) held[i] = take(0);
  for (size_t i = n; i > 1; i--) {
    size_t j = rnd(&seed) % i;
    uint32_t t = held[i - 1];
    held[i - 1] = held[j];
    held[j] = t;
  }
  for (size_t i = (size_t)((double)n * kept); i < n; i++) give(held[i], 0);
  free(held);
}

static uint32_t *table[PROGS];
static size_t npages[PROGS], filled[PROGS];

// `guest_order`: the guest's page size. `want`: the block it tries to map at a fault, else smaller ones.
static void fault_in(int guest_order, int want) {
  size_t left = 0;
  for (int i = 0; i < PROGS; i++) {
    npages[i] = ((100 + 400ull * (unsigned)i / (PROGS - 1)) << 20) / PAGE;
    npages[i] -= npages[i] % 512;
    filled[i] = 0;
    left += npages[i];
  }
  while (left) {
    int i = (int)(rnd(&seed) % PROGS);  // the programs take turns at random
    if (filled[i] == npages[i]) continue;
    int o = want;
    uint32_t p;
    while ((filled[i] & ((1u << o) - 1)) || (p = take(o)) == NONE) {
      if (--o < guest_order) {
        fprintf(stderr, "out of guest RAM\n");
        exit(1);
      }
    }
    for (uint32_t k = 0; k < 1u << o; k++) table[i][filled[i]++] = p + k;
    left -= 1u << o;
  }
}

static size_t runs(int i) {
  size_t n = 1;
  for (size_t k = 1; k < npages[i]; k++) n += table[i][k] != table[i][k - 1] + 1;
  return n;
}
static size_t total(void) {
  size_t n = 0;
  for (int i = 0; i < PROGS; i++) n += runs(i);
  return n;
}
// fork() then writing one page in `every`: the written blocks move, and split what was contiguous.
static size_t forked(int guest_order, int every) {
  size_t n = 0, g = 1u << guest_order;
  for (int i = 0; i < PROGS; i++) {
    n += runs(i);
    for (size_t k = 0; k + g < npages[i]; k += g)
      if (rnd(&seed) % (unsigned)every == 0) n += 1 + (k && table[i][k] == table[i][k - 1] + 1);
  }
  return n;
}

#ifdef __linux__
static void check(void) {
  size_t expect = runs(0);
  int fd = ram_file(RAM_PAGES * PAGE);
  char *w = must_map(NULL, npages[0] * PAGE, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
  for (size_t k = 0; k < npages[0]; k++)
    must_map(w + k * PAGE, PAGE, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_FIXED, fd, (off_t)(table[0][k] * PAGE));
  FILE *f = fopen("/proc/self/maps", "r");
  char line[512];
  size_t n = 0;
  while (fgets(line, sizeof line, f)) n += strstr(line, "guest-ram") != NULL;
  printf("check: %zu runs counted, %zu mappings in /proc/self/maps\n", expect, n);
}
#endif

int main(int argc, char **argv) {
  nxt = malloc(RAM_PAGES * 4);
  prv = malloc(RAM_PAGES * 4);
  free_order = malloc(RAM_PAGES);
  for (int i = 0; i < PROGS; i++) table[i] = malloc((600ull << 20) / PAGE * 4);
  static const struct { const char *name; double cached, kept; } ages[] = {
      {"just booted", 0, 0}, {"used a while", 0.6, 0.3}, {"badly fragmented", 0.95, 0.55}};
  static const struct { const char *name; int guest, want; } sizes[] = {
      {"4K pages", 0, 0}, {"4K pages, 64K blocks", 0, 4}, {"4K pages, 2M blocks", 0, 9},
      {"64K pages", 4, 4}, {"64K pages, 2M blocks", 4, 9}};
  printf("%-18s %-22s %9s %12s   (limit 65530; 16 programs, 4800 MiB)\n", "guest RAM", "guest pages", "mappings", "after fork()");
  for (int a = 0; a < 3; a++) {
    for (int s = 0; s < 5; s++) {
      seed = 88172645463325252ull;
      // A guest with 64 KiB pages has no smaller holes in its RAM: age it in units of its own page.
      if (sizes[s].guest) {
        for (int o = 0; o < ORDERS; o++) head[o] = NONE;
        memset(free_order, -1, RAM_PAGES);
        for (uint32_t p = 0; p < RAM_PAGES; p += 1u << (ORDERS - 1)) push(p, ORDERS - 1);
        size_t n = (size_t)((double)(RAM_PAGES >> 4) * ages[a].cached);
        uint32_t *held = malloc((n + 1) * 4);
        for (size_t i = 0; i < n; i++) held[i] = take(4);
        for (size_t i = n; i > 1; i--) {
          size_t j = rnd(&seed) % i;
          uint32_t t = held[i - 1];
          held[i - 1] = held[j];
          held[j] = t;
        }
        for (size_t i = (size_t)((double)n * ages[a].kept); i < n; i++) give(held[i], 4);
        free(held);
      } else {
        reset_ram(ages[a].cached, ages[a].kept);
      }
      fault_in(sizes[s].guest, sizes[s].want);
      printf("%-18s %-22s %9zu %12zu\n", ages[a].name, sizes[s].name, total(), forked(sizes[s].guest, 20));
#ifdef __linux__
      if (argc > 1 && !strcmp(argv[1], "check") && a == 1 && s == 1) check();
#else
      (void)argc, (void)argv;
#endif
    }
  }
  return 0;
}
