// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// What the C code of the guest's programs and that of its kernel need to call each other, for the
// programs with address spaces of their own. src/program_glue.zig writes the code for each image.
#pragma once

#include <stdatomic.h>
#include <stddef.h>
#include "uk.h"

/* What a program has to know of the CPU that runs it: `Cpu` in programs.zig. */
struct uk_cpu {
  w2c_uk *kernel; /* its instance */
  u64 *stack_pointer, *thread_pointer; /* in that, for the program that runs */
  _Atomic uint32_t in_program;
  uint32_t yield; /* the kernel asks for uk_program_yield() */
  int64_t *fuel; /* of its thread: what is left until others are to run, if the kernel counts that */
};

/* What a program imports from: `Imports` in programs.zig, which says more. */
struct w2c_kernel {
  struct uk_cpu *cpu;
  _Atomic uint32_t in_kernel;
  u64 stack_pointer, thread_pointer; /* the program's */
  wasm_rt_shared_memory_t *memory, *page_table; /* `Memories` in address_spaces.zig */
  uintptr_t stack_limit;
  uint32_t *units, given; /* of the fuel, what is left to the program, and what it was given. Null: it does not count */
};
/* It calls the kernel after that, however much there is. */
#define UK_MOST_UNITS 65536

/* `Program` in programs.zig. */
struct uk_program {
  const char *name;
  size_t instance_size;
  u64 mem_size; /* of its data */
  void (*instantiate)(void *, struct w2c_kernel *);
  void (*deinit)(void *);
  u64 (*entry)(void *, u64 sp);
  void (*init_data)(void *);
  u32 (*call_clone)(void *, u64 function, u64 arg);
  void (*call_sighandler)(void *, u64 function, u32 signal);
  void (*call_sigaction)(void *, u64 function, u32 signal, u64 info, u64 context);
  u32 *(*fork_state)(void *);
  u32 *(*units)(void *);
};
extern const struct uk_program uk_programs[];
extern const size_t uk_program_count;

/* The page of the guest's memory that a program finds at @address, for one that looks for it itself (wasm_mmu.zig). */
u32 uk_program_frame(struct w2c_kernel *k, u64 address, u32 write);

/* program_host.zig: */

/* That page, or 0 if there is none that the program may use so. */
u32 uk_page_table_look_up(const struct w2c_kernel *k, u64 address, u32 write);

/* The running task has no more stack: it ends as if it had touched the end. */
_Noreturn void uk_program_stack_ended(void);
/* The kernel lets other tasks run, before the program goes on: maybe on another CPU, and so in another thread. */
void uk_program_yield(struct w2c_kernel *k);
/* An exception left the kernel for the program, which goes on. */
void uk_program_passed_kernel(struct w2c_kernel *k);

#if WASM_RT_USE_SEGUE && WASM_RT_SEGUE_FREE_SEGMENT
/* The register that has the address of a program's memory (src/native.zig). The kernel does without, but may go on with
 * other programs, and so after it the program's is to be set again. */
static inline uintptr_t uk_segment(void) { return wasm_rt_segue_read_base(); }
static inline void uk_set_segment(uintptr_t base) { wasm_rt_segue_write_base(base); }
#else
static inline uintptr_t uk_segment(void) { return 0; }
static inline void uk_set_segment(uintptr_t base) { (void)base; }
#endif

/* From the program's code to the kernel's, on the same stack, and back. The code of a program may be stopped at any
 * instruction, and go on on another CPU: `in_kernel` says that it cannot, from before anything here looks at the CPU
 * until after that. The fences are for the signal handlers of this thread. */
static inline void uk_to_kernel(struct w2c_kernel *k) {
  atomic_store_explicit(&k->in_kernel, 1, memory_order_relaxed);
  atomic_signal_fence(memory_order_seq_cst);
  struct uk_cpu *cpu = k->cpu;
  if (k->units) {
    *cpu->fuel -= k->given - *k->units;
    k->given = *k->units;
  }
  *cpu->stack_pointer = k->stack_pointer;
  atomic_store_explicit(&cpu->in_program, 0, memory_order_relaxed);
  atomic_signal_fence(memory_order_seq_cst);
}
static inline void uk_to_program(struct w2c_kernel *k) {
  if (__builtin_expect(k->cpu->yield, 0)) uk_program_yield(k);
  struct uk_cpu *cpu = k->cpu;
  k->stack_pointer = *cpu->stack_pointer;
  k->thread_pointer = *cpu->thread_pointer;
  if (k->units) {
    const int64_t fuel = *cpu->fuel;
    *k->units = k->given = fuel < 1 ? 1 : fuel > UK_MOST_UNITS ? UK_MOST_UNITS : (uint32_t)fuel;
  }
  atomic_signal_fence(memory_order_seq_cst);
  atomic_store_explicit(&cpu->in_program, 1, memory_order_relaxed);
  atomic_signal_fence(memory_order_seq_cst);
  atomic_store_explicit(&k->in_kernel, 0, memory_order_relaxed);
}

/* Around whatever a program calls of the kernel, which needs room on the stack. */
static inline void uk_enter_kernel(struct w2c_kernel *k) {
  if (__builtin_expect((uintptr_t)__builtin_frame_address(0) < k->stack_limit, 0)) uk_program_stack_ended();
  uk_to_kernel(k);
}
static inline void uk_leave_kernel(struct w2c_kernel *k) {
  uk_to_program(k);
  uk_set_segment((uintptr_t)k->memory->data);
}
