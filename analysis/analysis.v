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

@[inline]
fn f64_total_less(a f64, b f64) bool {
	if a < b {
		return true
	}
	if a > b {
		return false
	}
	// Finite f64 values with a == b can differ only on signed zero: order -0.0 < +0.0.
	return a == 0.0 && math.f64_bits(a) > math.f64_bits(b)
}

fn sift_down_range_f64(mut a []f64, base int, start int, count int) {
	mut root := start
	for {
		left := 2 * root + 1
		if left >= count {
			break
		}
		mut swap_idx := root
		if f64_total_less(a[base + swap_idx], a[base + left]) {
			swap_idx = left
		}
		right := left + 1
		if right < count && f64_total_less(a[base + swap_idx], a[base + right]) {
			swap_idx = right
		}
		if swap_idx == root {
			break
		}
		tmp := a[base + root]
		a[base + root] = a[base + swap_idx]
		a[base + swap_idx] = tmp
		root = swap_idx
	}
}

fn heapsort_range_f64(mut a []f64, lo int, hi int) {
	count := hi - lo + 1
	if count <= 1 {
		return
	}
	mut start := (count - 2) / 2
	for start >= 0 {
		sift_down_range_f64(mut a, lo, start, count)
		if start == 0 {
			break
		}
		start--
	}
	mut end := count - 1
	for end > 0 {
		tmp := a[lo]
		a[lo] = a[lo + end]
		a[lo + end] = tmp
		sift_down_range_f64(mut a, lo, 0, end)
		end--
	}
}

fn insertion_sort_range_f64(mut a []f64, lo int, hi int) {
	for i := lo + 1; i <= hi; i++ {
		key := a[i]
		mut j := i - 1
		if key != 0.0 {
			for j >= lo && a[j] > key {
				a[j + 1] = a[j]
				j--
			}
		} else {
			key_bits := math.f64_bits(key)
			for j >= lo && (a[j] > 0.0 || (a[j] == 0.0 && math.f64_bits(a[j]) < key_bits)) {
				a[j + 1] = a[j]
				j--
			}
		}
		a[j + 1] = key
	}
}

@[inline]
fn median3_f64_idx(a []f64, i int, j int, k int) int {
	ai := a[i]
	aj := a[j]
	ak := a[k]
	if f64_total_less(ai, aj) {
		if f64_total_less(aj, ak) {
			return j
		}
		return if f64_total_less(ai, ak) { k } else { i }
	}
	if f64_total_less(ai, ak) {
		return i
	}
	return if f64_total_less(aj, ak) { k } else { j }
}

@[inline]
fn choose_pivot_f64_idx(a []f64, lo int, hi int) int {
	len := hi - lo + 1
	mid := lo + (hi - lo) / 2
	if len <= 64 {
		q := len / 4
		return median3_f64_idx(a, lo + q, mid, hi - q)
	}
	s := len / 8
	m1 := median3_f64_idx(a, lo, lo + s, lo + 2 * s)
	m2 := median3_f64_idx(a, mid - s, mid, mid + s)
	m3 := median3_f64_idx(a, hi - 2 * s, hi - s, hi)
	return median3_f64_idx(a, m1, m2, m3)
}

// Bentley-McIlroy 3-way partition in IEEE 754 totalOrder (-0.0 < +0.0).
// Returns (lt, gt) with a[lo..lt-1] < pivot, a[lt..gt] == pivot, a[gt+1..hi] > pivot.
fn partition_3way_f64(mut a []f64, lo int, hi int) (int, int) {
	pidx := choose_pivot_f64_idx(a, lo, hi)
	pivot := a[pidx]
	a[pidx] = a[lo]
	a[lo] = pivot

	mut p := lo + 1
	mut q := hi
	mut i := lo + 1
	mut j := hi

	if pivot != 0.0 {
		for p <= hi && a[p] == pivot {
			p++
		}
		i = p
		for q >= i && a[q] == pivot {
			q--
		}
		j = q
		for i <= j {
			for i <= j && a[i] < pivot {
				i++
			}
			for j >= i && a[j] > pivot {
				j--
			}
			if i >= j {
				if i == j && a[i] == pivot {
					if p != i {
						tmp := a[p]
						a[p] = a[i]
						a[i] = tmp
					}
					p++
					i++
				}
				break
			}
			tmp := a[i]
			a[i] = a[j]
			a[j] = tmp
			if a[i] == pivot {
				if p != i {
					t2 := a[p]
					a[p] = a[i]
					a[i] = t2
				}
				p++
			}
			if a[j] == pivot {
				if q != j {
					t2 := a[q]
					a[q] = a[j]
					a[j] = t2
				}
				q--
			}
			i++
			j--
		}
	} else {
		pbits := math.f64_bits(pivot)
		for p <= hi && a[p] == 0.0 && math.f64_bits(a[p]) == pbits {
			p++
		}
		i = p
		for q >= i && a[q] == 0.0 && math.f64_bits(a[q]) == pbits {
			q--
		}
		j = q
		for i <= j {
			for i <= j && (a[i] < 0.0 || (a[i] == 0.0 && math.f64_bits(a[i]) > pbits)) {
				i++
			}
			for j >= i && (a[j] > 0.0 || (a[j] == 0.0 && math.f64_bits(a[j]) < pbits)) {
				j--
			}
			if i >= j {
				if i == j && a[i] == 0.0 && math.f64_bits(a[i]) == pbits {
					if p != i {
						tmp := a[p]
						a[p] = a[i]
						a[i] = tmp
					}
					p++
					i++
				}
				break
			}
			tmp := a[i]
			a[i] = a[j]
			a[j] = tmp
			if a[i] == 0.0 && math.f64_bits(a[i]) == pbits {
				if p != i {
					t2 := a[p]
					a[p] = a[i]
					a[i] = t2
				}
				p++
			}
			if a[j] == 0.0 && math.f64_bits(a[j]) == pbits {
				if q != j {
					t2 := a[q]
					a[q] = a[j]
					a[j] = t2
				}
				q--
			}
			i++
			j--
		}
	}

	eq_left := p - lo
	less_cnt := i - p
	ml := if eq_left < less_cnt { eq_left } else { less_cnt }
	for t := 0; t < ml; t++ {
		tmp := a[lo + t]
		a[lo + t] = a[i - ml + t]
		a[i - ml + t] = tmp
	}
	lt := lo + less_cnt

	eq_right := hi - q
	greater_cnt := q - i + 1
	mr := if eq_right < greater_cnt { eq_right } else { greater_cnt }
	for t := 0; t < mr; t++ {
		tmp := a[i + t]
		a[i + t] = a[hi - mr + 1 + t]
		a[hi - mr + 1 + t] = tmp
	}
	gt := hi - greater_cnt
	return lt, gt
}

fn floor_log2(n int) int {
	mut v := n
	mut lg := 0
	for v > 1 {
		v >>= 1
		lg++
	}
	return lg
}

const small_sort_cutoff = 24

fn introsort_f64_rec(mut a []f64, lo int, hi int, depth_limit int) {
	mut l := lo
	mut h := hi
	mut d := depth_limit
	for h - l + 1 > small_sort_cutoff {
		if d <= 0 {
			heapsort_range_f64(mut a, l, h)
			return
		}
		d--
		lt, gt := partition_3way_f64(mut a, l, h)
		left_len := lt - l
		right_len := h - gt
		if left_len < right_len {
			if left_len > 1 {
				introsort_f64_rec(mut a, l, lt - 1, d)
			}
			l = gt + 1
		} else {
			if right_len > 1 {
				introsort_f64_rec(mut a, gt + 1, h, d)
			}
			h = lt - 1
		}
	}
	if h > l {
		insertion_sort_range_f64(mut a, l, h)
	}
}

fn introsort_f64(mut a []f64) {
	if a.len <= 1 {
		return
	}
	if a.len <= small_sort_cutoff {
		insertion_sort_range_f64(mut a, 0, a.len - 1)
		return
	}
	introsort_f64_rec(mut a, 0, a.len - 1, 2 * floor_log2(a.len) + 2)
}

// Zero-allocation iterative introselect for 1 rank (r0 == r1) or adjacent pair (r1 == r0 + 1).
fn select_adjacent_pair_inplace(mut a []f64, r0 int, r1 int) {
	n := a.len
	if n <= 1 {
		return
	}
	if n <= small_sort_cutoff {
		insertion_sort_range_f64(mut a, 0, n - 1)
		return
	}
	mut l := 0
	mut h := n - 1
	mut d := 2 * floor_log2(n) + 2
	mut r1_done := r0 == r1
	for {
		if h - l + 1 <= small_sort_cutoff {
			insertion_sort_range_f64(mut a, l, h)
			return
		}
		if d <= 0 {
			heapsort_range_f64(mut a, l, h)
			return
		}
		d--
		lt, gt := partition_3way_f64(mut a, l, h)
		if r0 < lt {
			if !r1_done && r1 == lt {
				r1_done = true
			}
			h = lt - 1
		} else if r0 > gt {
			l = gt + 1
		} else {
			if r1_done || r1 <= gt {
				return
			}
			// r1 == gt + 1 <= h; totalOrder minimum of a[gt+1..h] is exact rank r1.
			mut min_idx := gt + 1
			for k := gt + 2; k <= h; k++ {
				if f64_total_less(a[k], a[min_idx]) {
					min_idx = k
				}
			}
			if min_idx != r1 {
				tmp := a[r1]
				a[r1] = a[min_idx]
				a[min_idx] = tmp
			}
			return
		}
	}
}

fn sift_down_int(mut a []int, start int, count int) {
	mut root := start
	for {
		left := 2 * root + 1
		if left >= count {
			break
		}
		mut swap_idx := root
		if a[swap_idx] < a[left] {
			swap_idx = left
		}
		right := left + 1
		if right < count && a[swap_idx] < a[right] {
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

fn heapsort_int(mut a []int, count int) {
	if count <= 1 {
		return
	}
	mut start := (count - 2) / 2
	for start >= 0 {
		sift_down_int(mut a, start, count)
		if start == 0 {
			break
		}
		start--
	}
	mut end := count - 1
	for end > 0 {
		tmp := a[0]
		a[0] = a[end]
		a[end] = tmp
		sift_down_int(mut a, 0, end)
		end--
	}
}

fn lower_bound_int(ranks []int, lo int, hi int, target int) int {
	mut l := lo
	mut r := hi + 1
	for l < r {
		m := l + (r - l) / 2
		if ranks[m] < target {
			l = m + 1
		} else {
			r = m
		}
	}
	return l
}

fn upper_bound_int(ranks []int, lo int, hi int, target int) int {
	mut l := lo
	mut r := hi + 1
	for l < r {
		m := l + (r - l) / 2
		if ranks[m] <= target {
			l = m + 1
		} else {
			r = m
		}
	}
	return l
}

// Recursive multi-quantile introselect: partitions only subranges containing requested
// strictly-increasing target ranks (O(N log K) expected, O(N log N) worst-case via heapsort fallback).
fn multi_select_f64_rec(mut a []f64, lo int, hi int, ranks []int, r_lo int, r_hi int, depth_limit int) {
	mut l := lo
	mut h := hi
	mut rl := r_lo
	mut rh := r_hi
	mut d := depth_limit
	for rl <= rh {
		if h <= l {
			return
		}
		if h - l + 1 <= small_sort_cutoff {
			insertion_sort_range_f64(mut a, l, h)
			return
		}
		if d <= 0 {
			heapsort_range_f64(mut a, l, h)
			return
		}
		d--
		lt, gt := partition_3way_f64(mut a, l, h)

		if rl == rh {
			target := ranks[rl]
			if target < lt {
				h = lt - 1
			} else if target > gt {
				l = gt + 1
			} else {
				return
			}
			continue
		}

		left_end := lower_bound_int(ranks, rl, rh, lt)
		right_start := upper_bound_int(ranks, left_end, rh, gt)

		has_left := left_end > rl
		has_right := right_start <= rh
		if !has_left && !has_right {
			return
		}
		if has_left && !has_right {
			h = lt - 1
			rh = left_end - 1
		} else if !has_left && has_right {
			l = gt + 1
			rl = right_start
		} else {
			if (lt - l) < (h - gt) {
				multi_select_f64_rec(mut a, l, lt - 1, ranks, rl, left_end - 1, d)
				l = gt + 1
				rl = right_start
			} else {
				multi_select_f64_rec(mut a, gt + 1, h, ranks, right_start, rh, d)
				h = lt - 1
				rh = left_end - 1
			}
		}
	}
}

fn select_ranks_inplace(mut a []f64, mut ranks []int, count int) {
	n := a.len
	if n <= 1 || count <= 0 {
		return
	}
	if n <= small_sort_cutoff {
		insertion_sort_range_f64(mut a, 0, n - 1)
		return
	}
	if count <= 32 {
		for i := 1; i < count; i++ {
			key := ranks[i]
			mut j := i - 1
			for j >= 0 && ranks[j] > key {
				ranks[j + 1] = ranks[j]
				j--
			}
			ranks[j + 1] = key
		}
	} else {
		heapsort_int(mut ranks, count)
	}
	mut uniq := 0
	for i := 0; i < count; i++ {
		if uniq == 0 || ranks[i] != ranks[uniq - 1] {
			ranks[uniq] = ranks[i]
			uniq++
		}
	}
	if uniq * 4 >= n {
		introsort_f64(mut a)
		return
	}
	multi_select_f64_rec(mut a, 0, n - 1, ranks, 0, uniq - 1, 2 * floor_log2(n) + 2)
}

fn f64_slices_overlap(a []f64, a_len int, b []f64, b_len int) bool {
	if a_len <= 0 || b_len <= 0 {
		return false
	}
	a_start := u64(uint(a.data))
	b_start := u64(uint(b.data))
	a_bytes := u64(a_len) * u64(sizeof(f64))
	b_bytes := u64(b_len) * u64(sizeof(f64))
	if a_start < b_start {
		return b_start - a_start < a_bytes
	}
	return a_start - b_start < b_bytes
}
