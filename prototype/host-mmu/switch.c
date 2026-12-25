// Phase A, test 5 without a guest kernel: the host's part of a switch, one way.
//   fiber    swap native stacks and the window base on one thread (the new design, both on one CPU)
//   thread   wake another thread of this process and sleep (the new design, two CPUs)
//   process  wake another process and sleep (today: every program is a host process)
#include "hostmmu.h"
#include "swap.h"
#ifdef __APPLE__
#include <os/os_sync_wait_on_address.h>
static void wait_on(_Atomic uint32_t *w, uint32_t v, bool shared) {
  os_sync_wait_on_address(w, v, 4, shared ? OS_SYNC_WAIT_ON_ADDRESS_SHARED : OS_SYNC_WAIT_ON_ADDRESS_NONE);
}
static void wake(_Atomic uint32_t *w, bool shared) {
  os_sync_wake_by_address_any(w, 4, shared ? OS_SYNC_WAKE_BY_ADDRESS_SHARED : OS_SYNC_WAKE_BY_ADDRESS_NONE);
}
#else
#include <linux/futex.h>
#include <sys/syscall.h>
static void wait_on(_Atomic uint32_t *w, uint32_t v, bool shared) {
  syscall(SYS_futex, w, FUTEX_WAIT | (shared ? 0 : FUTEX_PRIVATE_FLAG), v, NULL, NULL, 0);
}
static void wake(_Atomic uint32_t *w, bool shared) {
  syscall(SYS_futex, w, FUTEX_WAKE | (shared ? 0 : FUTEX_PRIVATE_FLAG), 1, NULL, NULL, 0);
}
#endif
#define ROUNDS 100000

static _Atomic uint32_t *turn;
static void side(uint32_t me, bool shared) {
  for (int i = 0; i < ROUNDS; i++) {
    uint32_t v;
    while (((v = atomic_load(turn)) & 1) != me) wait_on(turn, v, shared);
    atomic_store(turn, v + 1);
    wake(turn, shared);
  }
}
static void *side_thread(void *arg) {
  side(1, false);
  return arg;
}

static struct ctx main_ctx, other_ctx;
static char *windows[2];
static uint64_t bounced;
static void load_base(int i) {
#if defined(__x86_64__)
  __builtin_ia32_wrgsbase64((uint64_t)(uintptr_t)windows[i]);
#else
  __asm__ volatile("" : : "r"(windows[i]));
#endif
}
static void other(void) {
  for (;;) {
    windows[1][0]++;
    bounced++;
    load_base(0);
    rk_swap(&other_ctx, &main_ctx);
  }
}

int main(void) {
  for (int i = 0; i < 2; i++) windows[i] = must_map(NULL, 1 << 20, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
  char *stack = must_map(NULL, 1 << 18, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
  ctx_init(&other_ctx, stack + (1 << 18) - 64, other);
  double t = now_us();
  for (int i = 0; i < ROUNDS * 10; i++) {
    windows[0][0]++;
    load_base(1);
    rk_swap(&main_ctx, &other_ctx);
  }
  printf("fiber   %7.3f us\n", (now_us() - t) / (ROUNDS * 20.0));
  turn = shared_zeroed(4096);
  pthread_t th;
  t = now_us();
  pthread_create(&th, NULL, side_thread, NULL);
  side(0, false);
  pthread_join(th, NULL);
  printf("thread  %7.3f us\n", (now_us() - t) / (2.0 * ROUNDS));
  atomic_store(turn, 0);
  t = now_us();
  pid_t p = fork();
  if (!p) {
    side(1, true);
    _exit(0);
  }
  side(0, true);
  waitpid(p, NULL, 0);
  printf("process %7.3f us\n", (now_us() - t) / (2.0 * ROUNDS));
  return bounced == ROUNDS * 10 ? 0 : 1;
}
