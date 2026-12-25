// Phase A, test 4, the other half: one program that recurses without end must not take the image down.
//
// A fault that may sleep has to be handled on the program's own stack, but a stack overflow can only be
// handled on another one, and the choice is made for each signal, not each fault. So give them different ones:
//   window page not present: SIGBUS, handled on the program's stack
//     macOS: the window is reserved PROT_NONE. Linux: it is a mapping of an empty file.
//   native stack overflow:   SIGSEGV, handled on the thread's alternate stack
//     macOS: the guard is an unmapped hole. Linux: PROT_NONE, or a hole.
//   write to a read-only page (copy-on-write): SIGBUS on macOS, SIGSEGV on Linux, where the handler takes the
//     page away and returns, so that the write faults again as SIGBUS.
#include "sandbox.h"
#include <setjmp.h>

static size_t P;
static char *window, *stack, *alt;
static int ram_fd;
#ifdef __linux__
static int empty_fd;
#endif
static jmp_buf kernel;
static int on_own_stack, on_alt_stack, demoted, overflows;

static bool within(const void *p, const char *base, size_t len) { return (const char *)p >= base && (const char *)p < base + len; }
#define STACK (256u << 10)
#define ALT (64u << 10)
#define LEN (1u << 20)

static void window_reserve(char *at, size_t len) {
#ifdef __linux__
  must_map(at, len, PROT_READ | PROT_WRITE, MAP_SHARED | (at ? MAP_FIXED : 0), empty_fd, 0);
#else
  must_map(at, len, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED, -1, 0);
#endif
}

static void on_bus(int sig, siginfo_t *info, void *ctx) {
  char here = 0;
  (void)sig, (void)ctx;
  if (!within(info->si_addr, window, LEN)) _exit(3);
  if (within(&here, stack, STACK)) on_own_stack++;
  size_t off = (size_t)((char *)info->si_addr - window) & ~(P - 1);
  must_map(window + off, P, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_FIXED, ram_fd, (off_t)off);
}
static void on_segv(int sig, siginfo_t *info, void *ctx) {
  char here = 0;
  (void)sig, (void)ctx;
  if (!within(&here, alt, ALT)) _exit(4);
  on_alt_stack++;
  if (within(info->si_addr, window, LEN)) {
    demoted++;
    window_reserve(window + ((size_t)((char *)info->si_addr - window) & ~(P - 1)), P);
    return;
  }
  overflows++;
  siglongjmp(kernel, 1);  // the guest kernel kills the program and runs another
}

static volatile int depth;
static __attribute__((noinline)) int recurse(int n) {
  volatile char frame[512];
  frame[n % 512] = (char)n;
  depth++;
  return recurse(n + 1) + frame[(n + 1) % 512];
}
static void program(int bad) {
  for (size_t i = 0; i < 8; i++) window[i * P]++;
  // As after fork(): read-only, then written.
  if (mprotect(window, P, PROT_READ)) die("mprotect");
  window[1] = 7;
  if (bad) recurse(0);
}

// Call program(bad) on `stack`.
static int argument;
static void entry(void) {
  program(argument);
  siglongjmp(kernel, 2);
}
static __attribute__((noinline)) int run(int bad) {
  int r = sigsetjmp(kernel, 1);
  if (r) return r;
  argument = bad;
  char *top = stack + STACK - 64;
#if defined(__aarch64__)
  __asm__ volatile("mov sp, %0\nbr %1" : : "r"(top), "r"(entry));
#else
  __asm__ volatile("movq %0, %%rsp\ncallq *%1" : : "r"(top), "r"(entry));
#endif
  __builtin_unreachable();
}

int main(void) {
  P = (size_t)getpagesize();
  ram_fd = ram_file(LEN);
#ifdef __linux__
  empty_fd = memfd_create("nothing", MFD_CLOEXEC);
#endif
  char *area = must_map(NULL, LEN + STACK + (4 << 20), PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
  window = area;
  window_reserve(window, LEN);
  stack = area + LEN + (2 << 20);
  must_map(stack, STACK, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED, -1, 0);
  munmap(stack - (1 << 20), 1 << 20);  // the hole below the stack
  alt = malloc(ALT);
  stack_t s = {.ss_sp = alt, .ss_size = ALT};
  if (sigaltstack(&s, NULL)) die("sigaltstack");
  struct sigaction sa = {0};
  sa.sa_sigaction = on_bus;
  sa.sa_flags = SA_SIGINFO | SA_NODEFER;
  sigaction(SIGBUS, &sa, NULL);
  sa.sa_sigaction = on_segv;
  sa.sa_flags = SA_SIGINFO | SA_NODEFER | SA_ONSTACK;
  sigaction(SIGSEGV, &sa, NULL);
  if (getenv("SANDBOX")) enter_sandbox();
  int good = 0, killed = 0;
  for (int i = 0; i < 100; i++) {
    window_reserve(window, LEN);
    int r = run(i % 2);
    if (r == 2) good++;
    if (r == 1) killed++;
  }
  printf("%d programs ran, %d recursed without end and were killed alone (last at depth %d)\n", good, killed, depth / (killed ? killed : 1));
  printf("page faults on the program's stack %d, overflows on the alternate stack %d, copy-on-write turned into SIGBUS %d\n", on_own_stack, overflows, demoted);
  return !(good == 50 && killed == 50 && on_own_stack >= 800 && overflows == 50);
}
