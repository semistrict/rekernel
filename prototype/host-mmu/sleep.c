// Phase A, test 4: a page fault that sleeps, on code stopped at an arbitrary instruction.
//
//   sleep THREADS TASKS ROUNDS
//
// Host threads are guest CPUs, tasks are fibers with native stacks of their own. A task fills every register
// (vector registers and flags too), touches an unmapped page of its window, and checks every register after.
// The SIGSEGV handler runs on the task's own stack and, like a guest kernel waiting for a disk read, may
// switch to another task from inside the handler; a different host thread may resume it. What has to hold:
//   - all registers survive, also when the fault ends on another host thread
//   - the signal mask and the thread's alternate stack are as they were
//   - on x86-64, %gs holds the window base of the task that runs (wasm2c's Segue)
//   - thread-locals: counted, not required; code that caches their address is wrong after a move
#include "sandbox.h"
#include <sys/ucontext.h>
#if defined(__x86_64__)
#include <immintrin.h>
#endif

#define STACK (256u << 10)
#define ALT (64u << 10)
static size_t P;
static int ram_fd, rounds, ntasks, nthreads;

struct ctx {
#if defined(__aarch64__)
  uint64_t x19_x30[12], sp, d8_d15[8];
#else
  uint64_t rbx, rbp, r12, r13, r14, r15, rsp, rip;
#endif
};

struct task {
  struct ctx ctx;
  char *window;
  struct task *next;
  uint64_t seed;
  long faults, slept, moved, tls_stale;
  int id, done;
};

struct cpu {
  struct ctx idle;
  struct task *cur;
  struct task *put_back;  // set by the task switching away, made runnable once its stack is no longer in use
  void *altstack;
  int id;
};
static struct cpu cpus[MAX_WORKERS];
static _Thread_local struct cpu *tls_cpu;
static _Thread_local int tls_id;
// Never inlined: the caller must not keep the address of a thread-local across a switch.
static __attribute__((noinline)) struct cpu *this_cpu(void) {
  __asm__ volatile("");
  return tls_cpu;
}

static pthread_mutex_t rq_lock = PTHREAD_MUTEX_INITIALIZER;
static struct task *rq_head, *rq_tail;
static _Atomic int live;

static void enqueue(struct task *t) {
  pthread_mutex_lock(&rq_lock);
  t->next = NULL;
  if (rq_tail) rq_tail->next = t;
  else rq_head = t;
  rq_tail = t;
  pthread_mutex_unlock(&rq_lock);
}
static struct task *dequeue(void) {
  pthread_mutex_lock(&rq_lock);
  struct task *t = rq_head;
  if (t && !(rq_head = t->next)) rq_tail = NULL;
  pthread_mutex_unlock(&rq_lock);
  return t;
}

void rk_swap(struct ctx *from, struct ctx *to);
#ifdef __APPLE__
#define SYM "_rk_swap"
#else
#define SYM "rk_swap"
#endif
#if defined(__aarch64__)
__asm__(".text\n.p2align 2\n.globl " SYM "\n" SYM ":\n"
        "stp x19,x20,[x0]\nstp x21,x22,[x0,#16]\nstp x23,x24,[x0,#32]\nstp x25,x26,[x0,#48]\n"
        "stp x27,x28,[x0,#64]\nstp x29,x30,[x0,#80]\nmov x9,sp\nstr x9,[x0,#96]\n"
        "stp d8,d9,[x0,#104]\nstp d10,d11,[x0,#120]\nstp d12,d13,[x0,#136]\nstp d14,d15,[x0,#152]\n"
        "ldp x19,x20,[x1]\nldp x21,x22,[x1,#16]\nldp x23,x24,[x1,#32]\nldp x25,x26,[x1,#48]\n"
        "ldp x27,x28,[x1,#64]\nldp x29,x30,[x1,#80]\nldr x9,[x1,#96]\nmov sp,x9\n"
        "ldp d8,d9,[x1,#104]\nldp d10,d11,[x1,#120]\nldp d12,d13,[x1,#136]\nldp d14,d15,[x1,#152]\nret\n");
#else
__asm__(".text\n.p2align 4\n.globl " SYM "\n" SYM ":\n"
        "movq %rbx,(%rdi)\nmovq %rbp,8(%rdi)\nmovq %r12,16(%rdi)\nmovq %r13,24(%rdi)\nmovq %r14,32(%rdi)\n"
        "movq %r15,40(%rdi)\nleaq 8(%rsp),%rax\nmovq %rax,48(%rdi)\nmovq (%rsp),%rax\nmovq %rax,56(%rdi)\n"
        "movq (%rsi),%rbx\nmovq 8(%rsi),%rbp\nmovq 16(%rsi),%r12\nmovq 24(%rsi),%r13\nmovq 32(%rsi),%r14\n"
        "movq 40(%rsi),%r15\nmovq 48(%rsi),%rsp\njmpq *56(%rsi)\n");
#endif

static void run_task(struct cpu *c, struct task *t) {
  c->cur = t;
#if defined(__x86_64__)
  __builtin_ia32_wrgsbase64((uint64_t)(uintptr_t)t->window);
#endif
  rk_swap(&c->idle, &t->ctx);
  // Back on the idle stack: the task's stack is free now, so another CPU may take the task.
  c->cur = NULL;
  if (c->put_back) {
    struct task *p = c->put_back;
    c->put_back = NULL;
    enqueue(p);
  }
}

// Called on a task's stack: give the CPU away; returns when some CPU takes the task up again.
static void yield_task(void) {
  struct cpu *c = this_cpu();
  struct task *t = c->cur;
  c->put_back = t;
  rk_swap(&t->ctx, &c->idle);
}

#ifdef __APPLE__
// macOS ties the return from a signal to the thread that took it (sigreturn's token): elsewhere it is refused
// and the process killed. So a fault that ends on another thread takes a second signal there, by touching a
// page nobody may access, and that signal returns with the registers of the first.
static char *resume_page;
static _Thread_local ucontext_t *resume_from;
static __attribute__((noinline)) void set_resume_from(ucontext_t *u) {
  __asm__ volatile("");
  resume_from = u;
}
static __attribute__((noinline)) ucontext_t *get_resume_from(void) {
  __asm__ volatile("");
  return resume_from;
}
#endif

static void on_fault(int sig, siginfo_t *info, void *uctx) {
  (void)sig;
#ifdef __APPLE__
  if ((char *)info->si_addr == resume_page) {
    ucontext_t *to = uctx, *from = get_resume_from();
    to->uc_mcontext->__ss = from->uc_mcontext->__ss;
    to->uc_mcontext->__ns = from->uc_mcontext->__ns;
    return;
  }
#endif
  int saved_errno = errno;
  struct cpu *c = this_cpu();
  struct task *t = c->cur;
  char *a = info->si_addr;
  if (!t || a < t->window || a >= t->window + WINDOW_BYTES) {
    static const char msg[] = "fault outside the task's window\n";
    (void)!write(2, msg, sizeof msg - 1);
    _exit(3);
  }
  t->faults++;
  size_t v = (size_t)(a - t->window) / P;
  if (rnd(&t->seed) % 4) {  // "wait for the disk"
    t->slept++;
    yield_task();
    if (this_cpu() != c) t->moved++;
  }
  // One RAM page for each task and round modulo 64 is enough here.
  must_map(t->window + v * P, P, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_FIXED, ram_fd, (off_t)(((size_t)t->id * 64 + v % 64) * P));
  errno = saved_errno;
#ifdef __APPLE__
  if (this_cpu() != c) {
    set_resume_from(uctx);
    *(volatile char *)resume_page = 0;
    __builtin_unreachable();
  }
#else
  // The return from the signal also restores the alternate stack: make it that of the thread we are on now.
  ((ucontext_t *)uctx)->uc_stack.ss_sp = this_cpu()->altstack;
  ((ucontext_t *)uctx)->uc_stack.ss_size = ALT;
#endif
}

// Fill every register, touch *addr, and store every register: no compiler in between.
struct regs {
  uint64_t g[32];
  uint64_t flags;
  _Alignas(64) uint8_t v[32][64];
};
void rk_probe(struct regs *in, struct regs *out, uint64_t addr);
#if defined(__aarch64__)
#ifdef __APPLE__
#define PROBE "_rk_probe"
#else
#define PROBE "rk_probe"
#endif
// x0 = in, x1 = out, x2 = addr. x18 is the platform's on macOS and is left alone; x2 holds the address.
__asm__(".text\n.p2align 2\n.globl " PROBE "\n" PROBE ":\n"
        "stp x29,x30,[sp,#-176]!\nstp x19,x20,[sp,#16]\nstp x21,x22,[sp,#32]\nstp x23,x24,[sp,#48]\n"
        "stp x25,x26,[sp,#64]\nstp x27,x28,[sp,#80]\nstp d8,d9,[sp,#96]\nstp d10,d11,[sp,#112]\n"
        "stp d12,d13,[sp,#128]\nstp d14,d15,[sp,#144]\nstr x1,[sp,#160]\n"
        "add x3,x0,#320\n"
        "ldp q0,q1,[x3]\nldp q2,q3,[x3,#32]\nldp q4,q5,[x3,#64]\nldp q6,q7,[x3,#96]\n"
        "ldp q8,q9,[x3,#128]\nldp q10,q11,[x3,#160]\nldp q12,q13,[x3,#192]\nldp q14,q15,[x3,#224]\n"
        "ldp q16,q17,[x3,#256]\nldp q18,q19,[x3,#288]\nldp q20,q21,[x3,#320]\nldp q22,q23,[x3,#352]\n"
        "ldp q24,q25,[x3,#384]\nldp q26,q27,[x3,#416]\nldp q28,q29,[x3,#448]\nldp q30,q31,[x3,#480]\n"
        "ldr x4,[x0,#256]\nmsr nzcv,x4\n"
        "ldp x3,x4,[x0,#24]\nldp x5,x6,[x0,#40]\nldp x7,x8,[x0,#56]\nldp x9,x10,[x0,#72]\n"
        "ldp x11,x12,[x0,#88]\nldp x13,x14,[x0,#104]\nldp x15,x16,[x0,#120]\nldr x17,[x0,#136]\n"
        "ldp x19,x20,[x0,#152]\nldp x21,x22,[x0,#168]\nldp x23,x24,[x0,#184]\nldp x25,x26,[x0,#200]\n"
        "ldp x27,x28,[x0,#216]\nldp x29,x30,[x0,#232]\nldr x1,[x0,#8]\nldr x0,[x0]\n"
        "strb wzr,[x2]\n"
        "str x0,[sp,#168]\nldr x0,[sp,#160]\n"
        "stp x1,x2,[x0,#8]\nstp x3,x4,[x0,#24]\nstp x5,x6,[x0,#40]\nstp x7,x8,[x0,#56]\nstp x9,x10,[x0,#72]\n"
        "stp x11,x12,[x0,#88]\nstp x13,x14,[x0,#104]\nstp x15,x16,[x0,#120]\nstr x17,[x0,#136]\n"
        "stp x19,x20,[x0,#152]\nstp x21,x22,[x0,#168]\nstp x23,x24,[x0,#184]\nstp x25,x26,[x0,#200]\n"
        "stp x27,x28,[x0,#216]\nstp x29,x30,[x0,#232]\nldr x1,[sp,#168]\nstr x1,[x0]\n"
        "mrs x1,nzcv\nstr x1,[x0,#256]\nadd x3,x0,#320\n"
        "stp q0,q1,[x3]\nstp q2,q3,[x3,#32]\nstp q4,q5,[x3,#64]\nstp q6,q7,[x3,#96]\n"
        "stp q8,q9,[x3,#128]\nstp q10,q11,[x3,#160]\nstp q12,q13,[x3,#192]\nstp q14,q15,[x3,#224]\n"
        "stp q16,q17,[x3,#256]\nstp q18,q19,[x3,#288]\nstp q20,q21,[x3,#320]\nstp q22,q23,[x3,#352]\n"
        "stp q24,q25,[x3,#384]\nstp q26,q27,[x3,#416]\nstp q28,q29,[x3,#448]\nstp q30,q31,[x3,#480]\n"
        "ldp x19,x20,[sp,#16]\nldp x21,x22,[sp,#32]\nldp x23,x24,[sp,#48]\nldp x25,x26,[sp,#64]\n"
        "ldp x27,x28,[sp,#80]\nldp d8,d9,[sp,#96]\nldp d10,d11,[sp,#112]\nldp d12,d13,[sp,#128]\n"
        "ldp d14,d15,[sp,#144]\nldp x29,x30,[sp],#176\nret\n");
#define VSTRIDE 16
#define NVEC 32
static bool same(const struct regs *a, const struct regs *b) {
  for (int i = 0; i < 31; i++)
    if (i != 2 && i != 18 && a->g[i] != b->g[i]) return false;
  return a->flags == b->flags && !memcmp((const char *)a + 320, (const char *)b + 320, NVEC * VSTRIDE);
}
static void fill(struct regs *r, uint64_t *seed) {
  for (int i = 0; i < 32; i++) r->g[i] = rnd(seed);
  r->flags = rnd(seed) & 0xf0000000u;
  for (int i = 0; i < NVEC * VSTRIDE; i++) ((uint8_t *)r)[320 + i] = (uint8_t)rnd(seed);
}
#else
// rdi = in, rsi = out, rdx = the address as an offset into the window: the store goes through %gs, as wasm2c's do.
#define ZLOAD(n, o) "vmovdqu64 " #o "(%rdi),%zmm" #n "\n"
#define ZSTORE(n, o) "vmovdqu64 %zmm" #n "," #o "(%rdi)\n"
#define YLOAD(n, o) "vmovdqu " #o "(%rdi),%ymm" #n "\n"
#define YSTORE(n, o) "vmovdqu %ymm" #n "," #o "(%rdi)\n"
#define SIXTEEN(M) M(0,320) M(1,384) M(2,448) M(3,512) M(4,576) M(5,640) M(6,704) M(7,768) M(8,832) M(9,896) M(10,960) M(11,1024) M(12,1088) M(13,1152) M(14,1216) M(15,1280)
#define UPPER(M) M(16,1344) M(17,1408) M(18,1472) M(19,1536) M(20,1600) M(21,1664) M(22,1728) M(23,1792) M(24,1856) M(25,1920) M(26,1984) M(27,2048) M(28,2112) M(29,2176) M(30,2240) M(31,2304)
#define BODY(NAME, LOADS, STORES)                                                                                      \
  __asm__(".text\n.p2align 4\n.globl " NAME "\n" NAME ":\n"                                                            \
          "pushq %rbx\npushq %rbp\npushq %r12\npushq %r13\npushq %r14\npushq %r15\npushq %rsi\n" LOADS                  \
          "pushq 256(%rdi)\npopfq\n"                                                                                   \
          "movq (%rdi),%rax\nmovq 8(%rdi),%rbx\nmovq 16(%rdi),%rcx\nmovq 32(%rdi),%rsi\nmovq 48(%rdi),%rbp\n"          \
          "movq 64(%rdi),%r8\nmovq 72(%rdi),%r9\nmovq 80(%rdi),%r10\nmovq 88(%rdi),%r11\nmovq 96(%rdi),%r12\n"         \
          "movq 104(%rdi),%r13\nmovq 112(%rdi),%r14\nmovq 120(%rdi),%r15\nmovq 40(%rdi),%rdi\n"                        \
          "movb $0,%gs:(%rdx)\n"                                                                                       \
          "pushq %rdi\npushfq\nmovq 16(%rsp),%rdi\npopq 256(%rdi)\npopq 40(%rdi)\n"                                    \
          "movq %rax,(%rdi)\nmovq %rbx,8(%rdi)\nmovq %rcx,16(%rdi)\nmovq %rsi,32(%rdi)\nmovq %rbp,48(%rdi)\n"          \
          "movq %r8,64(%rdi)\nmovq %r9,72(%rdi)\nmovq %r10,80(%rdi)\nmovq %r11,88(%rdi)\nmovq %r12,96(%rdi)\n"         \
          "movq %r13,104(%rdi)\nmovq %r14,112(%rdi)\nmovq %r15,120(%rdi)\n" STORES                                     \
          "popq %rsi\npopq %r15\npopq %r14\npopq %r13\npopq %r12\npopq %rbp\npopq %rbx\nvzeroupper\nret\n")
BODY("rk_probe512", SIXTEEN(ZLOAD) UPPER(ZLOAD), SIXTEEN(ZSTORE) UPPER(ZSTORE));
BODY("rk_probe256", SIXTEEN(YLOAD), SIXTEEN(YSTORE));
void rk_probe512(struct regs *in, struct regs *out, uint64_t addr);
void rk_probe256(struct regs *in, struct regs *out, uint64_t addr);
static bool wide;
void rk_probe(struct regs *in, struct regs *out, uint64_t addr) { (wide ? rk_probe512 : rk_probe256)(in, out, addr); }
static bool same(const struct regs *a, const struct regs *b) {
  for (int i = 0; i < 16; i++)
    if (i != 3 && i != 7 && a->g[i] != b->g[i]) return false;
  if ((a->flags ^ b->flags) & 0x8d5) return false;
  for (int i = 0; i < (wide ? 32 : 16); i++)
    if (memcmp(a->v[i], b->v[i], wide ? 64 : 32)) return false;
  return true;
}
static void fill(struct regs *r, uint64_t *seed) {
  for (int i = 0; i < 32; i++) r->g[i] = rnd(seed);
  r->flags = (rnd(seed) & 0x8d5) | 0x202;
  for (size_t i = 0; i < sizeof r->v; i++) ((uint8_t *)r->v)[i] = (uint8_t)rnd(seed);
}
#endif

static _Atomic long bad_regs, bad_mask, bad_alt, bad_gs;

static void task_body(void) {
  struct task *t = this_cpu()->cur;
  struct regs in, out;
  uint64_t seed = 0x9e3779b97f4a7c15ull * (uint64_t)(t->id + 1);
  for (int r = 0; r < rounds; r++) {
    memset(&in, 0, sizeof in);
    memset(&out, 0, sizeof out);
    fill(&in, &seed);
    size_t off = ((size_t)r % (WINDOW_BYTES / P)) * P + (size_t)(rnd(&seed) % P);
#if defined(__x86_64__)
    _Static_assert(offsetof(struct regs, v) == 320, "layout");
    uint64_t addr = off;
#else
    uint64_t addr = (uint64_t)(uintptr_t)(t->window + off);
#endif
    int before = tls_id;  // plain use of a thread-local around a fault: the compiler may keep its address
    rk_probe(&in, &out, addr);
    int cached = tls_id;
    if (cached != this_cpu()->id) t->tls_stale++;
    (void)before;
    if (!same(&in, &out)) atomic_fetch_add(&bad_regs, 1);
#if defined(__x86_64__)
    if (__builtin_ia32_rdgsbase64() != (uint64_t)(uintptr_t)t->window) atomic_fetch_add(&bad_gs, 1);
#endif
    sigset_t m;
    pthread_sigmask(SIG_BLOCK, NULL, &m);
    if (sigismember(&m, SIGSEGV) || sigismember(&m, SIGBUS) || sigismember(&m, SIGALRM)) atomic_fetch_add(&bad_mask, 1);
    stack_t s;
    sigaltstack(NULL, &s);
    if (s.ss_sp != this_cpu()->altstack) atomic_fetch_add(&bad_alt, 1);
    if (r % 1024 == 1023)  // start over with an empty window
      must_map(t->window, 1024 * P, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED | MAP_NORESERVE, -1, 0);
  }
  atomic_fetch_sub(&live, 1);
  struct cpu *c = this_cpu();
  t->done = 1;
  rk_swap(&t->ctx, &c->idle);
  abort();
}

static void *cpu_main(void *arg) {
  struct cpu *c = arg;
  tls_cpu = c;
  tls_id = c->id;
  c->altstack = malloc(ALT);
  stack_t s = {.ss_sp = c->altstack, .ss_size = ALT};
  if (sigaltstack(&s, NULL)) die("sigaltstack");
  while (atomic_load(&live)) {
    struct task *t = dequeue();
    if (t) run_task(c, t);
  }
  return NULL;
}

int main(int argc, char **argv) {
  if (argc < 4) return 2;
  P = (size_t)getpagesize();
  nthreads = atoi(argv[1]);
  ntasks = atoi(argv[2]);
  rounds = atoi(argv[3]);
#if defined(__x86_64__)
  wide = __builtin_cpu_supports("avx512f");
  printf("vector registers: %s\n", wide ? "AVX-512" : "AVX");
#endif
  ram_fd = ram_file((size_t)ntasks * 64 * P);
#ifdef __APPLE__
  resume_page = must_map(NULL, P, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
#endif
  struct sigaction sa = {0};
  sa.sa_sigaction = on_fault;
  sa.sa_flags = SA_SIGINFO | SA_NODEFER;  // on the task's own stack, and nothing blocked while it runs
  sigaction(SIGSEGV, &sa, NULL);
  sigaction(SIGBUS, &sa, NULL);
  if (getenv("SANDBOX")) enter_sandbox();
  struct task *tasks = calloc((size_t)ntasks, sizeof *tasks);
  atomic_store(&live, ntasks);
  for (int i = 0; i < ntasks; i++) {
    struct task *t = &tasks[i];
    t->id = i;
    t->seed = (uint64_t)i * 7919 + 1;
    t->window = must_map(NULL, WINDOW_BYTES, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
    char *stack = must_map(NULL, STACK, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    uintptr_t top = (uintptr_t)stack + STACK - 64;
#if defined(__aarch64__)
    t->ctx.sp = top;
    t->ctx.x19_x30[11] = (uint64_t)(uintptr_t)task_body;
#else
    t->ctx.rsp = top - 8;
    t->ctx.rip = (uint64_t)(uintptr_t)task_body;
#endif
    enqueue(t);
  }
  pthread_t th[MAX_WORKERS];
  double t0 = now_us();
  for (int i = 0; i < nthreads; i++) {
    cpus[i].id = i;
    pthread_create(&th[i], NULL, cpu_main, &cpus[i]);
  }
  for (int i = 0; i < nthreads; i++) pthread_join(th[i], NULL);
  long faults = 0, slept = 0, moved = 0, stale = 0;
  for (int i = 0; i < ntasks; i++) faults += tasks[i].faults, slept += tasks[i].slept, moved += tasks[i].moved, stale += tasks[i].tls_stale;
  printf("%d threads, %d tasks: %ld faults, %ld slept, %ld ended on another thread, %.1f s\n", nthreads, ntasks, faults, slept, moved,
         (now_us() - t0) / 1e6);
  printf("wrong registers %ld, wrong signal mask %ld, wrong alternate stack %ld, wrong %%gs %ld\n", atomic_load(&bad_regs),
         atomic_load(&bad_mask), atomic_load(&bad_alt), atomic_load(&bad_gs));
  printf("thread-local read from the wrong thread: %ld (expected when the compiler caches its address)\n", stale);
  return atomic_load(&bad_regs) || atomic_load(&bad_mask) || atomic_load(&bad_alt) || atomic_load(&bad_gs);
}
