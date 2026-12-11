#ifndef BENCH_BLACKBOX_H
#define BENCH_BLACKBOX_H

#include <stddef.h>
#include <stdint.h>

#if (defined(__GNUC__) || defined(__clang__)) && !defined(__TINYC__)

static inline uint64_t bench_black_box_u64(uint64_t x) {
	__asm__ __volatile__("" : "+m"(x) : : "memory");
	return x;
}

static inline int64_t bench_black_box_i64(int64_t x) {
	__asm__ __volatile__("" : "+m"(x) : : "memory");
	return x;
}

static inline double bench_black_box_f64(double x) {
	__asm__ __volatile__("" : "+m"(x) : : "memory");
	return x;
}

static inline void *bench_black_box_ptr(void *p) {
	__asm__ __volatile__("" : "+m"(p) : : "memory");
	return p;
}

static inline void bench_black_box_bytes(const void *p, uint64_t len) {
	__asm__ __volatile__("" : : "r"(p), "r"(len) : "memory");
}

static inline void bench_clobber_memory(void) {
	__asm__ __volatile__("" : : : "memory");
}

#else

#if defined(_MSC_VER)
#include <intrin.h>
#endif

static volatile uint64_t bench_blackbox_sink = 0;

static inline void bench_clobber_memory(void) {
#if defined(_MSC_VER)
	_ReadWriteBarrier();
#else
	volatile uint64_t v = 0;
	(void)v;
#endif
}

static inline uint64_t bench_black_box_u64(uint64_t x) {
	volatile uint64_t v = x;
	bench_clobber_memory();
	return v;
}

static inline int64_t bench_black_box_i64(int64_t x) {
	volatile int64_t v = x;
	bench_clobber_memory();
	return v;
}

static inline double bench_black_box_f64(double x) {
	volatile double v = x;
	bench_clobber_memory();
	return v;
}

static inline void *bench_black_box_ptr(void *p) {
	void *volatile v = p;
	bench_clobber_memory();
	return v;
}

static inline void bench_black_box_bytes(const void *ptr, uint64_t len) {
	uint64_t acc = (uint64_t)(uintptr_t)ptr ^ len;
	if (ptr != NULL && len > 0) {
		const volatile unsigned char *bytes = (const volatile unsigned char *)ptr;
		acc ^= (uint64_t)bytes[0];
		acc ^= ((uint64_t)bytes[len - 1] << 8);
	}
	bench_blackbox_sink = bench_blackbox_sink ^ acc;
	bench_clobber_memory();
}

#endif

#endif
