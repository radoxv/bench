module analysis

import base.errors
import kernels.stats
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

fn quantile_sorted_unchecked(sorted []f64, q f64, method QuantileMethod) f64 {
	n := sorted.len
	if n == 1 {
		return sorted[0]
	}
	if method == .nearest_rank {
		if q == 0.0 {
			return sorted[0]
		}
		if q == 1.0 {
			return sorted[n - 1]
		}
		mut idx := int(math.ceil(q * f64(n))) - 1
		if idx < 0 {
			idx = 0
		}
		if idx >= n {
			idx = n - 1
		}
		return sorted[idx]
	}
	h := f64(n - 1) * q
	mut lo := int(math.floor(h))
	mut hi := int(math.ceil(h))
	if lo < 0 {
		lo = 0
	}
	if hi >= n {
		hi = n - 1
	}
	if lo == hi {
		return sorted[lo]
	}
	frac := h - f64(lo)
	diff := sorted[hi] - sorted[lo]
	if math.is_finite(diff) {
		return sorted[lo] + frac * diff
	}
	return sorted[lo] * (1.0 - frac) + sorted[hi] * frac
}

// quantile_sorted computes the q-quantile (0.0 <= q <= 1.0) of an already-sorted finite slice.
pub fn quantile_sorted(sorted []f64, q f64, method QuantileMethod) !f64 {
	if method == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'unset quantile method')
	}
	if !math.is_finite(q) || q < 0.0 || q > 1.0 {
		return errors.new_literal(err_invalid_quantile, .invalid_input, 'quantile must be in [0.0, 1.0]')
	}
	validate_samples(sorted, 1)!
	for i := 1; i < sorted.len; i++ {
		if sorted[i] < sorted[i - 1] {
			return errors.new_literal(err_invalid_config, .invalid_input, 'sorted input must be non-decreasing')
		}
	}
	return quantile_sorted_unchecked(sorted, q, method)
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

fn compute_mad_from_sorted(sorted []f64, med f64, method QuantileMethod) !f64 {
	mut devs := alloc_f64_buf(sorted.len)!
	defer {
		unsafe { devs.free() }
	}
	for i := 0; i < sorted.len; i++ {
		d := math.abs(sorted[i] - med)
		if !math.is_finite(d) {
			return errors.new_literal(err_overflow, .invalid_input, 'mad deviation overflow')
		}
		devs[i] = d
	}
	heapsort_f64(mut devs)
	return quantile_sorted_unchecked(devs, 0.5, method)
}

// summarize computes descriptive statistics, order statistics, and outlier counts for samples.
pub fn summarize(samples []f64, cfg SummaryConfig) !DistributionSummary {
	validate_summary_config(cfg)!
	validate_samples(samples, 1)!

	mut m := stats.new_moments(.reject)!
	for x in samples {
		m.add(x) or {
			errors.destroy_error(err)
			return errors.new_literal(err_overflow, .invalid_input, 'moments overflow')
		}
	}
	mean_val := m.mean()!
	min_val := m.min()!
	max_val := m.max()!
	has_dispersion := samples.len >= 2
	mut variance_val := 0.0
	mut std_dev_val := 0.0
	mut std_err_val := 0.0
	if has_dispersion {
		variance_val = m.variance(1)!
		if !math.is_finite(variance_val) {
			return errors.new_literal(err_overflow, .invalid_input, 'variance overflow')
		}
		std_dev_val = math.sqrt(variance_val)
		std_err_val = std_dev_val / math.sqrt(f64(samples.len))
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
	heapsort_f64(mut sorted)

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
	mut m_trim := stats.new_moments(.reject)!
	for i := k; i < samples.len - k; i++ {
		m_trim.add(sorted[i]) or {
			errors.destroy_error(err)
			return errors.new_literal(err_overflow, .invalid_input, 'trimmed mean overflow')
		}
	}
	trimmed_mean_val := m_trim.mean()!
	mad_val := compute_mad_from_sorted(sorted, p50, cfg.quantile_method)!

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

	mut sorted := alloc_f64_buf(samples.len)!
	defer {
		unsafe { sorted.free() }
	}
	for i := 0; i < samples.len; i++ {
		sorted[i] = samples[i]
	}
	heapsort_f64(mut sorted)

	q1 := quantile_sorted_unchecked(sorted, 0.25, cfg.quantile_method)
	med := quantile_sorted_unchecked(sorted, 0.50, cfg.quantile_method)
	q3 := quantile_sorted_unchecked(sorted, 0.75, cfg.quantile_method)
	iqr_val := q3 - q1
	if !math.is_finite(iqr_val) {
		return errors.new_literal(err_overflow, .invalid_input, 'iqr overflow')
	}
	mad_val := if cfg.outlier_policy == .modified_z_mad {
		compute_mad_from_sorted(sorted, med, cfg.quantile_method)!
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
