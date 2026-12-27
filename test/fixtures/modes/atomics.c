// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// Atomic instructions of every width, in a function that is small and in one that has many variables, where a
// browser's programs call helpers for them (src/wasm_mmu.zig). A child does them to pages that it still shares.
#include <stdint.h>
#include <sys/wait.h>

#include "report.h"

static volatile uint64_t one = 1;

#define SAW(value, type, expression, right) (wrong |= ((value)(expression) * (value)one) ^ (type)(right))

/**
 * Whether each does to a `type` what it should, and says what that was. There are instructions for the narrow ones
 * that take and leave 32 bits, and others for 64 bits: `value` is which.
 */
#define DEFINE_ATOMICS(name, type, value)                                                                            \
	static inline __attribute__((always_inline)) int name(type *p)                                               \
	{                                                                                                            \
		const value a = (value)0x91a2b3c4d5e6f708 * (value)one, b = (value)0x1f2e3d4c5b6a7988 * (value)one;  \
		type expected = b;                                                                                   \
		value wrong = 0;                                                                                     \
                                                                                                                     \
		SAW(value, type, __atomic_exchange_n(p, (type)a, __ATOMIC_SEQ_CST), 0);                              \
		SAW(value, type, __atomic_fetch_add(p, (type)b, __ATOMIC_SEQ_CST), a);                               \
		SAW(value, type, __atomic_fetch_sub(p, (type)b, __ATOMIC_SEQ_CST), a + b);                           \
		SAW(value, type, __atomic_fetch_and(p, (type)b, __ATOMIC_SEQ_CST), a);                               \
		SAW(value, type, __atomic_fetch_or(p, (type)a, __ATOMIC_SEQ_CST), a & b);                            \
		SAW(value, type, __atomic_fetch_xor(p, (type)b, __ATOMIC_SEQ_CST), (a & b) | a);                     \
		SAW(value, type, __atomic_load_n(p, __ATOMIC_SEQ_CST), a ^ b);                                       \
		__atomic_store_n(p, (type)a, __ATOMIC_SEQ_CST);                                                      \
		wrong |= __atomic_compare_exchange_n(p, &expected, (type)b, 0, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST);  \
		SAW(value, type, expected, a);                                                                       \
		SAW(value, type, __sync_val_compare_and_swap(p, (type)a, (type)b), a);                               \
		SAW(value, type, __atomic_exchange_n(p, (type)0, __ATOMIC_SEQ_CST), b);                              \
		return wrong == 0;                                                                                   \
	}
DEFINE_ATOMICS(atomics_of_8, uint8_t, uint32_t)
DEFINE_ATOMICS(atomics_of_16, uint16_t, uint32_t)
DEFINE_ATOMICS(atomics_of_32, uint32_t, uint32_t)
DEFINE_ATOMICS(atomics_of_64, uint64_t, uint64_t)
DEFINE_ATOMICS(atomics_of_8_in_64, uint8_t, uint64_t)
DEFINE_ATOMICS(atomics_of_16_in_64, uint16_t, uint64_t)
DEFINE_ATOMICS(atomics_of_32_in_64, uint32_t, uint64_t)

/** At the beginning of a page, and at the end of the next one. */
static inline __attribute__((always_inline)) int all_atomics(uint64_t *page)
{
	uint64_t *last = page + 2 * 4096 / sizeof(*page) - 1;

	return atomics_of_8((uint8_t *)page) & atomics_of_8((uint8_t *)last + 7) &
	       atomics_of_16((uint16_t *)page) & atomics_of_16((uint16_t *)last + 3) &
	       atomics_of_32((uint32_t *)page) & atomics_of_32((uint32_t *)last + 1) &
	       atomics_of_64(page) & atomics_of_64(last) &
	       atomics_of_8_in_64((uint8_t *)page) & atomics_of_8_in_64((uint8_t *)last + 7) &
	       atomics_of_16_in_64((uint16_t *)page) & atomics_of_16_in_64((uint16_t *)last + 3) &
	       atomics_of_32_in_64((uint32_t *)page) & atomics_of_32_in_64((uint32_t *)last + 1);
}

static __attribute__((noinline)) int among_few_variables(uint64_t *page)
{
	return all_atomics(page);
}

#define TEN(DO, n) DO(n##0) DO(n##1) DO(n##2) DO(n##3) DO(n##4) DO(n##5) DO(n##6) DO(n##7) DO(n##8) DO(n##9)
#define HUNDRED(DO, n)                                                                                               \
	TEN(DO, n##0) TEN(DO, n##1) TEN(DO, n##2) TEN(DO, n##3) TEN(DO, n##4)                                        \
	TEN(DO, n##5) TEN(DO, n##6) TEN(DO, n##7) TEN(DO, n##8) TEN(DO, n##9)
#define DECLARE(n) uint64_t v##n = one;
#define ADD(n) sum += v##n * one;

static __attribute__((noinline)) int among_many_variables(uint64_t *page)
{
	uint64_t sum = 0;
	int good;

	HUNDRED(DECLARE, 1) HUNDRED(DECLARE, 2) HUNDRED(DECLARE, 3)
	good = all_atomics(page);
	HUNDRED(ADD, 1) HUNDRED(ADD, 2) HUNDRED(ADD, 3)
	return good && sum == 300;
}

static _Alignas(4096) uint64_t few[2 * 4096 / 8], many[2 * 4096 / 8];

int main(void)
{
	int good = among_few_variables(few) && among_many_variables(many);
	pid_t child;
	int status;

	few[0] = many[0] = 5;
	child = fork(); // which a part of the kernel cannot
	if (child == 0)
		_exit(__atomic_exchange_n(&few[0], 0, __ATOMIC_SEQ_CST) == 5 &&
		      __atomic_exchange_n(&many[0], 0, __ATOMIC_SEQ_CST) == 5 && among_few_variables(few) &&
		      among_many_variables(many));
	if (child > 0)
		good &= waitpid(child, &status, 0) == child && WIFEXITED(status) && WEXITSTATUS(status) == 1 &&
			few[0] == 5 && many[0] == 5;
	return report(good);
}
