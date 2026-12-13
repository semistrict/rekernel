// SPDX-License-Identifier: MIT
// Copyright (C) 2026 rekernel contributors
// Freestanding compiler-rt integer builtins for standalone native-smp PIE links.

#include <stddef.h>
#include <stdint.h>

/* Initrd is supplied dynamically via kw_host_ops->initrd_ptr() (wasm_load_initrd) */
__attribute__((weak)) unsigned long __initramfs_size = 0;

typedef unsigned __int128 u128;
typedef __int128 i128;

u128 __udivmodti4(u128 n, u128 d, u128 *rem) {
	u128 q = 0, r = 0;
	if (d == 0) {
		if (rem) *rem = 0;
		return 0;
	}
	for (int i = 127; i >= 0; i--) {
		r = (r << 1) | ((n >> i) & 1);
		if (r >= d) {
			r -= d;
			q |= ((u128)1 << i);
		}
	}
	if (rem) *rem = r;
	return q;
}

u128 __udivti3(u128 a, u128 b) {
	return __udivmodti4(a, b, NULL);
}

u128 __umodti3(u128 a, u128 b) {
	u128 r = 0;
	__udivmodti4(a, b, &r);
	return r;
}

i128 __divti3(i128 a, i128 b) {
	int neg = (a < 0) ^ (b < 0);
	u128 ua = a < 0 ? (u128)(-(a + 1)) + 1 : (u128)a;
	u128 ub = b < 0 ? (u128)(-(b + 1)) + 1 : (u128)b;
	u128 q = __udivmodti4(ua, ub, NULL);
	return neg ? -(i128)q : (i128)q;
}

i128 __modti3(i128 a, i128 b) {
	int neg = a < 0;
	u128 ua = a < 0 ? (u128)(-(a + 1)) + 1 : (u128)a;
	u128 ub = b < 0 ? (u128)(-(b + 1)) + 1 : (u128)b;
	u128 r = 0;
	__udivmodti4(ua, ub, &r);
	return neg ? -(i128)r : (i128)r;
}

/* IEEE 754 binary128 (long double on aarch64) helpers backed by IEEE binary64.
 * Provides full printf/strtod/math support in freestanding PIE links without libgcc. */
#if defined(__aarch64__)
union f64_bits { double d; uint64_t u; };
union f128_bits { long double ld; struct { uint64_t lo, hi; } p; };

static double tf_to_f64(long double x) {
	union f128_bits in; in.ld = x;
	uint64_t sign = (in.p.hi >> 63) & 1ULL;
	int32_t exp = (int32_t)((in.p.hi >> 48) & 0x7fffULL);
	uint64_t frac = in.p.hi & ((1ULL << 48) - 1ULL);
	union f64_bits out;
	if (exp == 0x7fff) {
		out.u = (sign << 63) | (0x7ffULL << 52) | ((frac || in.p.lo) ? (1ULL << 51) : 0ULL);
		return out.d;
	}
	if (exp == 0) {
		out.u = sign << 63;
		return out.d;
	}
	int32_t e64 = exp - 16383 + 1023;
	if (e64 >= 0x7ff) {
		out.u = (sign << 63) | (0x7ffULL << 52);
		return out.d;
	}
	if (e64 <= 0) {
		out.u = sign << 63;
		return out.d;
	}
	uint64_t m64 = (frac << 4) | (in.p.lo >> 60);
	out.u = (sign << 63) | ((uint64_t)e64 << 52) | (m64 & ((1ULL << 52) - 1ULL));
	return out.d;
}

static long double f64_to_tf(double x) {
	union f64_bits in; in.d = x;
	uint64_t sign = (in.u >> 63) & 1ULL;
	int32_t exp = (int32_t)((in.u >> 52) & 0x7ffULL);
	uint64_t frac = in.u & ((1ULL << 52) - 1ULL);
	union f128_bits out;
	out.p.lo = 0;
	if (exp == 0x7ff) {
		out.p.hi = (sign << 63) | (0x7fffULL << 48) | (frac ? (1ULL << 47) : 0ULL);
		return out.ld;
	}
	if (exp == 0) {
		if (frac == 0) {
			out.p.hi = sign << 63;
			return out.ld;
		}
		int shift = __builtin_clzll(frac) - 11;
		int32_t e128 = 16383 - 1022 - shift;
		uint64_t norm = (frac << shift) & ((1ULL << 52) - 1ULL);
		out.p.hi = (sign << 63) | ((uint64_t)e128 << 48) | (norm >> 4);
		out.p.lo = norm << 60;
		return out.ld;
	}
	int32_t e128 = exp - 1023 + 16383;
	out.p.hi = (sign << 63) | ((uint64_t)e128 << 48) | (frac >> 4);
	out.p.lo = frac << 60;
	return out.ld;
}

__attribute__((weak)) long double __extenddftf2(double a) { return f64_to_tf(a); }
__attribute__((weak)) double __trunctfdf2(long double a) { return tf_to_f64(a); }
__attribute__((weak)) long double __extendsftf2(float a) { return f64_to_tf((double)a); }
__attribute__((weak)) float __trunctfsf2(long double a) { return (float)tf_to_f64(a); }
__attribute__((weak)) long double __floatsitf(int32_t a) { return f64_to_tf((double)a); }
__attribute__((weak)) long double __floatunsitf(uint32_t a) { return f64_to_tf((double)a); }
__attribute__((weak)) long double __floatditf(int64_t a) { return f64_to_tf((double)a); }
__attribute__((weak)) long double __floatunditf(uint64_t a) { return f64_to_tf((double)a); }
__attribute__((weak)) int32_t __fixtfsi(long double a) { return (int32_t)tf_to_f64(a); }
__attribute__((weak)) uint32_t __fixunstfsi(long double a) { return (uint32_t)tf_to_f64(a); }
__attribute__((weak)) int64_t __fixtfdi(long double a) { return (int64_t)tf_to_f64(a); }
__attribute__((weak)) uint64_t __fixunstfdi(long double a) { return (uint64_t)tf_to_f64(a); }
__attribute__((weak)) long double __addtf3(long double a, long double b) { return f64_to_tf(tf_to_f64(a) + tf_to_f64(b)); }
__attribute__((weak)) long double __subtf3(long double a, long double b) { return f64_to_tf(tf_to_f64(a) - tf_to_f64(b)); }
__attribute__((weak)) long double __multf3(long double a, long double b) { return f64_to_tf(tf_to_f64(a) * tf_to_f64(b)); }
__attribute__((weak)) long double __divtf3(long double a, long double b) { return f64_to_tf(tf_to_f64(a) / tf_to_f64(b)); }
__attribute__((weak)) int __unordtf2(long double a, long double b) { double da = tf_to_f64(a), db = tf_to_f64(b); return (da != da) || (db != db); }
__attribute__((weak)) int __eqtf2(long double a, long double b) { double da = tf_to_f64(a), db = tf_to_f64(b); return (da == db) ? 0 : 1; }
__attribute__((weak)) int __netf2(long double a, long double b) { double da = tf_to_f64(a), db = tf_to_f64(b); return (da != db) ? 1 : 0; }
__attribute__((weak)) int __lttf2(long double a, long double b) { double da = tf_to_f64(a), db = tf_to_f64(b); return (da < db) ? -1 : 1; }
__attribute__((weak)) int __letf2(long double a, long double b) { double da = tf_to_f64(a), db = tf_to_f64(b); return (da <= db) ? 0 : 1; }
__attribute__((weak)) int __gttf2(long double a, long double b) { double da = tf_to_f64(a), db = tf_to_f64(b); return (da > db) ? 1 : -1; }
__attribute__((weak)) int __getf2(long double a, long double b) { double da = tf_to_f64(a), db = tf_to_f64(b); return (da >= db) ? 0 : -1; }
#endif

/* Kernel/userland memory intrinsics if LLVM emits calls at -O2/-O3 */
__attribute__((weak))
void *memcpy(void *dst, const void *src, size_t n) {
	uint8_t *d = (uint8_t *)dst;
	const uint8_t *s = (const uint8_t *)src;
	while (n >= 8) {
		*(uint64_t *)d = *(const uint64_t *)s;
		d += 8; s += 8; n -= 8;
	}
	while (n--) *d++ = *s++;
	return dst;
}

__attribute__((weak))
void *memmove(void *dst, const void *src, size_t n) {
	uint8_t *d = (uint8_t *)dst;
	const uint8_t *s = (const uint8_t *)src;
	if (d < s) {
		while (n--) *d++ = *s++;
	} else if (d > s) {
		d += n; s += n;
		while (n--) *--d = *--s;
	}
	return dst;
}

__attribute__((weak))
void *memset(void *dst, int c, size_t n) {
	uint8_t *d = (uint8_t *)dst;
	uint8_t b = (uint8_t)c;
	uint64_t v = (uint64_t)b * 0x0101010101010101ULL;
	while (n >= 8) {
		*(uint64_t *)d = v;
		d += 8; n -= 8;
	}
	while (n--) *d++ = b;
	return dst;
}

__attribute__((weak))
int memcmp(const void *a, const void *b, size_t n) {
	const uint8_t *p = (const uint8_t *)a;
	const uint8_t *q = (const uint8_t *)b;
	while (n--) {
		if (*p != *q) return (int)*p - (int)*q;
		p++; q++;
	}
	return 0;
}

__attribute__((weak))
size_t strlen(const char *s) {
	size_t n = 0;
	while (s[n]) n++;
	return n;
}
