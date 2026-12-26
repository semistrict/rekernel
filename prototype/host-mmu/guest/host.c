// Phase B: a real guest kernel in one host process. Every guest CPU is a thread with its own instance of the
// kernel on the shared RAM, every guest task a fiber, and every guest address space a window: a range of host
// addresses that page faults fill with pages of the guest's RAM. Linux hosts only so far.
//
//   guest [--cpus N] [--mem MIB] [--initrd FILE] KERNEL_ARGUMENT...
#include "host.h"
#include "../swap.h"
#include <execinfo.h>
#include <link.h>
#include <linux/futex.h>
#include <sched.h>
#include <stdarg.h>
#include <stdlib.h>
#include <sys/mount.h>
#include <sys/random.h>
#include <sys/syscall.h>
#include <sys/ucontext.h>

#define MAX_CPUS 64
#define MAX_HANDLES 4096
#define MAX_WINDOWS 4096
#define PAGE 4096ull
// wasm2c checks addresses against this and leaves the rest to guard pages (WASM_RT_MEM64_VIRTUAL_SIZE).
#define HUGE (2ull << 20)
#define RESERVED ((16ull << 30) + (64ull << 20))
#define STACK (16ull << 20)
#define STACK_GUARD (64ull << 10)
#define STACK_SPARE (64ull << 10)  // below the guard: where a program that overflowed its stack is killed
#define ALTSTACK (64ull << 10)
#define NO_FILE (~0u)

enum { ENOENT_ = -2, ENOEXEC_ = -8, ENOMEM_ = -12, ENODEV_ = -19, EINVAL_ = -22, ENOSYS_ = -38 };

struct w2c_unkernel { struct cpu *cpu; };
struct w2c_wasi__snapshot__preview1 { struct cpu *cpu; };

// ---- State ----

struct instance {  // of a program, for one task: its globals hold the state of a call stack being copied
  struct w2c_env env;
  const struct program *program;
  uint64_t handle_id;
  char wasm[] __attribute__((aligned(64)));
};

struct fiber {
  struct ctx ctx;
  struct instance *instance;  // of the last program it ran
  struct window *window;      // of that program
  uint64_t task;
  struct fiber *next;  // in its bucket, or free
  char *stack;         // NULL: the thread's own
  WASM_RT_UNWIND_TARGET *unwind;
  uintptr_t gs;
};

struct window {
  char *base;
  wasm_rt_shared_memory_t memory;
  bool used;
};

struct handle {
  bool used;
  uint64_t id;  // never the same again
  const struct program *program;
  struct window *window;
  char *file;  // until compiled
  size_t file_size;
};

struct slot { struct cpu *cpu; int handle; };

enum { AREAS = 3, SIZES = 12 };
struct cpu {
  int id;
  w2c_uk *kernel;
  struct w2c_env env;
  struct w2c_unkernel unkernel;
  struct w2c_wasi__snapshot__preview1 wasi;
  struct fiber *cur, *dead, *free_fibers;
  struct fiber *buckets[256];
  uint64_t boot_prev, boot_next, switched_from;
  struct slot slots[MAX_HANDLES];
  uint32_t first_slot;
  uint64_t faults, demoted, switches, maps, mapped, flushes, interrupts;
  uint64_t sizes[AREAS][2][SIZES];  // mappings: where, whether writable, log2 of their pages
  pid_t tid;
  volatile bool busy;  // makes an instance of a program
};

static struct cpu *cpus[MAX_CPUS];
static int area(uint64_t address) {  // see the kernel's asm/processor.h
  return address < 0x40000000 ? 0 : address < 0xD0000000 ? 1 : 2;
}
static int cpu_count = 4;
static _Thread_local struct cpu *this_cpu;
static wasm_rt_shared_memory_t ram;
extern uint8_t *wasm_rt_global_memory_base;  // the kernel reaches the RAM through this
static int ram_fd, empty_fd;
static uint64_t ram_bytes = 1024ull << 20;
static char cmdline[4096];
static char *initrd;
static size_t initrd_size;
static double started;

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static struct handle handles[MAX_HANDLES];
static uint64_t handle_ids;
static struct window windows[MAX_WINDOWS];
static int window_end = 1;  // of those that were ever used
static struct { uint64_t id; const struct program *program; } published[MAX_HANDLES];

_Noreturn static void fatal(const char *format, ...) {
  va_list ap;
  va_start(ap, format);
  fprintf(stderr, "host: cpu %d: ", this_cpu ? this_cpu->id : -1);
  vfprintf(stderr, format, ap);
  fputc('\n', stderr);
  va_end(ap);
  _exit(125);
}
_Noreturn void missing_import(const char *name) { fatal("the program called %s, which this kernel does not have", name); }

static _Noreturn void finish(int code) {
  if (getenv("GUEST_STATS")) {
    struct cpu t = {0};
    for (int i = 0; i < cpu_count; i++)
      if (cpus[i]) {
        t.faults += cpus[i]->faults, t.demoted += cpus[i]->demoted, t.switches += cpus[i]->switches;
        t.maps += cpus[i]->maps, t.mapped += cpus[i]->mapped, t.flushes += cpus[i]->flushes, t.interrupts += cpus[i]->interrupts;
      }
    fprintf(stderr, "host: %.3f s; in windows %lu page faults, %lu writes to read-only pages, %lu mappings of %lu pages, %lu flushes; %lu switches, %lu interrupts of programs\n",
            (now_us() - started) / 1e6, t.faults, t.demoted, t.maps, t.mapped, t.flushes, t.switches, t.interrupts);
    static const char *const names[AREAS] = {"data and brk", "mmap", "stack"};
    fprintf(stderr, "host: mappings by size   ");
    for (int k = 0; k < SIZES; k++) fprintf(stderr, " %7dK", 4 << k);
    for (int a = 0; a < AREAS; a++)
      for (int w = 0; w < 2; w++) {
        fprintf(stderr, "\nhost: %-12s %-9s", names[a], w ? "writable" : "read-only");
        for (int k = 0; k < SIZES; k++) {
          uint64_t n = 0;
          for (int i = 0; i < cpu_count; i++) n += cpus[i] ? cpus[i]->sizes[a][w][k] : 0;
          fprintf(stderr, " %8lu", n);
        }
      }
    fputc('\n', stderr);
  }
  _exit(code);
}

static void *at(struct cpu *c, uint64_t addr, uint64_t len) {
  if (len > ram.size || addr > ram.size - len) fatal("bad address %lx from the kernel", addr);
  (void)c;
  return (char *)ram.data + addr;
}
#define PUT(c, addr, type, value) (*(type *)at(c, addr, sizeof(type)) = (type)(value))
#define GET(c, addr, type) (*(type *)at(c, addr, sizeof(type)))

// ---- Windows ----

static void window_empty(struct window *w, uint64_t from, uint64_t len) {
  must_map(w->base + from, len, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_FIXED | MAP_NORESERVE, empty_fd, 0);
}

static struct window *window_of(uint32_t pt) {
  if (pt == 0 || pt >= MAX_WINDOWS || !windows[pt].used) fatal("bad page table %u", pt);
  return &windows[pt];
}

u32 w2c_unkernel_wasm_mmu_create(struct w2c_unkernel *uk) {
  (void)uk;
  pthread_mutex_lock(&lock);
  u32 pt = 1;
  while (pt < MAX_WINDOWS && windows[pt].used) pt++;
  if (pt < MAX_WINDOWS) windows[pt].used = true;
  if (pt < MAX_WINDOWS && (int)pt >= window_end) __atomic_store_n(&window_end, (int)pt + 1, __ATOMIC_RELEASE);
  pthread_mutex_unlock(&lock);
  if (pt == MAX_WINDOWS) return (u32)ENOMEM_;
  struct window *w = &windows[pt];
  if (!w->base) {
    // Every page of a mapping of an empty file raises SIGBUS, which the program's own stack handles.
    char *base = must_map(NULL, RESERVED, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_NORESERVE, empty_fd, 0);
    w->memory = ram;
    w->memory.data = (void *)base;
    w->memory.size = w->memory.ram_size = WINDOW_BYTES;  // beyond, the code itself traps
    w->memory.pages = WINDOW_BYTES >> 16;
    __atomic_store_n(&w->base, base, __ATOMIC_RELEASE);
  }
  return pt;
}
void w2c_unkernel_wasm_mmu_destroy(struct w2c_unkernel *uk, u32 pt) {
  (void)uk;
  struct window *w = window_of(pt);
  window_empty(w, 0, WINDOW_BYTES);
  __atomic_store_n(&w->used, false, __ATOMIC_RELEASE);
}
void w2c_unkernel_wasm_mmu_set_pte(struct w2c_unkernel *uk, u32 pt, u32 vpn, u32 r, u32 w_) {
  (void)uk;
  struct window *w = window_of(pt);
  if (!r && !w_) {
    window_empty(w, vpn * PAGE, PAGE);
    return;
  }
  uint64_t pa = (w_ ? w_ : r) * PAGE;
  if (pa >= ram_bytes) fatal("page %lx is not RAM", pa);
  must_map(w->base + vpn * PAGE, PAGE, w_ ? PROT_READ | PROT_WRITE : PROT_READ, MAP_SHARED | MAP_FIXED, ram_fd, (off_t)pa);
}
void w2c_unkernel_wasm_mmu_map_range(struct w2c_unkernel *uk, u32 pt, u32 vpn, u32 count, u32 pfn, u32 write) {
  struct window *w = window_of(pt);
  if ((pfn + (uint64_t)count) * PAGE > ram_bytes || vpn + (uint64_t)count > WINDOW_BYTES / PAGE) fatal("bad mapping: %x at %x", pfn, vpn);
  uk->cpu->maps++;
  uk->cpu->sizes[area(vpn * PAGE)][write != 0][31 - __builtin_clz(count | 1)]++;
  uk->cpu->mapped += count;
  // The guest's kernel has just used these pages: with MAP_POPULATE the host maps them now, not at a fault of each.
  must_map(w->base + vpn * PAGE, count * PAGE, write ? PROT_READ | PROT_WRITE : PROT_READ, MAP_SHARED | MAP_FIXED | MAP_POPULATE,
           ram_fd, (off_t)(pfn * PAGE));
}
void w2c_unkernel_wasm_mmu_clear_range(struct w2c_unkernel *uk, u32 pt, u32 vpn, u32 count, u32 write_only) {
  (void)write_only;
  uk->cpu->flushes++;
  if (count) window_empty(window_of(pt), vpn * PAGE, count * PAGE);
  else window_empty(window_of(pt), 0, WINDOW_BYTES);
}

// ---- Programs ----

static struct handle *handle_of(uint32_t h) {
  if (h == 0 || h >= MAX_HANDLES || !handles[h].used) fatal("bad program handle %u", h);
  return &handles[h];
}
static u32 handle_new(const struct program *program) {
  pthread_mutex_lock(&lock);
  u32 h = 1;
  while (h < MAX_HANDLES && handles[h].used) h++;
  if (h < MAX_HANDLES) {
    memset(&handles[h], 0, sizeof handles[h]);
    handles[h].used = true;
    handles[h].id = ++handle_ids;
    handles[h].program = program;
  }
  pthread_mutex_unlock(&lock);
  return h < MAX_HANDLES ? h : (u32)ENOMEM_;
}

u32 w2c_unkernel_wasm_program_open(struct w2c_unkernel *uk, u64 key, u64 key_len, u64 size, u64 info) {
  (void)uk, (void)key, (void)key_len, (void)info;
  if (size > 4096) return (u32)ENOEXEC_;
  u32 h = handle_new(NULL);
  if ((int)h < 0) return h;
  handles[h].file = calloc(1, size + 1);
  handles[h].file_size = size;
  return h;
}
u32 w2c_unkernel_wasm_program_write(struct w2c_unkernel *uk, u32 h, u64 offset, u64 buf, u64 len) {
  struct handle *p = handle_of(h);
  if (!p->file || offset > p->file_size || len > p->file_size - offset) return (u32)EINVAL_;
  memcpy(p->file + offset, at(uk->cpu, buf, len), len);
  return 0;
}
// The file is a module with nothing but the section "dylink.0", which holds only the program's name.
u32 w2c_unkernel_wasm_program_compile(struct w2c_unkernel *uk, u32 h, u64 info) {
  static const char tag[] = "\x08" "dylink.0";
  struct handle *p = handle_of(h);
  if (!p->file || p->file_size < 10 + sizeof tag - 1 || memcmp(p->file + 10, tag, sizeof tag - 1)) return (u32)ENOEXEC_;
  const char *name = p->file + 10 + sizeof tag - 1;
  for (int i = 0; i < program_count; i++)
    if (!strcmp(programs[i].name, name)) p->program = &programs[i];
  if (!p->program) return (u32)ENOENT_;
  free(p->file);
  p->file = NULL;
  PUT(uk->cpu, info, uint64_t, p->program->mem_size);
  PUT(uk->cpu, info + 8, uint64_t, p->program->mem_align);
  PUT(uk->cpu, info + 16, uint32_t, 1);  // loaded
  PUT(uk->cpu, info + 20, uint32_t, 1);  // WASM_PROG_MMU
  return 0;
}
u64 w2c_unkernel_wasm_program_start(struct w2c_unkernel *uk, u32 h, u64 base) {
  (void)uk, (void)h, (void)base;
  return (u64)(int64_t)ENOEXEC_;  // only programs with a window
}
u32 w2c_unkernel_wasm_program_clone(struct w2c_unkernel *uk, u32 h) {
  (void)uk;
  return handle_new(handle_of(h)->program);
}
u32 w2c_unkernel_wasm_program_publish(struct w2c_unkernel *uk, u32 h, u64 id) {
  (void)uk;
  u32 ret = (u32)ENOMEM_;
  pthread_mutex_lock(&lock);
  for (int i = 0; i < MAX_HANDLES && ret; i++)
    if (!published[i].program || published[i].id == id) {
      published[i].id = id;
      published[i].program = handle_of(h)->program;
      ret = 0;
    }
  pthread_mutex_unlock(&lock);
  return ret;
}
u32 w2c_unkernel_wasm_program_import(struct w2c_unkernel *uk, u64 id) {
  (void)uk;
  const struct program *program = NULL;
  pthread_mutex_lock(&lock);
  for (int i = 0; i < MAX_HANDLES; i++)
    if (published[i].program && published[i].id == id) program = published[i].program;
  pthread_mutex_unlock(&lock);
  return program ? handle_new(program) : (u32)ENOENT_;
}
void w2c_unkernel_wasm_program_unpublish(struct w2c_unkernel *uk, u64 id) {
  (void)uk;
  pthread_mutex_lock(&lock);
  for (int i = 0; i < MAX_HANDLES; i++)
    if (published[i].id == id) published[i].program = NULL;
  pthread_mutex_unlock(&lock);
}
void w2c_unkernel_wasm_program_close(struct w2c_unkernel *uk, u32 h) {
  (void)uk;
  struct handle *p = handle_of(h);
  free(p->file);
  __atomic_store_n(&p->used, false, __ATOMIC_RELEASE);
}

// The kernel calls a program through its function table, where each handle has the same five slots on all CPUs.
enum { SLOT_ENTRY, SLOT_INIT_DATA, SLOT_CLONE, SLOT_SIGHANDLER, SLOT_SIGACTION, SLOTS };

u32 w2c_unkernel_wasm_program_start_mmu(struct w2c_unkernel *uk, u32 h, u32 pt, u64 mem_base, u64 exports) {
  struct handle *p = handle_of(h);
  p->window = window_of(pt);
  if (mem_base != 0x100000) fatal("a program at %lx", mem_base);
  for (int i = 0; i < SLOTS; i++) PUT(uk->cpu, exports + 8 * i, uint64_t, uk->cpu->first_slot + h * SLOTS + i);
  return 0;
}

// The current task's instance of the program.
static struct instance *instance_of(struct slot *s) {
  struct handle *p = handle_of(s->handle);
  struct instance *in = s->cpu->cur->instance;
  if (!in || in->handle_id != p->id) {
    s->cpu->busy = true;
    free(in);
    in = aligned_alloc(64, (sizeof *in + p->program->instance_size + 63) & ~(size_t)63);
    memset(in, 0, sizeof *in + p->program->instance_size);
    in->program = p->program;
    in->handle_id = p->id;
    in->env = (struct w2c_env){s->cpu, s->cpu->kernel, &p->window->memory, 0x100000, 1};
    p->program->instantiate(in->wasm, &in->env);
    s->cpu->cur->instance = in;
    s->cpu->cur->window = p->window;
    s->cpu->busy = false;
  }
  return in;
}
static u64 slot_entry(void *s, u64 sp) { struct instance *in = instance_of(s); return in->program->start(in->wasm, sp); }
static void slot_init_data(void *s) { struct instance *in = instance_of(s); in->program->init_data(in->wasm); }
static u32 slot_clone(void *s, u64 fn, u64 arg) { struct instance *in = instance_of(s); return in->program->call_clone(in->wasm, fn, arg); }
static void slot_sighandler(void *s, u64 fn, u32 sig) { struct instance *in = instance_of(s); in->program->call_sighandler(in->wasm, fn, sig); }
static void slot_sigaction(void *s, u64 fn, u32 sig, u64 info, u64 uc) { struct instance *in = instance_of(s); in->program->call_sigaction(in->wasm, fn, sig, info, uc); }

static void add_slots(struct cpu *c) {
  wasm_rt_funcref_table_t *t = w2c_uk_0x5F_indirect_function_table(c->kernel);
  c->first_slot = t->size;
  t->data = realloc(t->data, (t->size + MAX_HANDLES * SLOTS) * sizeof *t->data);
  t->size += MAX_HANDLES * SLOTS;
  t->max_size = t->size;
  const wasm_rt_func_type_t type[SLOTS] = {
      wasm2c_uk_get_func_type(1, 1, WASM_RT_I64, WASM_RT_I64),
      wasm2c_uk_get_func_type(0, 0),
      wasm2c_uk_get_func_type(2, 1, WASM_RT_I64, WASM_RT_I64, WASM_RT_I32),
      wasm2c_uk_get_func_type(2, 0, WASM_RT_I64, WASM_RT_I32),
      wasm2c_uk_get_func_type(4, 0, WASM_RT_I64, WASM_RT_I32, WASM_RT_I64, WASM_RT_I64),
  };
  const wasm_rt_function_ptr_t func[SLOTS] = {
      (wasm_rt_function_ptr_t)slot_entry, (wasm_rt_function_ptr_t)slot_init_data, (wasm_rt_function_ptr_t)slot_clone,
      (wasm_rt_function_ptr_t)slot_sighandler, (wasm_rt_function_ptr_t)slot_sigaction};
  for (int h = 0; h < MAX_HANDLES; h++) {
    c->slots[h] = (struct slot){c, h};
    for (int i = 0; i < SLOTS; i++)
      t->data[c->first_slot + h * SLOTS + i] = (wasm_rt_funcref_t){.func_type = type[i], .func = func[i], .module_instance = &c->slots[h]};
  }
}

// ---- Tasks ----

static struct fiber **bucket(struct cpu *c, uint64_t task) { return &c->buckets[(task >> 8 ^ task >> 16) & 255]; }

static struct fiber *fiber_new(struct cpu *c, uint64_t task, bool stack) {
  struct fiber *f = c->free_fibers;
  if (f && stack) c->free_fibers = f->next;
  else {
    f = calloc(1, sizeof *f);
    if (stack) {
      f->stack = must_map(NULL, STACK_SPARE + STACK_GUARD + STACK, PROT_READ | PROT_WRITE,
                          MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
      if (mprotect(f->stack + STACK_SPARE, STACK_GUARD, PROT_NONE)) die("mprotect");
    }
  }
  f->task = task;
  f->unwind = NULL;
  f->gs = 0;
  f->next = *bucket(c, task);
  return *bucket(c, task) = f;
}
static struct fiber *fiber_take(struct cpu *c, uint64_t task) {
  for (struct fiber **f = bucket(c, task); *f; f = &(*f)->next)
    if ((*f)->task == task) {
      struct fiber *found = *f;
      *f = found->next;
      return found;
    }
  return NULL;
}
static void fiber_free(struct cpu *c, struct fiber *f) {
  if (!f) return;
  free(f->instance);
  f->instance = NULL;
  if (!f->stack) {
    free(f);
    return;
  }
  f->next = c->free_fibers;
  c->free_fibers = f;
}

static void after_switch(struct cpu *c) {
  fiber_free(c, c->dead);
  c->dead = NULL;
}
static void fiber_start(void) {
  struct cpu *c = this_cpu;
  after_switch(c);
  wasm_rt_set_unwind_target(NULL);
  w2c_uk_ret_from_fork(c->kernel, c->boot_prev, c->boot_next);
  fatal("a task returned from ret_from_fork");
}

u64 w2c_unkernel_wasm_switch_to(struct w2c_unkernel *uk, u64 prev, u64 next, u32 is_new, u32 prev_dead) {
  struct cpu *c = uk->cpu;
  struct fiber *from = c->cur, *to;
  c->switches++;
  if (from->task != prev) {  // the first switch of this CPU
    fiber_take(c, from->task);
    from->task = prev;
    from->next = *bucket(c, prev);
    *bucket(c, prev) = from;
  }
  from->unwind = wasm_rt_get_unwind_target();
#if WASM_RT_USE_SEGUE
  from->gs = wasm_rt_last_segment_val;
#endif
  if (prev_dead) c->dead = fiber_take(c, prev);
  if (is_new) {
    // Also a task that starts over, as in execve(): its old stack never runs again.
    if (next == prev) {
      if (!c->dead) c->dead = fiber_take(c, prev);
    } else fiber_free(c, fiber_take(c, next));
    to = fiber_new(c, next, true);
    ctx_init(&to->ctx, to->stack + STACK_SPARE + STACK_GUARD + STACK, fiber_start);
    c->boot_prev = prev;
    c->boot_next = next;
  } else {
    to = *bucket(c, next);
    while (to && to->task != next) to = to->next;
    if (!to) fatal("switch to unknown task %lx", next);
  }
  c->switched_from = prev;
  c->cur = to;
  rk_swap(&from->ctx, &to->ctx);
  after_switch(c);
  wasm_rt_set_unwind_target(from->unwind);
#if WASM_RT_USE_SEGUE
  if (from->gs != wasm_rt_last_segment_val) {
    __builtin_ia32_wrgsbase64(from->gs);
    wasm_rt_last_segment_val = from->gs;
  }
#endif
  return c->switched_from;
}
void w2c_unkernel_wasm_stack_drop(struct w2c_unkernel *uk, u64 task) { fiber_free(uk->cpu, fiber_take(uk->cpu, task)); }

// ---- Faults ----

// What a program did ends it; the guest kernel decides how, and switches to another task.
static _Noreturn void trap(int sig) {
  struct cpu *c = this_cpu;
  w2c_uk_kw_uk_trap(c->kernel, (u32)sig);
  fatal("the kernel trapped");
}
static void trap_segv(void) { trap(SIGSEGV); }
void host_trap(wasm_rt_trap_t code) {
  if (getenv("GUEST_TRACE")) {
    void *frames[24];
    fprintf(stderr, "host: cpu %d: trap: %s\n", this_cpu->id, wasm_rt_strerror(code));
    backtrace_symbols_fd(frames, backtrace(frames, 24), 2);  // for addr2line -f
  }
  switch (code) {
    case WASM_RT_TRAP_UNREACHABLE: trap(SIGILL);
    case WASM_RT_TRAP_INT_OVERFLOW:
    case WASM_RT_TRAP_DIV_BY_ZERO:
    case WASM_RT_TRAP_INVALID_CONVERSION: trap(SIGFPE);
    default: trap(SIGSEGV);
  }
}

static const char *get_pc(const ucontext_t *uc) {
#if defined(__x86_64__)
  return (const char *)uc->uc_mcontext.gregs[REG_RIP];
#else
  return (const char *)uc->uc_mcontext.pc;
#endif
}

// ---- Interrupts ----

// Programs do not poll. While one runs its own code, a signal stops it, for another CPU's sake or as the time has come
// to look at the clock, and the kernel takes its interrupts as if the program had called it there.
#define SIGKICK SIGUSR1
#define TICK_NS 4000000

extern char __start_program_code[], __stop_program_code[];

// Only between two instructions of a program itself: the kernel and the host, which it calls, finish what they do.
static bool interruptible(struct cpu *c, const char *pc) {
  if (pc < __start_program_code || pc >= __stop_program_code || c->busy || !w2c_uk_kw_uk_in_user(c->kernel)) return false;
  struct instance *in = c->cur->instance;
  return !in->program->fork_state || !*in->program->fork_state(in->wasm);
}
static void on_kick(int sig, siginfo_t *info, void *context) {
  (void)sig, (void)info;
  struct cpu *c = this_cpu;
  if (!c || !interruptible(c, get_pc(context))) return;
  int saved_errno = errno;
  // An exception may be on its way to its handler. Others that this thread runs meanwhile have theirs.
  char value[64];
  wasm_rt_tag_t tag = wasm_rt_exception_tag();
  uint32_t size = wasm_rt_exception_size();
  if (size > sizeof value) return;
  memcpy(value, wasm_rt_exception(), size);
  c->interrupts++;
  w2c_uk_kw_uk_preempt(c->kernel);
  wasm_rt_load_exception(tag, size, value);
  errno = saved_errno;
}
void w2c_unkernel_wasm_cpu_kick(struct w2c_unkernel *uk, u32 cpu) {
  struct cpu *c = cpu < MAX_CPUS ? __atomic_load_n(&cpus[cpu], __ATOMIC_ACQUIRE) : NULL;
  // One that is about to run a program sees its interrupts at the next tick, at the latest.
  if (c && c != uk->cpu && w2c_uk_kw_uk_in_user(c->kernel)) tgkill(getpid(), c->tid, SIGKICK);
}
static void tick(void) {  // of the CPU time that this thread uses: an idle CPU has none
  const char *test_us = getenv("GUEST_TICK_US");  // of real time, for tests: the other clock is not that fine
  struct sigevent e = {.sigev_notify = SIGEV_THREAD_ID, .sigev_signo = SIGKICK};
  e._sigev_un._tid = gettid();  // glibc's name for sigev_notify_thread_id
  timer_t timer;
  long ns = test_us ? atol(test_us) * 1000 : TICK_NS;
  struct itimerspec every = {{0, ns}, {0, ns}};
  if (timer_create(test_us ? CLOCK_MONOTONIC : CLOCK_THREAD_CPUTIME_ID, &e, &timer) || timer_settime(timer, 0, &every, NULL)) die("timer");
}

static struct window *window_at(const char *p) {
  struct window *mine = this_cpu->cur && this_cpu->cur->instance ? this_cpu->cur->window : NULL;
  if (mine && p >= mine->base && p < mine->base + RESERVED) return mine;
  // Not in their order: another CPU may be making one with a lower number.
  for (int i = 1, end = __atomic_load_n(&window_end, __ATOMIC_ACQUIRE); i < end; i++) {
    const char *base = __atomic_load_n(&windows[i].base, __ATOMIC_ACQUIRE);
    if (base && p >= base && p < base + RESERVED) return &windows[i];
  }
  return NULL;
}
static bool is_write(const ucontext_t *uc) {
#if defined(__x86_64__)
  return uc->uc_mcontext.gregs[REG_ERR] & 2;
#else
  const struct _aarch64_ctx *h = (const void *)uc->uc_mcontext.__reserved;
  while (h->magic && h->magic != ESR_MAGIC) h = (const void *)((const char *)h + h->size);
  return h->magic && ((const struct esr_context *)h)->esr & 1 << 6;
#endif
}
static void set_pc_sp(ucontext_t *uc, void (*pc)(void), char *sp) {
#if defined(__x86_64__)
  uc->uc_mcontext.gregs[REG_RIP] = (greg_t)(uintptr_t)pc;
  uc->uc_mcontext.gregs[REG_RSP] = (greg_t)(uintptr_t)sp - 8;
#else
  uc->uc_mcontext.pc = (uintptr_t)pc;
  uc->uc_mcontext.sp = (uintptr_t)sp;
#endif
}

// A page of a window that is not there, on the program's own stack: the guest kernel may sleep in here.
static void on_bus(int sig, siginfo_t *info, void *context) {
  (void)sig;
  struct cpu *c = this_cpu;
  int saved_errno = errno;
  char *p = info->si_addr;
  struct window *w = window_at(p);
  if (!w) fatal("SIGBUS at %p", (void *)p);
  c->faults++;
  // The unwind target belongs to the code that was stopped.
  w2c_uk_kw_uk_mmu_fault_pfn(c->kernel, (u64)(p - w->base), is_write(context));
  errno = saved_errno;
}
// A write to a read-only page, or the end of the native stack, on the thread's alternate stack.
static void on_segv(int sig, siginfo_t *info, void *context) {
  (void)sig;
  struct cpu *c = this_cpu;
  char *p = info->si_addr;
  if (!c) fatal("SIGSEGV at %p", (void *)p);
  struct window *w = window_at(p);
  if (w) {
    c->demoted++;
    window_empty(w, (uint64_t)(p - w->base) & ~(PAGE - 1), PAGE);  // it faults again, as SIGBUS
    return;
  }
  struct fiber *f = c->cur;
  if (f && f->stack && p >= f->stack + STACK_SPARE && p < f->stack + STACK_SPARE + STACK_GUARD) {
    set_pc_sp(context, trap_segv, f->stack + STACK_SPARE);
    return;
  }
  fatal("SIGSEGV at %p, pc %p", (void *)p, (void *)get_pc(context));
}

// ---- CPUs ----

wasm_rt_shared_memory_t *w2c_env_memory(struct w2c_env *env) { return env->memory; }

static void altstack(void) {
  stack_t s = {.ss_sp = malloc(ALTSTACK), .ss_size = ALTSTACK};
  if (sigaltstack(&s, NULL)) die("sigaltstack");
}
static struct cpu *cpu_new(int id) {
  struct cpu *c = calloc(1, sizeof *c);
  c->id = id;
  c->kernel = aligned_alloc(64, (sizeof(w2c_uk) + 63) & ~(size_t)63);
  memset(c->kernel, 0, sizeof(w2c_uk));
  c->env = (struct w2c_env){c, c->kernel, &ram, 0, 0};
  c->unkernel.cpu = c;
  c->wasi.cpu = c;
  c->cur = calloc(1, sizeof *c->cur);
  *bucket(c, 0) = c->cur;
  c->tid = gettid();
  altstack();
  wasm_rt_init_thread();
  wasm2c_uk_instantiate(c->kernel, &c->env, &c->unkernel, &c->wasi);
  add_slots(c);
  this_cpu = c;
  __atomic_store_n(&cpus[id], c, __ATOMIC_RELEASE);
  tick();
  return c;
}

struct start { int cpu; uint64_t idle; };
static void *cpu_main(void *arg) {
  struct start s = *(struct start *)arg;
  free(arg);
  struct cpu *c = cpu_new(s.cpu);
  if (s.cpu) w2c_uk_kw_secondary_entry(c->kernel, s.idle);
  else w2c_uk_0x5Fstart(c->kernel);
  fatal("the kernel returned");
}
static pthread_t cpu_thread(int cpu, uint64_t idle) {
  struct start *s = malloc(sizeof *s);
  *s = (struct start){cpu, idle};
  pthread_attr_t attr;
  pthread_attr_init(&attr);
  pthread_attr_setstacksize(&attr, STACK);
  pthread_t t;
  if (pthread_create(&t, &attr, cpu_main, s)) die("pthread_create");
  return t;
}

u32 w2c_unkernel_wasm_cpu_count(struct w2c_unkernel *uk) { (void)uk; return (u32)cpu_count; }
u32 w2c_unkernel_wasm_cpu_start(struct w2c_unkernel *uk, u32 cpu, u64 idle) {
  (void)uk;
  if (cpu == 0 || cpu >= (u32)cpu_count || cpus[cpu]) return (u32)EINVAL_;
  pthread_detach(cpu_thread((int)cpu, idle));
  return 0;
}
u64 w2c_unkernel_wasm_init_flag(struct w2c_unkernel *uk) { return *w2c_uk_0x5F_wasm_init_memory_flag(uk->cpu->kernel); }

// ---- WASI: the clock, the console, the boot files ----

enum { WASI_OK = 0, WASI_BADF = 8, WASI_INVAL = 28, WASI_NOENT = 44 };
#define WASI(name) w2c_wasi__snapshot__preview1_##name
typedef struct w2c_wasi__snapshot__preview1 *wasi;

static uint64_t clock_ns(int id) {
  struct timespec t;
  clock_gettime(id, &t);
  return (uint64_t)t.tv_sec * 1000000000 + (uint64_t)t.tv_nsec;
}
u32 WASI(clock_time_get)(wasi w, u32 id, u64 precision, u32 out) {
  (void)precision;
  PUT(w->cpu, out, uint64_t, clock_ns(id ? CLOCK_MONOTONIC : CLOCK_REALTIME));
  return WASI_OK;
}
u32 WASI(random_get)(wasi w, u32 buf, u32 len) {
  char *p = at(w->cpu, buf, len);
  for (u32 off = 0; off < len; off += 256)
    if (getentropy(p + off, len - off < 256 ? len - off : 256)) die("getentropy");
  return WASI_OK;
}
static const char *arguments[] = {"kernel", cmdline};
u32 WASI(args_sizes_get)(wasi w, u32 argc, u32 size) {
  PUT(w->cpu, argc, uint32_t, 2);
  PUT(w->cpu, size, uint32_t, strlen(arguments[0]) + strlen(arguments[1]) + 2);
  return WASI_OK;
}
u32 WASI(args_get)(wasi w, u32 argv, u32 buf) {
  for (int i = 0; i < 2; i++) {
    size_t len = strlen(arguments[i]) + 1;
    PUT(w->cpu, argv + 4 * i, uint32_t, buf);
    memcpy(at(w->cpu, buf, len), arguments[i], len);
    buf += len;
  }
  return WASI_OK;
}
u32 WASI(fd_write)(wasi w, u32 fd, u32 iovs, u32 n, u32 written) {
  if (fd != 1 && fd != 2) return WASI_BADF;
  uint32_t total = 0;
  for (u32 i = 0; i < n; i++) {
    uint32_t p = GET(w->cpu, iovs + 8 * i, uint32_t), len = GET(w->cpu, iovs + 8 * i + 4, uint32_t);
    char *data = at(w->cpu, p, len);
    for (uint32_t off = 0; off < len;) {
      ssize_t k = write((int)fd, data + off, len - off);
      if (k <= 0) break;
      off += (uint32_t)k;
    }
    total += len;
  }
  PUT(w->cpu, written, uint32_t, total);
  return WASI_OK;
}
#define DIR_FD 3
#define INITRD_FD 4
static uint64_t initrd_pos;
u32 WASI(fd_prestat_get)(wasi w, u32 fd, u32 out) {
  if (fd != DIR_FD) return WASI_BADF;
  PUT(w->cpu, out, uint32_t, 0);
  PUT(w->cpu, out + 4, uint32_t, 1);
  return WASI_OK;
}
u32 WASI(fd_prestat_dir_name)(wasi w, u32 fd, u32 path, u32 len) {
  if (fd != DIR_FD || !len) return WASI_BADF;
  PUT(w->cpu, path, char, '/');
  return WASI_OK;
}
u32 WASI(path_open)(wasi w, u32 dir, u32 flags, u32 path, u32 len, u32 oflags, u64 rights, u64 inheriting, u32 fdflags, u32 out) {
  (void)flags, (void)oflags, (void)rights, (void)inheriting, (void)fdflags;
  const char *p = at(w->cpu, path, len);
  while (len && (*p == '/' || *p == '.')) p++, len--;
  if (dir != DIR_FD || !initrd || len != 6 || memcmp(p, "initrd", 6)) return WASI_NOENT;
  initrd_pos = 0;
  PUT(w->cpu, out, uint32_t, INITRD_FD);
  return WASI_OK;
}
u32 WASI(fd_filestat_get)(wasi w, u32 fd, u32 out) {
  if (fd > INITRD_FD) return WASI_BADF;
  memset(at(w->cpu, out, 64), 0, 64);
  PUT(w->cpu, out + 16, uint8_t, fd == INITRD_FD ? 4 : fd == DIR_FD ? 3 : 2);
  PUT(w->cpu, out + 24, uint64_t, 1);
  if (fd == INITRD_FD) PUT(w->cpu, out + 32, uint64_t, initrd_size);
  return WASI_OK;
}
u32 WASI(fd_read)(wasi w, u32 fd, u32 iovs, u32 n, u32 out) {
  uint32_t total = 0;
  if (fd == INITRD_FD)
    for (u32 i = 0; i < n; i++) {
      uint32_t p = GET(w->cpu, iovs + 8 * i, uint32_t), len = GET(w->cpu, iovs + 8 * i + 4, uint32_t);
      if (len > initrd_size - initrd_pos) len = (uint32_t)(initrd_size - initrd_pos);
      memcpy(at(w->cpu, p, len), initrd + initrd_pos, len);
      initrd_pos += len;
      total += len;
    }
  else if (fd != 0) return WASI_BADF;
  PUT(w->cpu, out, uint32_t, total);
  return WASI_OK;
}
u32 WASI(fd_close)(wasi w, u32 fd) { (void)w; return fd == INITRD_FD ? WASI_OK : WASI_BADF; }
u32 WASI(sched_yield)(wasi w) { (void)w; return WASI_OK; }
void WASI(proc_exit)(wasi w, u32 code) { (void)w; finish((int)code); }

// Idle: sleep until the timer or an interrupt from another thread. The console has no input.
u32 WASI(poll_oneoff)(wasi w, u32 in, u32 out, u32 n, u32 nevents) {
  uint64_t wait = UINT64_MAX, user = 0;
  for (u32 i = 0; i < n; i++) {
    u32 s = in + 48 * i;
    if (GET(w->cpu, s + 8, uint8_t) != 0) continue;
    uint64_t t = GET(w->cpu, s + 24, uint64_t);
    if (GET(w->cpu, s + 40, uint16_t) & 1) {
      uint64_t now = clock_ns(GET(w->cpu, s + 16, uint32_t) ? CLOCK_MONOTONIC : CLOCK_REALTIME);
      t = t > now ? t - now : 0;
    }
    if (t < wait) wait = t, user = GET(w->cpu, s, uint64_t);
  }
  _Atomic uint32_t *irqs = at(w->cpu, *w2c_uk_wasm_host_irqs(w->cpu->kernel), 4);
  if (!atomic_load(irqs) && wait) {
    uint64_t ns = wait < 60000000000ull ? wait : 60000000000ull;
    struct timespec t = {(time_t)(ns / 1000000000), (long)(ns % 1000000000)};
    syscall(SYS_futex, irqs, FUTEX_WAIT, 0, &t, NULL, 0);
  }
  uint32_t events = 0;
  if (wait != UINT64_MAX) {
    memset(at(w->cpu, out, 32), 0, 32);
    PUT(w->cpu, out, uint64_t, user);
    events = 1;
  }
  PUT(w->cpu, nevents, uint32_t, events);
  return WASI_OK;
}

u32 w2c_unkernel_wasm_driver_console_size(struct w2c_unkernel *uk) { (void)uk; return 24 << 16 | 80; }
void w2c_unkernel_wasm_dump_stacktrace(struct w2c_unkernel *uk, u64 buf, u64 max) {
  if (max) PUT(uk->cpu, buf, char, 0);
}

// ---- main ----

static void read_initrd(const char *path) {
  int fd = open(path, O_RDONLY);
  off_t size = fd < 0 ? -1 : lseek(fd, 0, SEEK_END);
  if (size < 0) die(path);
  initrd = must_map(NULL, (size_t)size, PROT_READ, MAP_PRIVATE, fd, 0);
  initrd_size = (size_t)size;
  close(fd);
}

// The guest's RAM as a file of 2 MiB host pages: a tmpfs of this process's own can have them on any host that lets
// users have namespaces, whatever its setting for memfds.
static int huge_ram_file(size_t bytes) {
  uid_t uid = getuid();
  gid_t gid = getgid();
  char map[64];
  if (unshare(CLONE_NEWUSER | CLONE_NEWNS)) return -1;
  const char *const files[] = {"/proc/self/setgroups", "/proc/self/uid_map", "/proc/self/gid_map"};
  for (int i = 0; i < 3; i++) {
    int len = i ? snprintf(map, sizeof map, "%u %u 1", i == 1 ? uid : gid, i == 1 ? uid : gid) : snprintf(map, sizeof map, "deny");
    int fd = open(files[i], O_WRONLY);
    if (fd < 0 || write(fd, map, (size_t)len) != len) return -1;
    close(fd);
  }
  snprintf(map, sizeof map, "huge=always,mode=700,size=%zu", bytes);
  if (mount("none", "/", NULL, MS_REC | MS_PRIVATE, NULL) || mount("guest-ram", "/tmp", "tmpfs", 0, map)) return -1;
  int fd = open("/tmp", O_TMPFILE | O_RDWR | O_CLOEXEC, 0600);
  if (fd >= 0 && ftruncate(fd, (off_t)bytes)) die("ftruncate");
  return fd;
}
static int huge_code(struct dl_phdr_info *info, size_t size, void *unused) {
  (void)size, (void)unused;
  for (int i = 0; i < info->dlpi_phnum; i++) {
    const ElfW(Phdr) *ph = &info->dlpi_phdr[i];
    if (ph->p_type != PT_LOAD || !(ph->p_flags & PF_X) || ph->p_memsz < HUGE) continue;
    uintptr_t from = (info->dlpi_addr + ph->p_vaddr) & ~(PAGE - 1), to = info->dlpi_addr + ph->p_vaddr + ph->p_memsz;
    madvise((void *)from, (to - from + PAGE - 1) & ~(PAGE - 1), MADV_HUGEPAGE);
  }
  return 0;
}

int main(int argc, char **argv) {
  started = now_us();
  for (int i = 1; i < argc; i++) {
    if (!strcmp(argv[i], "--cpus") && i + 1 < argc) cpu_count = atoi(argv[++i]);
    else if (!strcmp(argv[i], "--mem") && i + 1 < argc) ram_bytes = strtoull(argv[++i], NULL, 10) << 20;
    else if (!strcmp(argv[i], "--initrd") && i + 1 < argc) read_initrd(argv[++i]);
    else snprintf(cmdline + strlen(cmdline), sizeof cmdline - strlen(cmdline), "%s%s", cmdline[0] ? " " : "", argv[i]);
  }
  if (cpu_count < 1 || cpu_count > MAX_CPUS) cpu_count = MAX_CPUS;

  wasm_rt_init();
  dl_iterate_phdr(huge_code, NULL);
  ram_fd = getenv("GUEST_SMALL_PAGES") ? -1 : huge_ram_file(ram_bytes);
  if (ram_fd < 0) ram_fd = ram_file(ram_bytes);
  empty_fd = memfd_create("nothing", MFD_CLOEXEC);
  char *base = must_map(NULL, RESERVED + HUGE, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
  base = (char *)(((uintptr_t)base + HUGE - 1) & ~(HUGE - 1));
  must_map(base, ram_bytes, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_FIXED | MAP_NORESERVE, ram_fd, 0);
  ram = (wasm_rt_shared_memory_t){.data = (void *)base, .page_size = 65536, .pages = ram_bytes >> 16,
                                  .max_pages = wasm2c_uk_max_env_memory, .size = ram_bytes, .is64 = true,
                                  .mmap_size = RESERVED, .ram_size = ram_bytes};
  pthread_mutex_init(&ram.mem_lock, NULL);
  wasm_rt_global_memory_base = (uint8_t *)base;

  struct sigaction sa = {.sa_sigaction = on_bus, .sa_flags = SA_SIGINFO | SA_NODEFER};
  sigaction(SIGBUS, &sa, NULL);
  sa.sa_sigaction = on_kick;
  sigaction(SIGKICK, &sa, NULL);
  sa.sa_sigaction = on_segv;
  sa.sa_flags |= SA_ONSTACK;
  sigaddset(&sa.sa_mask, SIGKICK);  // no other task may run while this one is on the alternate stack
  sigaction(SIGSEGV, &sa, NULL);
  pthread_join(cpu_thread(0, 0), NULL);
}
