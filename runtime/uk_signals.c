// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// What signals.zig needs C for: what a signal says about the thread that it stopped, and where that goes on.

#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include <signal.h>
#include <stddef.h>
#include <stdint.h>
#ifdef __APPLE__
#include <sys/ucontext.h> /* <ucontext.h> is for the deprecated functions only */
#else
#include <ucontext.h>
#endif

struct uk_signal { /* `Signal` in signals.zig */
  uintptr_t address; /* that the thread touched */
  uintptr_t pc, sp;
  uint32_t write; /* to `address` */
};

#if defined(__linux__) && defined(__x86_64__)
#define UK_PC(uc) (uc)->uc_mcontext.gregs[REG_RIP]
#define UK_SP(uc) (uc)->uc_mcontext.gregs[REG_RSP]
static uint32_t uk_wrote(const ucontext_t *uc) { return (uint32_t)uc->uc_mcontext.gregs[REG_ERR] >> 1 & 1; }
#elif defined(__linux__) && defined(__aarch64__)
#include <asm/sigcontext.h>
#define UK_PC(uc) (uc)->uc_mcontext.pc
#define UK_SP(uc) (uc)->uc_mcontext.sp
static uint32_t uk_wrote(const ucontext_t *uc) {
  const char *at = (const char *)uc->uc_mcontext.__reserved, *end = at + sizeof(uc->uc_mcontext.__reserved);
  while ((size_t)(end - at) >= sizeof(struct _aarch64_ctx)) {
    const struct _aarch64_ctx *record = (const void *)at;
    if (record->magic == ESR_MAGIC) return ((const struct esr_context *)record)->esr >> 6 & 1;
    if (record->magic == 0 || record->size == 0) break;
    at += record->size;
  }
  return 0;
}
#elif defined(__APPLE__) && defined(__aarch64__)
#define UK_PC(uc) (uc)->uc_mcontext->__ss.__pc
#define UK_SP(uc) (uc)->uc_mcontext->__ss.__sp
static uint32_t uk_wrote(const ucontext_t *uc) { return (uint32_t)uc->uc_mcontext->__es.__esr >> 6 & 1; }
#elif defined(__APPLE__) && defined(__x86_64__)
#define UK_PC(uc) (uc)->uc_mcontext->__ss.__rip
#define UK_SP(uc) (uc)->uc_mcontext->__ss.__rsp
static uint32_t uk_wrote(const ucontext_t *uc) { return (uint32_t)uc->uc_mcontext->__es.__err >> 1 & 1; }
#else
#error "no signal context for this host"
#endif

void uk_signal_read(const siginfo_t *info, const void *context, struct uk_signal *signal) {
  const ucontext_t *uc = context;
  *signal = (struct uk_signal){
    .address = (uintptr_t)info->si_addr,
    .pc = (uintptr_t)UK_PC(uc),
    .sp = (uintptr_t)UK_SP(uc),
    .write = uk_wrote(uc),
  };
}
/* The thread goes on with @function, which does not return, below @sp. */
void uk_signal_continue(void *context, void (*function)(void), uintptr_t sp) {
  ucontext_t *uc = context;
  sp &= ~(uintptr_t)15;
#if defined(__x86_64__)
  sp -= 8; /* as after a call */
#endif
  UK_PC(uc) = (__typeof__(UK_PC(uc)))(uintptr_t)function;
  UK_SP(uc) = (__typeof__(UK_SP(uc)))sp;
}

/* ---- For programs (program_host.zig) ---- */

#if defined(__APPLE__) && defined(__aarch64__)
/* The thread is on the signal's stack, but has to call @function on its own, and then go on where it was. What it has
 * in its registers waits there. Only the return from a signal gives them all back, so there is another one. */
struct uk_call {
  struct __darwin_mcontext64 registers;
  void (*function)(uint64_t address, uint32_t write);
  uint64_t address;
  uint32_t write;
};
_Noreturn void uk_call_ended(struct uk_call *call);
__asm__(".text\n.p2align 2\n.globl _uk_call_ended\n_uk_call_ended:\n  brk #0x524b\n");

_Noreturn static void uk_call(struct uk_call *call) {
  call->function(call->address, call->write);
  uk_call_ended(call);
}
/* @signal waits until uk_signal_called(). */
void uk_signal_call(void *context, void (*function)(uint64_t address, uint32_t write), uint64_t address, uint32_t write,
                    int signal) {
  ucontext_t *uc = context;
  const uintptr_t red_zone = 128;
  struct uk_call *call = (void *)((UK_SP(uc) - red_zone - sizeof(*call)) & ~(uintptr_t)15);
  *call = (struct uk_call){ .registers = *uc->uc_mcontext, .function = function, .address = address, .write = write };
  uc->uc_mcontext->__ss.__x[0] = (uintptr_t)call;
  UK_PC(uc) = (uintptr_t)uk_call;
  UK_SP(uc) = (uintptr_t)call;
  sigaddset(&uc->uc_sigmask, signal);
}
/* Whether the signal is that of uk_call_ended(). The thread goes on with what uk_signal_call() had stopped. */
int uk_signal_called(void *context, int signal) {
  ucontext_t *uc = context;
  if (UK_PC(uc) != (uintptr_t)uk_call_ended) return 0;
  *uc->uc_mcontext = ((const struct uk_call *)uc->uc_mcontext->__ss.__x[0])->registers;
  sigdelset(&uc->uc_sigmask, signal);
  return 1;
}
#elif defined(__linux__)
/* The handler returns in another thread than it started in, which keeps its own stack for signals. */
void uk_signal_moved(void *context) { (void)sigaltstack(NULL, &((ucontext_t *)context)->uc_stack); }
#endif
