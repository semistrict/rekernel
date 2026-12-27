// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// The program that tries instructions that access memory. The file that includes this says which, in `accesses()`. They
// run in a function that is small and in one that has many variables, where a browser's programs call helpers for
// them (src/wasm_mmu.zig). A child does them to pages that it still shares.
#include <stdint.h>
#include <sys/wait.h>

#include "report.h"

#define INLINE static inline __attribute__((always_inline))

/** Whether each does what it should to two pages, which have only zeros in them, and again afterwards. */
INLINE int accesses(uint8_t *pages);
/** Makes the first bytes of a page zeros, by one of the instructions. */
INLINE void clear(uint8_t *page);

static volatile uint64_t one = 1;

static __attribute__((noinline)) int among_few_variables(uint8_t *pages)
{
	return accesses(pages);
}

#define TEN(DO, n) DO(n##0) DO(n##1) DO(n##2) DO(n##3) DO(n##4) DO(n##5) DO(n##6) DO(n##7) DO(n##8) DO(n##9)
#define HUNDRED(DO, n)                                                                                               \
	TEN(DO, n##0) TEN(DO, n##1) TEN(DO, n##2) TEN(DO, n##3) TEN(DO, n##4)                                        \
	TEN(DO, n##5) TEN(DO, n##6) TEN(DO, n##7) TEN(DO, n##8) TEN(DO, n##9)
#define DECLARE(n) uint64_t v##n = one;
#define ADD(n) sum += v##n * one;

static __attribute__((noinline)) int among_many_variables(uint8_t *pages)
{
	uint64_t sum = 0;
	int good;

	HUNDRED(DECLARE, 1) HUNDRED(DECLARE, 2) HUNDRED(DECLARE, 3)
	good = accesses(pages);
	HUNDRED(ADD, 1) HUNDRED(ADD, 2) HUNDRED(ADD, 3)
	return good && sum == 300;
}

static _Alignas(4096) uint8_t few[2 * 4096], many[2 * 4096];

int main(void)
{
	const int other = 100; // that nothing accesses, of the same page
	int good = among_few_variables(few) && among_many_variables(many);
	pid_t child;
	int status;

	few[0] = many[0] = few[other] = many[other] = 5;
	child = fork(); // which a part of the kernel cannot
	if (child == 0) {
		clear(few);
		clear(many);
		_exit(few[other] == 5 && many[other] == 5 && among_few_variables(few) && among_many_variables(many));
	}
	if (child > 0)
		good &= waitpid(child, &status, 0) == child && WIFEXITED(status) && WEXITSTATUS(status) == 1 &&
			few[0] == 5 && many[0] == 5;
	return report(good);
}
