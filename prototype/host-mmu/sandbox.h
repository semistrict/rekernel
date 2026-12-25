// The OS sandbox of today's images, for the tests to run in: the Seatbelt profile and the seccomp list of
// kw_w2c_apply_sandbox (runtime/rekernel_host.zig), x86-64 only on Linux.
#pragma once
#include "hostmmu.h"
#if defined(__APPLE__)
extern int sandbox_init(const char *profile, uint64_t flags, char **error);
static void enter_sandbox(void) {
  char *error = NULL;
  if (sandbox_init("(version 1)\n(deny default)\n(allow process-info* (target self))\n(allow process-fork)\n"
                   "(allow signal (target same-sandbox))\n(allow sysctl-read)\n", 0, &error)) {
    fprintf(stderr, "sandbox_init: %s\n", error ? error : "?");
    _exit(1);
  }
  if (open("/etc/hosts", O_RDONLY) >= 0) _exit(5);  // it is on
}
#elif defined(__x86_64__)
#include <linux/filter.h>
#include <linux/seccomp.h>
#include <sys/prctl.h>
static void enter_sandbox(void) {
  static const unsigned allowed[] = {
      0, 1, 17, 18, 8, 74, 75, 285, 3, 5, 7, 271, 72, 291, 233, 232, 281, 43, 288, 44, 45, 46, 47, 51, 52, 48, 54, 55,
      9, 11, 10, 26, 27, 28, 12, 228, 35, 230, 318, 202, 13, 14, 15, 24, 158, 56, 131, 61, 62, 234, 39, 186, 273, 334, 60, 231};
  enum { N = sizeof allowed / sizeof *allowed };
  struct sock_filter f[2 * N + 5];
  int n = 0;
  f[n++] = (struct sock_filter)BPF_STMT(BPF_LD | BPF_W | BPF_ABS, 0);
  for (int i = 0; i < N; i++) {
    f[n++] = (struct sock_filter)BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, allowed[i], 0, 1);
    f[n++] = (struct sock_filter)BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW);
  }
  f[n++] = (struct sock_filter)BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, 435, 0, 1);  // clone3
  f[n++] = (struct sock_filter)BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | ENOSYS);
  f[n++] = (struct sock_filter)BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EPERM);
  struct sock_fprog p = {.len = (unsigned short)n, .filter = f};
  if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) || prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &p)) die("seccomp");
  if (open("/etc/hosts", O_RDONLY) >= 0) _exit(5);  // it is on
}
#endif
