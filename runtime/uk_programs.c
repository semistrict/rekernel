// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// What program_host.zig needs C for: the kernel that wasm2c translated, and wasm2c's runtime.

#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include "uk_programs.h"
#include "wasm-rt-exceptions.h"
#include "wasm-rt-impl.h"

/* A memory of @pages at @base, as wasm2c's runtime has them: a window, or a page table. */
void *uk_memory_at(uintptr_t base, uint32_t pages, bool is64) {
  wasm_rt_shared_memory_t *memory = calloc(1, sizeof(*memory));
  if (!memory) return NULL;
  memory->data = (void *)base;
  memory->page_size = 65536;
  memory->pages = memory->max_pages = pages;
  memory->size = memory->ram_size = memory->pages * memory->page_size;
  memory->is64 = is64;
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

/* For uk_catch.h: an exception came to where the program catches it. Did it pass the kernel, then that does not return to the program. */
void uk_program_caught(struct w2c_kernel *k) {
  if (!atomic_load_explicit(&k->in_kernel, memory_order_relaxed)) return;
  uk_program_passed_kernel(k);
  uk_set_segment((uintptr_t)k->memory->data);
}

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

/* The program found no page at @address. The kernel puts one there, or ends it. Before the program goes on, others may
 * run, for which the kernel takes the page away again. */
u32 uk_program_frame(struct w2c_kernel *k, u64 address, u32 write) {
  u32 frame;
  do {
    uk_enter_kernel(k);
    (void)w2c_uk_kw_uk_mmu_fault_pfn(k->cpu->kernel, address, write);
    uk_leave_kernel(k);
    frame = uk_page_table_look_up(k, address, write);
  } while (!frame);
  return frame;
}
/* The program touched @address in its window, which the kernel has to allow first, or ends it for. */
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

/* Call @function, which runs the program of @k, and return 1, or 0 if it left with an exception. That is on its way
 * still, for wasm_rt_throw(). Either way the program does not run any more, before an exception can go to anywhere else
 * than here: the kernel may have one of its own, whenever the program can be stopped. */
int uk_program_try(struct w2c_kernel *k, void (*function)(void *), void *arg) {
  WASM_RT_UNWIND_TARGET *const outer = wasm_rt_get_unwind_target();
  WASM_RT_UNWIND_TARGET here;
  const int threw = wasm_rt_try(here);
  if (!threw) {
    wasm_rt_set_unwind_target(&here);
    function(arg);
  }
  uk_to_kernel(k);
  wasm_rt_set_unwind_target(outer);
  return !threw;
}

/* The program did what ends it, with a signal of the guest. Returns if the kernel did it. */
void uk_program_trap(w2c_uk *kernel, uint32_t signal) { w2c_uk_kw_uk_trap(kernel, signal); }
