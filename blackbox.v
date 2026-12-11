module bench

#include "@DIR/bench_blackbox.h"

fn C.bench_black_box_u64(x u64) u64
fn C.bench_black_box_i64(x i64) i64
fn C.bench_black_box_f64(x f64) f64
fn C.bench_black_box_ptr(p voidptr) voidptr
fn C.bench_black_box_bytes(p voidptr, len u64)
fn C.bench_clobber_memory()

// black_box_u64 prevents C compiler dead-code elimination of x while preserving its value.
pub fn black_box_u64(x u64) u64 {
	return C.bench_black_box_u64(x)
}

// black_box_i64 prevents C compiler dead-code elimination of x while preserving its value.
pub fn black_box_i64(x i64) i64 {
	return C.bench_black_box_i64(x)
}

// black_box_f64 prevents C compiler dead-code elimination of x while preserving its exact IEEE 754 bits.
pub fn black_box_f64(x f64) f64 {
	return C.bench_black_box_f64(x)
}

// black_box_ptr prevents C compiler dead-code elimination of p while preserving its address.
pub fn black_box_ptr(p voidptr) voidptr {
	return C.bench_black_box_ptr(p)
}

// black_box_bytes observes data as a compiler memory barrier without allocating.
pub fn black_box_bytes(data []u8) {
	if data.len == 0 {
		C.bench_black_box_bytes(unsafe { nil }, u64(0))
		return
	}
	C.bench_black_box_bytes(data.data, u64(data.len))
}

// clobber_memory inserts a full compiler memory barrier.
pub fn clobber_memory() {
	C.bench_clobber_memory()
}
