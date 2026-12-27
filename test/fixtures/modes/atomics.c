// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// Atomic instructions of every width.
#include "accesses.h"

#define SAW(value, type, expression, right) (wrong |= ((value)(expression) * (value)one) ^ (type)(right))

/**
 * Whether each does to a `type` what it should, and says what that was. There are instructions for the narrow ones
 * that take and leave 32 bits, and others for 64 bits: `value` is which.
 */
#define DEFINE_ATOMICS(name, type, value)                                                                            \
	INLINE int name(type *p)                                                                                     \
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
INLINE int accesses(uint8_t *pages)
{
	uint8_t *end = pages + 2 * 4096;

	return atomics_of_8(pages) & atomics_of_8(end - 1) &
	       atomics_of_16((uint16_t *)pages) & atomics_of_16((uint16_t *)end - 1) &
	       atomics_of_32((uint32_t *)pages) & atomics_of_32((uint32_t *)end - 1) &
	       atomics_of_64((uint64_t *)pages) & atomics_of_64((uint64_t *)end - 1) &
	       atomics_of_8_in_64(pages) & atomics_of_8_in_64(end - 1) &
	       atomics_of_16_in_64((uint16_t *)pages) & atomics_of_16_in_64((uint16_t *)end - 1) &
	       atomics_of_32_in_64((uint32_t *)pages) & atomics_of_32_in_64((uint32_t *)end - 1);
}

INLINE void clear(uint8_t *page)
{
	__atomic_exchange_n((uint64_t *)page, 0, __ATOMIC_SEQ_CST);
}
