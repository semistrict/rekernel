// A small wasm64 program without libc, translated by wasm2c like any guest program: the kinds of memory
// access a compiler does. Memory comes from a bump allocator, so it is touched for the first time as it goes.
typedef unsigned long u64;
typedef unsigned int u32;
#define EXPORT(n) __attribute__((export_name(#n)))
extern unsigned char __heap_base;
static u64 brk_at;
static void *alloc(u64 n) {
  u64 p = (brk_at + 15) & ~15ul;
  brk_at = p + n;
  return (void *)p;
}
static u64 rng(u64 *s) {
  u64 x = *s;
  x ^= x << 13, x ^= x >> 7, x ^= x << 17;
  return *s = x;
}
EXPORT(reset) void reset(void) { brk_at = (u64)&__heap_base; }

struct node { struct node *next; u64 key, value; };
// Chained hash table, 24-byte nodes allocated in turn, looked up at random.
EXPORT(hash) u64 hash(u32 n, u32 lookups) {
  u64 seed = 88172645463325252ul, sum = 0;
  u32 buckets = n;
  struct node **t = alloc((u64)buckets * 8);
  for (u32 i = 0; i < buckets; i++) t[i] = 0;
  for (u32 i = 0; i < n; i++) {
    struct node *x = alloc(sizeof *x);
    x->key = rng(&seed) % (2ul * n), x->value = i;
    u32 b = (u32)((x->key * 0x9e3779b97f4a7c15ul) >> 32) % buckets;
    x->next = t[b], t[b] = x;
  }
  for (u32 i = 0; i < lookups; i++) {
    u64 key = rng(&seed) % (2ul * n);
    for (struct node *x = t[(u32)((key * 0x9e3779b97f4a7c15ul) >> 32) % buckets]; x; x = x->next)
      if (x->key == key) { sum += x->value; break; }
  }
  return sum;
}
static void quicksort(u64 *a, long lo, long hi) {
  while (lo < hi) {
    u64 p = a[(lo + hi) / 2];
    long i = lo, j = hi;
    while (i <= j) {
      while (a[i] < p) i++;
      while (a[j] > p) j--;
      if (i <= j) { u64 t = a[i]; a[i++] = a[j]; a[j--] = t; }
    }
    if (j - lo < hi - i) { quicksort(a, lo, j); lo = i; }
    else { quicksort(a, i, hi); hi = j; }
  }
}
EXPORT(sort) u64 sort(u32 n) {
  u64 *a = alloc((u64)n * 8), seed = 1234567, x = 0;
  for (u32 i = 0; i < n; i++) a[i] = rng(&seed);
  quicksort(a, 0, (long)n - 1);
  for (u32 i = 1; i < n; i++) x += a[i - 1] <= a[i];
  return x;
}
// Many calls of small functions, which each look up the memory base anew.
struct tree { struct tree *l, *r; u64 v; };
static __attribute__((noinline)) struct tree *grow(u32 depth, u64 *s) {
  struct tree *t = alloc(sizeof *t);
  t->v = rng(s);
  t->l = depth ? grow(depth - 1, s) : 0;
  t->r = depth ? grow(depth - 1, s) : 0;
  return t;
}
static __attribute__((noinline)) u64 walk(const struct tree *t) { return t ? t->v + walk(t->l) * 3 + walk(t->r) : 1; }
EXPORT(tree) u64 tree(u32 depth, u32 walks) {
  u64 s = 99, sum = 0;
  struct tree *t = grow(depth, &s);
  while (walks--) sum += walk(t);
  return sum;
}
