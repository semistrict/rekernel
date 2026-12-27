// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// For the C code that wasm2c writes for a program in a window (src/native.zig includes it): where the program catches an
// exception, it runs again, whatever that passed on its way. The kernel, which it may have passed, need not say so, and
// is not asked: with a program that is not where the host thinks, it could run on two CPUs at once.
#pragma once

struct w2c_kernel;
void uk_program_caught(struct w2c_kernel *k);

static inline int uk_program_tried(struct w2c_kernel *k, int caught) {
  if (__builtin_expect(caught, 0)) uk_program_caught(k);
  return caught;
}
#define wasm_rt_try(target) uk_program_tried(instance->w2c_kernel_instance, WASM_RT_SETJMP_EXN(target))
