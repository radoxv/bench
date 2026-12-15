// Module analysis provides descriptive statistics, exact quantile estimators,
// outlier classification, Student-t distribution functions, confidence intervals,
// Welch's t-test, Mann-Whitney U test, and policy-driven regression comparison.
module analysis

import base.errors
import math
import memory

pub const max_analysis_samples = 1_000_000
pub const max_bootstrap_resamples = 100_000
pub const max_bootstrap_work = u64(50_000_000)

// Local stable error codes for module bench.analysis (50200..50299).
pub const err_invalid_config = 50201
pub const err_uninitialized = 50202
pub const err_empty_samples = 50203
pub const err_insufficient_samples = 50204
pub const err_nan_or_inf = 50205
pub const err_non_positive_baseline = 50206
pub const err_invalid_quantile = 50207
pub const err_invalid_confidence = 50208
pub const err_limit_exceeded = 50209
pub const err_overflow = 50210
pub const err_buffer_too_small = 50211
pub const err_length_mismatch = 50212
pub const err_non_positive_sample = 50213
pub const err_invalid_p_value = 50214

fn validate_samples(samples []f64, min_len int) ! {
	if samples.len == 0 {
		return errors.new_literal(err_empty_samples, .invalid_input, 'samples must not be empty')
	}
	if samples.len > max_analysis_samples {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'samples exceed max_analysis_samples')
	}
	if samples.len < min_len {
		return errors.new_literal(err_insufficient_samples, .invalid_input, 'insufficient samples')
	}
	for x in samples {
		if !math.is_finite(x) {
			return errors.new_literal(err_nan_or_inf, .invalid_input, 'non-finite sample value')
		}
	}
}

fn alloc_f64_buf(n int) ![]f64 {
	if n < 0 || !memory.check_array_metadata_cap(n, u64(sizeof(f64))) {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'sample buffer exceeds capacity')
	}
	return []f64{len: n, cap: n}
}

fn alloc_int_buf(n int) ![]int {
	if n < 0 || !memory.check_array_metadata_cap(n, u64(sizeof(int))) {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'index buffer exceeds capacity')
	}
	return []int{len: n, cap: n}
}

fn sift_down_f64(mut a []f64, start int, end int) {
	mut root := start
	for {
		left := 2 * root + 1
		if left > end {
			break
		}
		mut swap_idx := root
		if a[swap_idx] < a[left] {
			swap_idx = left
		}
		right := left + 1
		if right <= end && a[swap_idx] < a[right] {
			swap_idx = right
		}
		if swap_idx == root {
			break
		}
		tmp := a[root]
		a[root] = a[swap_idx]
		a[swap_idx] = tmp
		root = swap_idx
	}
}

fn heapsort_f64(mut a []f64) {
	n := a.len
	if n <= 1 {
		return
	}
	mut start := (n - 2) / 2
	for start >= 0 {
		sift_down_f64(mut a, start, n - 1)
		if start == 0 {
			break
		}
		start--
	}
	mut end := n - 1
	for end > 0 {
		tmp := a[0]
		a[0] = a[end]
		a[end] = tmp
		end--
		sift_down_f64(mut a, 0, end)
	}
}
