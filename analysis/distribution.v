module analysis

import base.errors
import math

pub enum QuantileMethod {
	unset
	nearest_rank
	linear_r7
}

pub enum OutlierPolicy {
	unset
	none
	tukey_iqr
	modified_z_mad
}

pub enum OutlierSeverity {
	unclassified
	normal
	low_mild
	low_severe
	high_mild
	high_severe
}

pub struct SummaryConfig {
pub:
	quantile_method QuantileMethod
	outlier_policy  OutlierPolicy
	trim_fraction   f64
}

pub struct DistributionSummary {
pub:
	count                int
	min                  f64
	max                  f64
	mean                 f64
	has_dispersion       bool
	variance             f64
	std_dev              f64
	std_err              f64
	trimmed_mean         f64
	trim_fraction        f64
	p05                  f64
	p25                  f64
	p50                  f64
	p75                  f64
	p90                  f64
	p95                  f64
	p99                  f64
	p999                 f64
	iqr                  f64
	mad                  f64
	cv                   f64
	cv_valid             bool
	low_mild_outliers    int
	low_severe_outliers  int
	high_mild_outliers   int
	high_severe_outliers int
	total_outliers       int
	quantile_method      QuantileMethod
	outlier_policy       OutlierPolicy
	valid                bool
}

fn validate_summary_config(cfg SummaryConfig) ! {
	if cfg.quantile_method == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'unset quantile method')
	}
	if cfg.outlier_policy == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'unset outlier policy')
	}
	if !math.is_finite(cfg.trim_fraction) || cfg.trim_fraction < 0.0 || cfg.trim_fraction >= 0.5 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'trim_fraction must be in [0.0, 0.5)')
	}
}

fn quantile_rank_bounds(n int, q f64, method QuantileMethod) (int, int) {
	if n <= 1 {
		return 0, 0
	}
	if method == .nearest_rank {
		if q == 0.0 {
			return 0, 0
		}
		if q == 1.0 {
			return n - 1, n - 1
		}
		mut idx := int(math.ceil(q * f64(n))) - 1
		if idx < 0 {
			idx = 0
		}
		if idx >= n {
			idx = n - 1
		}
		return idx, idx
	}
	h := f64(n - 1) * q
	mut lo := int(math.floor(h))
	mut hi := int(math.ceil(h))
	if lo < 0 {
		lo = 0
	}
	if lo >= n {
		lo = n - 1
	}
	if hi < 0 {
		hi = 0
	}
	if hi >= n {
		hi = n - 1
	}
	return lo, hi
}

fn quantile_sorted_unchecked(sorted []f64, q f64, method QuantileMethod) f64 {
	n := sorted.len
	if n == 1 {
		return sorted[0]
	}
	lo, hi := quantile_rank_bounds(n, q, method)
	if lo == hi {
		return sorted[lo]
	}
	h := f64(n - 1) * q
	frac := h - f64(lo)
	diff := sorted[hi] - sorted[lo]
	if math.is_finite(diff) {
		return sorted[lo] + frac * diff
	}
	return sorted[lo] * (1.0 - frac) + sorted[hi] * frac
}

fn select_single_quantile_inplace(mut work []f64, q f64, method QuantileMethod) f64 {
	n := work.len
	if n == 1 {
		return work[0]
	}
	lo, hi := quantile_rank_bounds(n, q, method)
	select_adjacent_pair_inplace(mut work, lo, hi)
	return quantile_sorted_unchecked(work, q, method)
}

fn select_two_quantiles_inplace(mut work []f64, q0 f64, q1 f64, method QuantileMethod) !(f64, f64) {
	n := work.len
	if n <= 1 {
		return work[0], work[0]
	}
	if n <= small_sort_cutoff {
		insertion_sort_range_f64(mut work, 0, n - 1)
	} else {
		mut ranks := alloc_int_buf(4)!
		defer {
			unsafe { ranks.free() }
		}
		l0, h0 := quantile_rank_bounds(n, q0, method)
		l1, h1 := quantile_rank_bounds(n, q1, method)
		mut cnt := 0
		ranks[cnt] = l0
		cnt++
		if h0 != l0 {
			ranks[cnt] = h0
			cnt++
		}
		ranks[cnt] = l1
		cnt++
		if h1 != l1 {
			ranks[cnt] = h1
			cnt++
		}
		select_ranks_inplace(mut work, mut ranks, cnt)
	}
	return quantile_sorted_unchecked(work, q0, method), quantile_sorted_unchecked(work,
		q1, method)
}

fn select_three_quantiles_inplace(mut work []f64, q0 f64, q1 f64, q2 f64, method QuantileMethod) !(f64, f64, f64) {
	n := work.len
	if n <= 1 {
		return work[0], work[0], work[0]
	}
	if n <= small_sort_cutoff {
		insertion_sort_range_f64(mut work, 0, n - 1)
	} else {
		mut ranks := alloc_int_buf(6)!
		defer {
			unsafe { ranks.free() }
		}
		l0, h0 := quantile_rank_bounds(n, q0, method)
		l1, h1 := quantile_rank_bounds(n, q1, method)
		l2, h2 := quantile_rank_bounds(n, q2, method)
		mut cnt := 0
		ranks[cnt] = l0
		cnt++
		if h0 != l0 {
			ranks[cnt] = h0
			cnt++
		}
		ranks[cnt] = l1
		cnt++
		if h1 != l1 {
			ranks[cnt] = h1
			cnt++
		}
		ranks[cnt] = l2
		cnt++
		if h2 != l2 {
			ranks[cnt] = h2
			cnt++
		}
		select_ranks_inplace(mut work, mut ranks, cnt)
	}
	return quantile_sorted_unchecked(work, q0, method), quantile_sorted_unchecked(work,
		q1, method), quantile_sorted_unchecked(work, q2, method)
}

fn select_four_quantiles_inplace(mut work []f64, q0 f64, q1 f64, q2 f64, q3 f64, method QuantileMethod) !(f64, f64, f64, f64) {
	n := work.len
	if n <= 1 {
		return work[0], work[0], work[0], work[0]
	}
	if n <= small_sort_cutoff {
		insertion_sort_range_f64(mut work, 0, n - 1)
	} else {
		mut ranks := alloc_int_buf(8)!
		defer {
			unsafe { ranks.free() }
		}
		l0, h0 := quantile_rank_bounds(n, q0, method)
		l1, h1 := quantile_rank_bounds(n, q1, method)
		l2, h2 := quantile_rank_bounds(n, q2, method)
		l3, h3 := quantile_rank_bounds(n, q3, method)
		mut cnt := 0
		ranks[cnt] = l0
		cnt++
		if h0 != l0 {
			ranks[cnt] = h0
			cnt++
		}
		ranks[cnt] = l1
		cnt++
		if h1 != l1 {
			ranks[cnt] = h1
			cnt++
		}
		ranks[cnt] = l2
		cnt++
		if h2 != l2 {
			ranks[cnt] = h2
			cnt++
		}
		ranks[cnt] = l3
		cnt++
		if h3 != l3 {
			ranks[cnt] = h3
			cnt++
		}
		select_ranks_inplace(mut work, mut ranks, cnt)
	}
	return quantile_sorted_unchecked(work, q0, method), quantile_sorted_unchecked(work,
		q1, method), quantile_sorted_unchecked(work, q2, method), quantile_sorted_unchecked(work,
		q3, method)
}

// quantile_sorted computes the q-quantile (0.0 <= q <= 1.0) of an already-sorted finite slice
// ordered under IEEE 754 totalOrder on signed zeros (-0.0 < +0.0).
pub fn quantile_sorted(sorted []f64, q f64, method QuantileMethod) !f64 {
	if method == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'unset quantile method')
	}
	if !math.is_finite(q) || q < 0.0 || q > 1.0 {
		return errors.new_literal(err_invalid_quantile, .invalid_input, 'quantile must be in [0.0, 1.0]')
	}
	validate_samples(sorted, 1)!
	for i := 1; i < sorted.len; i++ {
		if f64_total_less(sorted[i], sorted[i - 1]) {
			return errors.new_literal(err_invalid_config, .invalid_input, 'sorted input must be non-decreasing')
		}
	}
	return quantile_sorted_unchecked(sorted, q, method)
}

// quantiles_into computes the requested quantiles qs (each finite in [0.0, 1.0]) of unsorted
// finite samples into dst[0..qs.len] without mutating samples or qs, using recursive
// multi-quantile introselect (O(N log(1 + min(K, N)) + K) expected under random inputs,
// O(N log(1 + N) + K) worst-case via heapsort depth-limit fallback) with IEEE 754
// totalOrder on signed zeros (-0.0 < +0.0). Validates all preconditions and whole-slice
// non-overlap of dst before mutating dst.
pub fn quantiles_into(samples []f64, qs []f64, method QuantileMethod, mut dst []f64) !int {
	if method == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'unset quantile method')
	}
	validate_samples(samples, 1)!
	if qs.len == 0 {
		return errors.new_literal(err_invalid_quantile, .invalid_input, 'quantiles must not be empty')
	}
	if qs.len > max_analysis_samples {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'quantiles exceed max_analysis_samples')
	}
	for q in qs {
		if !math.is_finite(q) || q < 0.0 || q > 1.0 {
			return errors.new_literal(err_invalid_quantile, .invalid_input, 'quantile must be in [0.0, 1.0]')
		}
	}
	if dst.len < qs.len {
		return errors.new_literal(err_buffer_too_small, .invalid_input, 'destination buffer smaller than quantiles')
	}
	if f64_slices_overlap(samples, samples.len, dst, dst.len)
		|| f64_slices_overlap(qs, qs.len, dst, dst.len) {
		return errors.new_literal(err_invalid_config, .invalid_input, 'destination buffer must not overlap samples or quantiles')
	}

	n := samples.len
	if n == 1 {
		v := samples[0]
		for i := 0; i < qs.len; i++ {
			dst[i] = v
		}
		return qs.len
	}

	mut work := alloc_f64_buf(n)!
	defer {
		unsafe { work.free() }
	}
	for i := 0; i < n; i++ {
		work[i] = samples[i]
	}

	if qs.len == 1 {
		dst[0] = select_single_quantile_inplace(mut work, qs[0], method)
		return 1
	}

	max_ranks := if method == .nearest_rank { qs.len } else { qs.len * 2 }
	if n <= small_sort_cutoff || max_ranks * 4 >= n {
		introsort_f64(mut work)
	} else {
		mut ranks := alloc_int_buf(max_ranks)!
		defer {
			unsafe { ranks.free() }
		}
		mut cnt := 0
		for q in qs {
			lo, hi := quantile_rank_bounds(n, q, method)
			ranks[cnt] = lo
			cnt++
			if hi != lo {
				ranks[cnt] = hi
				cnt++
			}
		}
		select_ranks_inplace(mut work, mut ranks, cnt)
	}

	for i := 0; i < qs.len; i++ {
		dst[i] = quantile_sorted_unchecked(work, qs[i], method)
	}
	return qs.len
}

fn classify_sample_outlier(x f64, policy OutlierPolicy, q1 f64, q3 f64, iqr f64, med f64, mad f64) OutlierSeverity {
	match policy {
		.none {
			return .normal
		}
		.tukey_iqr {
			if iqr == 0.0 {
				if x < q1 {
					return .low_severe
				}
				if x > q1 {
					return .high_severe
				}
				return .normal
			}
			low_mild := q1 - 1.5 * iqr
			low_sev := q1 - 3.0 * iqr
			high_mild := q3 + 1.5 * iqr
			high_sev := q3 + 3.0 * iqr
			if x < low_sev {
				return .low_severe
			}
			if x < low_mild {
				return .low_mild
			}
			if x > high_sev {
				return .high_severe
			}
			if x > high_mild {
				return .high_mild
			}
			return .normal
		}
		.modified_z_mad {
			if mad == 0.0 {
				if x < med {
					return .low_severe
				}
				if x > med {
					return .high_severe
				}
				return .normal
			}
			z := 0.6745 * math.abs(x - med) / mad
			if z >= 5.0 {
				return if x < med {
					OutlierSeverity.low_severe
				} else {
					OutlierSeverity.high_severe
				}
			}
			if z >= 3.5 {
				return if x < med { OutlierSeverity.low_mild } else { OutlierSeverity.high_mild }
			}
			return .normal
		}
		.unset {
			return .unclassified
		}
	}
}

fn compute_mad_from_samples(samples []f64, med f64, method QuantileMethod) !f64 {
	mut devs := alloc_f64_buf(samples.len)!
	defer {
		unsafe { devs.free() }
	}
	for i := 0; i < samples.len; i++ {
		d := math.abs(samples[i] - med)
		if !math.is_finite(d) {
			return errors.new_literal(err_overflow, .invalid_input, 'mad deviation overflow')
		}
		devs[i] = d
	}
	return select_single_quantile_inplace(mut devs, 0.5, method)
}

fn scan_bounds(samples []f64) (f64, f64, f64) {
	mut min_v := samples[0]
	mut max_v := samples[0]
	mut max_abs := math.abs(samples[0])
	for i := 1; i < samples.len; i++ {
		x := samples[i]
		if f64_total_less(x, min_v) {
			min_v = x
		}
		if f64_total_less(max_v, x) {
			max_v = x
		}
		ax := math.abs(x)
		if ax > max_abs {
			max_abs = ax
		}
	}
	return min_v, max_v, max_abs
}

fn choose_scale_exp(max_abs f64) int {
	if max_abs > 1e290 {
		return -100
	}
	if max_abs > 0.0 && max_abs < 1e-290 {
		return 100
	}
	return 0
}

fn choose_pair_scale_exp(max_abs_a f64, max_abs_b f64) int {
	hi := math.max(max_abs_a, max_abs_b)
	lo := math.min(max_abs_a, max_abs_b)
	if hi > 1e290 {
		return -100
	}
	if lo > 0.0 && lo < 1e-290 && hi < 1e250 {
		return 100
	}
	if hi > 0.0 && hi < 1e-290 {
		return 100
	}
	return 0
}

// ExactSum implements Shewchuk's adaptive non-overlapping floating-point expansion
// (the same exact summation algorithm as Python's math.fsum) on a fixed stack buffer
// (0 heap allocs), guaranteeing 0.5-ULP exactness and permutation invariance across
// arbitrary magnitude spans such as [1e36, 1e16, 1, -1e16, -1e36].
struct ExactSum {
mut:
	partials [128]f64
	len      int
}

fn (mut es ExactSum) add(x_in f64) {
	mut x := x_in
	if x == 0.0 {
		return
	}
	mut i := 0
	for j := 0; j < es.len; j++ {
		mut y := es.partials[j]
		if math.abs(x) < math.abs(y) {
			tmp := x
			x = y
			y = tmp
		}
		hi := x + y
		lo := y - (hi - x)
		if lo != 0.0 {
			es.partials[i] = lo
			i++
		}
		x = hi
	}
	if i < 128 {
		es.partials[i] = x
		i++
	} else {
		es.partials[127] += x
	}
	es.len = i
}

fn (es ExactSum) total_with_sticky(sticky f64) f64 {
	if es.len == 0 {
		return 0.0
	}
	mut hi := es.partials[es.len - 1]
	for j := es.len - 2; j >= 0; j-- {
		yr := es.partials[j]
		x := hi
		hi = x + yr
		lo := yr - (hi - x)
		if lo != 0.0 {
			next_sign := if j > 0 { es.partials[j - 1] } else { sticky }
			if (lo < 0.0 && next_sign < 0.0) || (lo > 0.0 && next_sign > 0.0) {
				y := lo * 2.0
				adj := hi + y
				if y == adj - hi {
					hi = adj
				}
			}
			break
		}
	}
	return hi
}

fn (es ExactSum) total() f64 {
	return es.total_with_sticky(0.0)
}

// TwoBandSum keeps exact Shewchuk expansions in two non-overflowing, non-subnormal bands:
// |x| >= 2^-500 scaled by 2^-60 (es_hi) and |x| < 2^-500 scaled by 2^+150 (es_lo).
// Retaining the un-divided sums allows exact pre-division mean differences
// (n_a * S_B - n_b * S_A) / (n_a * n_b) without 106-bit quotient truncation.
struct TwoBandSum {
mut:
	es_hi ExactSum
	es_lo ExactSum
	n     int
}

fn split_26_bits(v f64) (f64, f64) {
	hi := math.f64_from_bits(math.f64_bits(v) & u64(0xffff_ffff_f800_0000))
	return hi, v - hi
}

fn two_band_sum_samples(samples []f64) TwoBandSum {
	split := math.ldexp(1.0, -500)
	mut tb := TwoBandSum{
		n: samples.len
	}
	for x in samples {
		if x == 0.0 {
			continue
		}
		if math.abs(x) >= split {
			tb.es_hi.add(math.ldexp(x, -60))
		} else {
			tb.es_lo.add(math.ldexp(x, 150))
		}
	}
	return tb
}

fn add_scaled_term(mut es_hi ExactSum, mut es_lo ExactSum, v f64, exp int) bool {
	if !math.is_finite(v) {
		return false
	}
	if v == 0.0 {
		return true
	}
	if math.abs(v) >= math.ldexp(1.0, exp - 500) {
		sv := math.ldexp(v, -60 - exp)
		if !math.is_finite(sv) {
			return false
		}
		es_hi.add(sv)
	} else {
		sv := math.ldexp(v, 150 - exp)
		if !math.is_finite(sv) {
			return false
		}
		es_lo.add(sv)
	}
	return true
}

fn finalize_two_band_total(es_hi ExactSum, es_lo ExactSum) (f64, int) {
	if es_hi.len == 0 {
		if es_lo.len == 0 {
			return 0.0, 0
		}
		return es_lo.total(), 150
	}
	if es_lo.len == 0 {
		return es_hi.total(), -60
	}
	h_tot := es_hi.total()
	if math.abs(h_tot) < 1e-100 {
		mut merged := ExactSum{}
		for i := 0; i < es_lo.len; i++ {
			merged.add(es_lo.partials[i])
		}
		for i := 0; i < es_hi.len; i++ {
			merged.add(math.ldexp(es_hi.partials[i], 210))
		}
		return merged.total(), 150
	}
	l_tot := es_lo.total()
	return es_hi.total_with_sticky(l_tot), -60
}

fn (tb TwoBandSum) scaled_mean() (f64, int) {
	v, exp := finalize_two_band_total(tb.es_hi, tb.es_lo)
	return v / f64(tb.n), exp
}

fn two_band_mean_to_f64_clamped(tb TwoBandSum, min_v f64, max_v f64) !f64 {
	v, exp := tb.scaled_mean()
	mut mean_val := if exp != 0 { math.ldexp(v, -exp) } else { v }
	if !math.is_finite(mean_val) {
		return errors.new_literal(err_overflow, .invalid_input, 'mean overflow')
	}
	if mean_val < min_v {
		mean_val = min_v
	} else if mean_val > max_v {
		mean_val = max_v
	}
	return mean_val
}

// two_band_mean_diff computes mean(cand) - mean(base) = (n_base * S_cand - n_cand * S_base) / (n_base * n_cand)
// directly on exact Shewchuk expansions before division, avoiding repeating-quotient cancellation errors.
fn two_band_mean_diff(base TwoBandSum, cand TwoBandSum) (f64, int) {
	na := f64(base.n)
	nb := f64(cand.n)
	mut d_hi := ExactSum{}
	mut d_lo := ExactSum{}
	for i := 0; i < cand.es_hi.len; i++ {
		ph, pl := split_26_bits(cand.es_hi.partials[i])
		d_hi.add(ph * na)
		d_hi.add(pl * na)
	}
	for i := 0; i < cand.es_lo.len; i++ {
		ph, pl := split_26_bits(cand.es_lo.partials[i])
		d_lo.add(ph * na)
		d_lo.add(pl * na)
	}
	for i := 0; i < base.es_hi.len; i++ {
		ph, pl := split_26_bits(base.es_hi.partials[i])
		d_hi.add(-(ph * nb))
		d_hi.add(-(pl * nb))
	}
	for i := 0; i < base.es_lo.len; i++ {
		ph, pl := split_26_bits(base.es_lo.partials[i])
		d_lo.add(-(ph * nb))
		d_lo.add(-(pl * nb))
	}
	v, exp := finalize_two_band_total(d_hi, d_lo)
	return v / (na * nb), exp
}

fn two_band_mean_add_scaled(tb TwoBandSum, term f64, term_exp int) (f64, int, bool) {
	if !math.is_finite(term) {
		return 0.0, 0, false
	}
	mut es_hi := tb.es_hi
	mut es_lo := tb.es_lo
	nf := f64(tb.n)
	th, tl := split_26_bits(term)
	if !add_scaled_term(mut es_hi, mut es_lo, th * nf, term_exp)
		|| !add_scaled_term(mut es_hi, mut es_lo, tl * nf, term_exp) {
		return 0.0, 0, false
	}
	v, exp := finalize_two_band_total(es_hi, es_lo)
	res := v / nf
	return res, exp, math.is_finite(res)
}

fn scaled_sum2(a f64, a_exp int, b f64, b_exp int) (f64, int, bool) {
	mut es_hi := ExactSum{}
	mut es_lo := ExactSum{}
	if !add_scaled_term(mut es_hi, mut es_lo, a, a_exp)
		|| !add_scaled_term(mut es_hi, mut es_lo, b, b_exp) {
		return 0.0, 0, false
	}
	v, exp := finalize_two_band_total(es_hi, es_lo)
	return v, exp, math.is_finite(v)
}

fn scaled_ratio(num f64, num_exp int, den f64, den_exp int) f64 {
	if num == 0.0 {
		return 0.0
	}
	nm, ne := math.frexp(num)
	dm, de := math.frexp(den)
	return math.ldexp(nm / dm, (ne - de) + (den_exp - num_exp))
}

// exact_mean_hi_lo_scaled computes a 106-bit (mean_hi, mean_lo) mean representation in
// 2^scale_exp coordinates using Shewchuk ExactSum and an FMA-immune bit-mask split (no
// anchor subtraction loss on wide negative/positive intervals such as [-1e36, -1]).
fn exact_mean_hi_lo_scaled(samples []f64, scale_exp int) (f64, f64) {
	mut es := ExactSum{}
	for x in samples {
		xs := if scale_exp != 0 { math.ldexp(x, scale_exp) } else { x }
		es.add(xs)
	}
	nf := f64(samples.len)
	mean_hi := es.total() / nf
	m_hi, m_lo := split_26_bits(mean_hi)
	mut res := ExactSum{}
	for i := 0; i < es.len; i++ {
		res.add(es.partials[i])
	}
	res.add(-(m_hi * nf))
	res.add(-(m_lo * nf))
	mean_lo := res.total() / nf
	return mean_hi, mean_lo
}

// accurate_sample_std_and_var returns (std_dev_scaled, std_dev_unscaled, variance_unscaled).
// Uses ExactSum for squared normalized deviations (permutation-invariant) and keeps
// std_dev_scaled in 2^scale_exp coordinates to avoid premature subnormal underflow on [u, 2u].
fn accurate_sample_std_and_var(samples []f64, mean_hi f64, mean_lo f64, scale_exp int) !(f64, f64, f64) {
	if samples.len < 2 {
		return 0.0, 0.0, 0.0
	}
	mut max_dev := 0.0
	for x in samples {
		xs := if scale_exp != 0 { math.ldexp(x, scale_exp) } else { x }
		d := math.abs((xs - mean_hi) - mean_lo)
		if d > max_dev {
			max_dev = d
		}
	}
	if !math.is_finite(max_dev) {
		return errors.new_literal(err_overflow, .invalid_input, 'variance overflow')
	}
	if max_dev == 0.0 {
		return 0.0, 0.0, 0.0
	}
	mut ss_sum := ExactSum{}
	for x in samples {
		xs := if scale_exp != 0 { math.ldexp(x, scale_exp) } else { x }
		u := ((xs - mean_hi) - mean_lo) / max_dev
		ss_sum.add(u * u)
	}
	inv_df := ss_sum.total() / f64(samples.len - 1)
	std_dev_scaled := math.sqrt(inv_df) * max_dev
	std_dev_val := if scale_exp != 0 {
		math.ldexp(std_dev_scaled, -scale_exp)
	} else {
		std_dev_scaled
	}
	var_scaled := inv_df * max_dev * max_dev
	var_val := if scale_exp != 0 {
		math.ldexp(var_scaled, -2 * scale_exp)
	} else {
		var_scaled
	}
	if !math.is_finite(std_dev_scaled) {
		return errors.new_literal(err_overflow, .invalid_input, 'std_dev overflow')
	}
	return std_dev_scaled, std_dev_val, var_val
}

// summarize computes descriptive statistics, order statistics, and outlier counts for samples.
pub fn summarize(samples []f64, cfg SummaryConfig) !DistributionSummary {
	validate_summary_config(cfg)!
	validate_samples(samples, 1)!

	min_val, max_val, max_abs := scan_bounds(samples)
	scale_exp := choose_scale_exp(max_abs)
	mean_tb := two_band_sum_samples(samples)
	mean_val := two_band_mean_to_f64_clamped(mean_tb, min_val, max_val)!
	has_dispersion := samples.len >= 2
	mut variance_val := 0.0
	mut std_dev_val := 0.0
	mut std_err_val := 0.0
	if has_dispersion {
		mean_hi, mean_lo := exact_mean_hi_lo_scaled(samples, scale_exp)
		sd_s, sd, vv := accurate_sample_std_and_var(samples, mean_hi, mean_lo, scale_exp)!
		if !math.is_finite(vv) {
			return errors.new_literal(err_overflow, .invalid_input, 'variance overflow')
		}
		variance_val = vv
		std_dev_val = sd
		se_s := sd_s / math.sqrt(f64(samples.len))
		std_err_val = if scale_exp != 0 { math.ldexp(se_s, -scale_exp) } else { se_s }
		if !math.is_finite(std_dev_val) || !math.is_finite(std_err_val) {
			return errors.new_literal(err_overflow, .invalid_input, 'dispersion overflow')
		}
	}
	mut cv_val := 0.0
	mut cv_valid := false
	if has_dispersion && mean_val != 0.0 {
		candidate_cv := std_dev_val / math.abs(mean_val)
		if math.is_finite(candidate_cv) {
			cv_val = candidate_cv
			cv_valid = true
		}
	}

	mut sorted := alloc_f64_buf(samples.len)!
	defer {
		unsafe { sorted.free() }
	}
	for i := 0; i < samples.len; i++ {
		sorted[i] = samples[i]
	}
	// Full totalOrder sort preserves exact sorted summation order for trimmed_mean.
	introsort_f64(mut sorted)

	p05 := quantile_sorted_unchecked(sorted, 0.05, cfg.quantile_method)
	p25 := quantile_sorted_unchecked(sorted, 0.25, cfg.quantile_method)
	p50 := quantile_sorted_unchecked(sorted, 0.50, cfg.quantile_method)
	p75 := quantile_sorted_unchecked(sorted, 0.75, cfg.quantile_method)
	p90 := quantile_sorted_unchecked(sorted, 0.90, cfg.quantile_method)
	p95 := quantile_sorted_unchecked(sorted, 0.95, cfg.quantile_method)
	p99 := quantile_sorted_unchecked(sorted, 0.99, cfg.quantile_method)
	p999 := quantile_sorted_unchecked(sorted, 0.999, cfg.quantile_method)

	iqr_val := p75 - p25
	if !math.is_finite(iqr_val) {
		return errors.new_literal(err_overflow, .invalid_input, 'iqr overflow')
	}

	mut k := int(math.floor(cfg.trim_fraction * f64(samples.len)))
	if samples.len - 2 * k < 1 {
		k = (samples.len - 1) / 2
	}
	trim_slice := unsafe { sorted[k..samples.len - k] }
	t_min, t_max, _ := scan_bounds(trim_slice)
	t_tb := two_band_sum_samples(trim_slice)
	trimmed_mean_val := two_band_mean_to_f64_clamped(t_tb, t_min, t_max)!
	mad_val := compute_mad_from_samples(sorted, p50, cfg.quantile_method)!

	mut low_mild := 0
	mut low_severe := 0
	mut high_mild := 0
	mut high_severe := 0
	for x in samples {
		sev := classify_sample_outlier(x, cfg.outlier_policy, p25, p75, iqr_val, p50,
			mad_val)
		match sev {
			.low_mild { low_mild++ }
			.low_severe { low_severe++ }
			.high_mild { high_mild++ }
			.high_severe { high_severe++ }
			else {}
		}
	}
	total_outliers := low_mild + low_severe + high_mild + high_severe

	return DistributionSummary{
		count:                samples.len
		min:                  min_val
		max:                  max_val
		mean:                 mean_val
		has_dispersion:       has_dispersion
		variance:             variance_val
		std_dev:              std_dev_val
		std_err:              std_err_val
		trimmed_mean:         trimmed_mean_val
		trim_fraction:        cfg.trim_fraction
		p05:                  p05
		p25:                  p25
		p50:                  p50
		p75:                  p75
		p90:                  p90
		p95:                  p95
		p99:                  p99
		p999:                 p999
		iqr:                  iqr_val
		mad:                  mad_val
		cv:                   cv_val
		cv_valid:             cv_valid
		low_mild_outliers:    low_mild
		low_severe_outliers:  low_severe
		high_mild_outliers:   high_mild
		high_severe_outliers: high_severe
		total_outliers:       total_outliers
		quantile_method:      cfg.quantile_method
		outlier_policy:       cfg.outlier_policy
		valid:                true
	}
}

// classify_outliers_into writes per-sample OutlierSeverity into dst and returns total outlier count.
// Validates all preconditions and dst.len >= samples.len before mutating dst.
pub fn classify_outliers_into(samples []f64, cfg SummaryConfig, mut dst []OutlierSeverity) !int {
	validate_summary_config(cfg)!
	validate_samples(samples, 1)!
	if dst.len < samples.len {
		return errors.new_literal(err_buffer_too_small, .invalid_input, 'destination buffer smaller than samples')
	}
	if cfg.outlier_policy == .none {
		for i := 0; i < samples.len; i++ {
			dst[i] = .normal
		}
		return 0
	}

	mut work := alloc_f64_buf(samples.len)!
	defer {
		unsafe { work.free() }
	}
	for i := 0; i < samples.len; i++ {
		work[i] = samples[i]
	}

	q1, med, q3 := select_three_quantiles_inplace(mut work, 0.25, 0.50, 0.75, cfg.quantile_method)!
	iqr_val := q3 - q1
	if !math.is_finite(iqr_val) {
		return errors.new_literal(err_overflow, .invalid_input, 'iqr overflow')
	}
	mad_val := if cfg.outlier_policy == .modified_z_mad {
		compute_mad_from_samples(samples, med, cfg.quantile_method)!
	} else {
		0.0
	}

	mut total := 0
	for i := 0; i < samples.len; i++ {
		sev := classify_sample_outlier(samples[i], cfg.outlier_policy, q1, q3, iqr_val,
			med, mad_val)
		dst[i] = sev
		if sev != .normal {
			total++
		}
	}
	return total
}
