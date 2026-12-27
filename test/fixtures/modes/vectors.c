// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// Every instruction that loads or stores vectors, or lanes of them.
#include <wasm_simd128.h>

#include "accesses.h"

/** The value, of which the compiler does not know that, nor what is in memory by now: it cannot join accesses. */
#define HIDDEN(value)                                                                                                \
	({                                                                                                           \
		__typeof__(value) hidden = (value);                                                                  \
		__asm__ volatile("" : "+r"(hidden) : : "memory");                                                    \
		hidden;                                                                                              \
	})

/** The number that `size` bytes are, read one by one. */
static uint64_t number(const volatile uint8_t *bytes, int size)
{
	uint64_t n = 0;

	while (size--)
		n = n << 8 | bytes[size];
	return n;
}

/**
 * Whether the vector's lanes of `width` bytes are the first `count` numbers of `size` bytes at `p`, and then zeros.
 * `step` is how far they are apart, and `sign` which bit of each is their sign, if any.
 */
static __attribute__((noinline)) int has(v128_t vector, const uint8_t *p, int width, int size, int step, int count,
					 uint64_t sign)
{
	uint8_t lanes[16];

	wasm_v128_store(lanes, vector);
	for (int lane = 0; lane < 16 / width; lane++) {
		uint64_t n = lane < count ? number(p + lane * step, size) : 0;

		n = (n ^ sign) - sign;
		if (width < 8)
			n &= ((uint64_t)1 << 8 * width) - 1;
		if (number(lanes + lane * width, width) != (lane < count ? n : 0))
			return 0;
	}
	return 1;
}

#define LANES_2(DO, size) DO(size, 0) DO(size, 1)
#define LANES_4(DO, size) LANES_2(DO, size) DO(size, 2) DO(size, 3)
#define LANES_8(DO, size) LANES_4(DO, size) DO(size, 4) DO(size, 5) DO(size, 6) DO(size, 7)
#define LANES_16(DO, size)                                                                                           \
	LANES_8(DO, size) DO(size, 8) DO(size, 9) DO(size, 10) DO(size, 11) DO(size, 12) DO(size, 13) DO(size, 14)   \
	DO(size, 15)
#define LOAD(size, lane) vector = wasm_v128_load##size##_lane(HIDDEN(p + lane * size / 8), vector, lane);
#define STORE(size, lane) wasm_v128_store##size##_lane(HIDDEN(p + lane * size / 8), vector, lane);

/** Loads each lane from where it is in memory, and stores each of them there. */
#define EACH_LANE(size, LANES)                                                                                       \
	vector = zero;                                                                                               \
	LANES(LOAD, size)                                                                                            \
	vector = HIDDEN(vector);                                                                                     \
	good &= has(vector, p, 1, 1, 1, 16, 0);                                                                      \
	wasm_v128_store(HIDDEN(p), zero);                                                                            \
	LANES(STORE, size)                                                                                           \
	good &= has(vector, p, 1, 1, 1, 16, 0) && p[0] == 0x93;

INLINE int vectors_at(uint8_t *p)
{
	const v128_t zero = wasm_i64x2_const(0, 0);
	v128_t vector = wasm_i64x2_mul(wasm_i64x2_const(0x7142f3a4157687e8, 0x0a9b2cbd4edf6193), wasm_i64x2_splat(one));
	int good = 1;

	wasm_v128_store(HIDDEN(p), wasm_i64x2_shuffle(vector, vector, 1, 0));
	good &= p[0] == 0x93 && p[15] == 0x71;
	good &= has(wasm_v128_load(HIDDEN(p)), p, 1, 1, 1, 16, 0);
	good &= has(wasm_i16x8_load8x8(HIDDEN(p)), p, 2, 1, 1, 8, 0x80);
	good &= has(wasm_u16x8_load8x8(HIDDEN(p)), p, 2, 1, 1, 8, 0);
	good &= has(wasm_i32x4_load16x4(HIDDEN(p)), p, 4, 2, 2, 4, 0x8000);
	good &= has(wasm_u32x4_load16x4(HIDDEN(p)), p, 4, 2, 2, 4, 0);
	good &= has(wasm_i64x2_load32x2(HIDDEN(p)), p, 8, 4, 4, 2, 0x80000000);
	good &= has(wasm_u64x2_load32x2(HIDDEN(p)), p, 8, 4, 4, 2, 0);
	good &= has(wasm_v128_load8_splat(HIDDEN(p)), p, 1, 1, 0, 16, 0);
	good &= has(wasm_v128_load16_splat(HIDDEN(p)), p, 2, 2, 0, 8, 0);
	good &= has(wasm_v128_load32_splat(HIDDEN(p)), p, 4, 4, 0, 4, 0);
	good &= has(wasm_v128_load64_splat(HIDDEN(p)), p, 8, 8, 0, 2, 0);
	good &= has(wasm_v128_load32_zero(HIDDEN(p)), p, 4, 4, 0, 1, 0);
	good &= has(wasm_v128_load64_zero(HIDDEN(p)), p, 8, 8, 0, 1, 0);
	EACH_LANE(8, LANES_16)
	EACH_LANE(16, LANES_8)
	EACH_LANE(32, LANES_4)
	EACH_LANE(64, LANES_2)
	wasm_v128_store(HIDDEN(p), zero);
	return good;
}

/** At the beginning of a page, and where all but the first byte are in the next one. */
INLINE int accesses(uint8_t *pages)
{
	return vectors_at(pages) & vectors_at(pages + 4095);
}

INLINE void clear(uint8_t *page)
{
	wasm_v128_store(page, wasm_i64x2_const(0, 0));
}
