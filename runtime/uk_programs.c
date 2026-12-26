// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// What program_host.zig needs C for: the kernel that wasm2c translated, wasm2c's runtime, and what a
// signal says about the thread that it stopped.

#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include <errno.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#ifdef __APPLE__
#include <sys/ucontext.h> /* <ucontext.h> is for the deprecated functions only */
#else
#include <ucontext.h>
#endif
#include "uk_programs.h"
#include "wasm-rt-exceptions.h"
#include "wasm-rt-impl.h"

/* A window at @base, as wasm2c's runtime has memories. */
void *uk_program_memory(uintptr_t base) {
  wasm_rt_shared_memory_t *memory = calloc(1, sizeof(*memory));
  if (!memory) return NULL;
  memory->data = (void *)base;
  memory->page_size = 65536;
  memory->pages = memory->max_pages = 65536;
  memory->size = memory->ram_size = memory->pages * memory->page_size;
  memory->is64 = true;
  return memory;
}

/* Add entries to the kernel's function table, five for each of @count programs, that call @functions
 * with the program's part of @entries. Returns the number of the first one, or 0 without memory. */
uint32_t uk_program_add_entries(w2c_uk *kernel, const wasm_rt_function_ptr_t functions[5], char *entries,
                                size_t entry_size, uint32_t count) {
  const wasm_rt_func_type_t types[5] = {
    wasm2c_uk_get_func_type(1, 1, WASM_RT_I64, WASM_RT_I64),
    wasm2c_uk_get_func_type(0, 0),
    wasm2c_uk_get_func_type(2, 1, WASM_RT_I64, WASM_RT_I64, WASM_RT_I32),
    wasm2c_uk_get_func_type(2, 0, WASM_RT_I64, WASM_RT_I32),
    wasm2c_uk_get_func_type(4, 0, WASM_RT_I64, WASM_RT_I32, WASM_RT_I64, WASM_RT_I64),
  };
  wasm_rt_funcref_table_t *table = w2c_uk_0x5F_indirect_function_table(kernel);
  uint32_t first = table->size;
  wasm_rt_funcref_t *data = realloc(table->data, (first + (size_t)count * 5) * sizeof(*data));
  if (!data) return 0;
  table->data = data;
  table->size = table->max_size = first + count * 5;
  for (uint32_t i = 0; i < count * 5; i++) {
    data[first + i] = (wasm_rt_funcref_t){
      .func_type = types[i % 5],
      .func = functions[i % 5],
      .module_instance = entries + i / 5 * entry_size,
    };
  }
  return first;
}

/* ---- The kernel in the middle of a program ---- */

/* The kernel's, which has the only memory of its kind (WASM_RT_SINGLE_GLOBAL_MEM_BASE). */
extern uint8_t *wasm_rt_global_memory_base;
void uk_program_returns(void) { uk_set_segment((uintptr_t)wasm_rt_global_memory_base); }
/* An exception on its way from the kernel does not pass uk_leave_kernel(). */
void uk_program_catches(struct w2c_kernel *k) { uk_set_segment((uintptr_t)k->memory->data); }

/* What the thread has of the program that a signal stopped, while the kernel runs: that may run other
 * programs in the meantime, and go on with this one in another thread. So these two are never part of
 * their caller, where the compiler could keep the address of a thread-local variable for both. */
struct uk_stopped {
  uintptr_t segment;
  wasm_rt_tag_t exception_tag; /* one that is on its way to where it is caught */
  uint32_t exception_size;
  int error;
  uint8_t exception[256]; /* as much as wasm-rt-exceptions-impl.c takes */
};
__attribute__((noinline)) static void uk_stop(struct uk_stopped *s) {
  s->segment = uk_segment();
  s->error = errno;
  s->exception_tag = wasm_rt_exception_tag();
  s->exception_size = wasm_rt_exception_size();
  memcpy(s->exception, wasm_rt_exception(), s->exception_size);
}
__attribute__((noinline)) static void uk_continue(const struct uk_stopped *s) {
  wasm_rt_load_exception(s->exception_tag, s->exception_size, s->exception);
  errno = s->error;
  uk_set_segment(s->segment);
}

/* The program touched @address, which the kernel has to allow first, or ends it for. */
void uk_program_fault(struct w2c_kernel *k, u64 address, int write) {
  struct uk_stopped s;
  uk_stop(&s);
  uk_to_kernel(k);
  (void)w2c_uk_kw_uk_mmu_fault_pfn(k->cpu->kernel, address, (u32)write);
  uk_to_program(k);
  uk_continue(&s);
}
/* The kernel looks for interrupts, and at the time. */
void uk_program_preempt(struct w2c_kernel *k) {
  struct uk_stopped s;
  uk_stop(&s);
  uk_to_kernel(k);
  (void)w2c_uk_kw_uk_preempt(k->cpu->kernel);
  uk_to_program(k);
  uk_continue(&s);
}
/* The kernel lets other tasks run. If @movable, that may be the last of this call: another CPU goes on with the task. */
void uk_kernel_yield(w2c_uk *kernel, int movable) { (void)w2c_uk_kw_uk_yield(kernel, (u64)movable); }
/* The program's first function, or that of a thread, returned @code. */
void uk_kernel_program_ended(w2c_uk *kernel, u64 code) { (void)w2c_uk_kw_uk_program_ended(kernel, code); }
/* For the kernel's instance: where the program that runs has its stack pointer and its thread pointer. */
u64 *uk_kernel_stack_pointer(w2c_uk *kernel) { return w2c_uk_kw_uk_usp(kernel); }
u64 *uk_kernel_thread_pointer(w2c_uk *kernel) { return w2c_uk_kw_uk_tls(kernel); }

/* Call @function, and return 1, or 0 if it left with an exception. That is on its way still, for wasm_rt_throw(). */
int uk_program_try(void (*function)(void *), void *arg) {
  WASM_RT_UNWIND_TARGET *const outer = wasm_rt_get_unwind_target();
  WASM_RT_UNWIND_TARGET here;
  const int threw = wasm_rt_try(here);
  if (!threw) {
    wasm_rt_set_unwind_target(&here);
    function(arg);
  }
  wasm_rt_set_unwind_target(outer);
  return !threw;
}

/* The program did what ends it, with a signal of the guest. Returns if the kernel did it. */
void uk_program_trap(w2c_uk *kernel, uint32_t signal) { w2c_uk_kw_uk_trap(kernel, signal); }

/* ---- What a signal stopped ---- */

struct uk_signal { /* `Signal` in program_host.zig */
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

#if defined(__APPLE__)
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
#else
/* The handler returns in another thread than it started in, which keeps its own stack for signals. */
void uk_signal_moved(void *context) { (void)sigaltstack(NULL, &((ucontext_t *)context)->uc_stack); }
#endif
