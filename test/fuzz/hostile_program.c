// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// Runs on a kernel that somebody else took over (hostile_kernel.c), in many address spaces and threads at once: it
// touches memory everywhere, calls the kernel, leaves functions that the kernel called for ones that it was in before,
// and does what ends a program. Whatever the kernel does with it, the host stays as it is.
#include <sched.h>
#include <setjmp.h>
#include <stdint.h>
#include <unistd.h>

/* Of any of the threads, so mostly not of the one that goes there. */
static jmp_buf place;

static uint64_t next(uint64_t *random)
{
	*random ^= *random << 13;
	*random ^= *random >> 7;
	*random ^= *random << 17;
	return *random;
}

static __attribute__((noinline)) uint64_t deeper(uint64_t n)
{
	volatile uint64_t here = n;
	return n == 0 ? 0 : deeper(n - 1) + here;
}

/* Call do_something(), and stop whatever exception it leaves with, as C++ can. */
__asm__(
	".functype do_something (i64) -> (i64)\n"
	".globl caught\n"
	".type caught,@function\n"
	"caught:\n"
	".functype caught (i64) -> (i64)\n"
	".local i64\n"
	"global.get __stack_pointer\n"
	"local.set 1\n"
	"block\n"
	"try_table (catch_all 0)\n"
	"local.get 0\n"
	"call do_something\n"
	"return\n"
	"end_try_table\n"
	"end_block\n"
	"local.get 1\n"
	"global.set __stack_pointer\n"
	"i64.const 0\n"
	"end_function\n");
uint64_t caught(uint64_t *random);

__attribute__((used)) uint64_t do_something(uint64_t *random)
{
	const uint64_t what = next(random);
	/* 4 GiB, and rarely what is behind that. */
	volatile uint64_t *at = (volatile uint64_t *)(uintptr_t)(what >> (what % 512 == 0 ? 29 : 32) & ~7ul);

	switch (next(random) % 12) {
	case 0: *at = what; return 0;
	case 1: return (uint64_t)sched_yield();
	case 2: return (uint64_t)write(1, "", 0);
	case 3: return deeper(next(random) % 64);
	case 4: {
		uint64_t sum = what;
		for (unsigned i = 0; i < 100000; i++) sum = sum * 3 + *(volatile char *)random;
		return sum;
	}
	case 5: if (what % 1024 == 0) __builtin_trap(); return 0;
	case 6: if (what % 64 == 0) longjmp(place, 1); return 0;
	case 7: return (uint64_t)__builtin_wasm_memory_atomic_wait32((int *)at, 0, (long long)(what % 1000));
	case 8: return (uint64_t)__builtin_wasm_memory_atomic_notify((int *)at, (unsigned)what % 3);
	default: return *at;
	}
}

static int run(void *seed)
{
	uint64_t random = ((uint64_t)getpid() ^ (uint64_t)(uintptr_t)seed) | 1, sum = 0;

	(void)setjmp(place);
	while (next(&random) % 8192 != 0) sum += random % 2 == 0 ? caught(&random) : do_something(&random);
	return (int)sum;
}

/* What the kernel calls while the program waits for it. */
static void on_signal(int signal)
{
	uint64_t random = (uint64_t)getpid() | 1;

	for (int i = 0; i < signal; i++) (void)do_something(&random);
	if (signal % 4 == 0) longjmp(place, 1);
}
static void on_detailed_signal(int signal, void *info, void *context)
{
	uint64_t random = ((uint64_t)(uintptr_t)info ^ (uint64_t)(uintptr_t)context) | 1;

	if (signal % 4 == 0) longjmp(place, 1);
	(void)do_something(&random);
}

int main(void)
{
	/* Only the kernel knows what these mean. */
	(void)write(100, (void *)(uintptr_t)on_signal, 0);
	(void)write(101, (void *)(uintptr_t)on_detailed_signal, 0);
	(void)write(102, (void *)(uintptr_t)run, 0);
	return run(0);
}
