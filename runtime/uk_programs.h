// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// What the C code of the guest's programs and that of its kernel need to call each other, for the
// programs that run in windows (windows.zig). src/program_glue.zig writes the code for each image.
#pragma once

#include <stdatomic.h>
#include <stddef.h>
#include "uk.h"

/* What a program imports from: `Imports` in programs.zig, which says more. */
struct w2c_kernel {
  w2c_uk *instance;
  wasm_rt_shared_memory_t *memory;
  u64 memory_base, table_base;
  u64 none;
  uintptr_t stack_limit;
  _Atomic uint32_t *in_program;
};

/* `Program` in programs.zig. */
struct uk_program {
  const char *name;
  size_t instance_size;
  u64 mem_size, mem_align;
  void (*instantiate)(void *, struct w2c_kernel *);
  void (*deinit)(void *);
  u64 (*entry)(void *, u64 sp);
  void (*init_data)(void *);
  u32 (*call_clone)(void *, u64 function, u64 arg);
  void (*call_sighandler)(void *, u64 function, u32 signal);
  void (*call_sigaction)(void *, u64 function, u32 signal, u64 info, u64 context);
  u32 *(*fork_state)(void *);
};
extern const struct uk_program uk_programs[];
extern const size_t uk_program_count;

/* The running task has no more stack: it ends as if it had touched the end. (program_host.zig) */
_Noreturn void uk_program_stack_ended(void);

#if WASM_RT_USE_SEGUE && WASM_RT_SEGUE_FREE_SEGMENT
/* The register that has the address of a memory. What a module exports sets it to that of the module, and
 * leaves it so: after a call from one module to another, the caller's is to be set again. */
static inline uintptr_t uk_segment(void) { return wasm_rt_last_segment_val; }
static inline void uk_set_segment(uintptr_t base) {
  if (wasm_rt_last_segment_val == base) return;
  wasm_rt_last_segment_val = base;
  if (wasm_rt_fsgsbase_inst_supported) __builtin_ia32_wrgsbase64(base);
  else wasm_rt_syscall_set_segue_base((void *)base);
}
#else
static inline uintptr_t uk_segment(void) { return 0; }
static inline void uk_set_segment(uintptr_t base) { (void)base; }
#endif

/* Around whatever a program calls of the kernel, which needs room on the stack, and must not be
 * interrupted as a program is. The fences are for the signal handlers of this thread. */
static inline void uk_enter_kernel(struct w2c_kernel *k) {
  if (__builtin_expect((uintptr_t)__builtin_frame_address(0) < k->stack_limit, 0)) uk_program_stack_ended();
  atomic_store_explicit(k->in_program, 0, memory_order_relaxed);
  atomic_signal_fence(memory_order_seq_cst);
}
static inline void uk_leave_kernel(struct w2c_kernel *k) {
  uk_set_segment((uintptr_t)k->memory->data);
  atomic_signal_fence(memory_order_seq_cst);
  atomic_store_explicit(k->in_program, 1, memory_order_relaxed);
}
