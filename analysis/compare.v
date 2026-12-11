module analysis

import base.errors
import check
import kernels.random
import kernels.stats
import math

pub enum CiMethod {
	unset
	bootstrap_percentile
	student_t
}

pub enum EstimatorKind {
	unset
	median
	mean
}

pub struct ConfidenceInterval {
pub:
	estimate         f64
	lower            f64
	upper            f64
	confidence_level f64
	method           CiMethod
	valid            bool
}

pub enum OptimizationDirection {
	unset
	lower_is_better
	higher_is_better
}

pub enum DecisionRule {
	unset
	bootstrap_ci_and_threshold
	welch_and_threshold
	mann_whitney_and_threshold
	conservative_all
}

pub enum Verdict {
	unset
	improved
	regressed
	no_change
	inconclusive
}

pub enum InconclusiveReason {
	none
	insufficient_samples
	zero_baseline
	high_noise_ci_spans_threshold
	not_significant_no_equivalence_bound
	conflicting_signals
}

pub struct WelchTestResult {
pub:
	t_stat     f64
	has_t_stat bool
	df         f64
	p_value    f64
	degenerate bool
	valid      bool
}

pub struct MannWhitneyResult {
pub:
	u_stat       f64
	z_stat       f64
	p_value      f64
	cliffs_delta f64
	valid        bool
}

pub struct CompareConfig {
pub:
	direction           OptimizationDirection
	estimator           EstimatorKind
	decision_rule       DecisionRule
	quantile_method     QuantileMethod
	outlier_policy      OutlierPolicy
	alpha               f64
	min_effect_ratio    f64
	min_samples         int
	bootstrap_seed      check.Seed
	bootstrap_resamples int
}

pub struct ComparisonStats {
pub:
	verdict                   Verdict
	inconclusive_reason       InconclusiveReason
	direction                 OptimizationDirection
	estimator                 EstimatorKind
	confidence_level          f64
	baseline_summary          DistributionSummary
	candidate_summary         DistributionSummary
	baseline_estimate         f64
	candidate_estimate        f64
	abs_diff                  f64
	rel_change                f64
	has_rel_change            bool
	speedup                   f64
	has_speedup               bool
	abs_diff_ci               ConfidenceInterval
	rel_change_ci             ConfidenceInterval
	has_rel_change_ci         bool
	undefined_bootstrap_count int
	welch                     WelchTestResult
	mann_whitney              MannWhitneyResult
	valid                     bool
}

fn validate_bootstrap_params(seed check.Seed, resamples int, total_samples u64) ! {
	if !seed.is_valid() {
		return errors.new_literal(err_invalid_config, .invalid_input, 'bootstrap requires valid seed')
	}
	if resamples > max_bootstrap_resamples {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'bootstrap resamples exceed max_bootstrap_resamples')
	}
	if resamples < 100 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'bootstrap resamples must be >= 100')
	}
	if u64(resamples) * total_samples > max_bootstrap_work {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'bootstrap work exceeds max_bootstrap_work')
	}
}

fn bootstrap_mean_draw(samples []f64, mut rng random.Rng) !f64 {
	mut m := stats.new_moments(.reject)!
	n_u64 := u64(samples.len)
	for _ in 0 .. samples.len {
		idx := int(rng.next_u64_bounded(n_u64)!)
		m.add(samples[idx]) or {
			errors.destroy_error(err)
			return errors.new_literal(err_overflow, .invalid_input, 'bootstrap mean overflow')
		}
	}
	return m.mean()!
}

fn bootstrap_median_draw(samples []f64, method QuantileMethod, mut draw []f64, mut rng random.Rng) !f64 {
	n_u64 := u64(samples.len)
	for i := 0; i < samples.len; i++ {
		idx := int(rng.next_u64_bounded(n_u64)!)
		draw[i] = samples[idx]
	}
	heapsort_f64(mut draw)
	return quantile_sorted_unchecked(draw, 0.5, method)
}

// confidence_interval computes a confidence interval for the mean or median of samples.
pub fn confidence_interval(samples []f64, level f64, estimator EstimatorKind, method CiMethod, seed check.Seed, resamples int) !ConfidenceInterval {
	if !math.is_finite(level) || level <= 0.5 || level >= 1.0 {
		return errors.new_literal(err_invalid_confidence, .invalid_input, 'confidence level must be in (0.5, 1.0)')
	}
	if estimator == .unset || method == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'unset estimator or ci method')
	}
	validate_samples(samples, 2)!

	if method == .student_t {
		if estimator != .mean || seed.is_valid() || resamples != 0 {
			return errors.new_literal(err_invalid_config, .invalid_input, 'student_t ci requires mean, invalid seed, and resamples == 0')
		}
		mut m := stats.new_moments(.reject)!
		for x in samples {
			m.add(x) or {
				errors.destroy_error(err)
				return errors.new_literal(err_overflow, .invalid_input, 'moments overflow')
			}
		}
		mean_val := m.mean()!
		std_dev := m.std_dev(1)!
		if !math.is_finite(std_dev) {
			return errors.new_literal(err_overflow, .invalid_input, 'std_dev overflow')
		}
		se := std_dev / math.sqrt(f64(samples.len))
		t_crit := student_t_critical(0.5 + 0.5 * level, f64(samples.len - 1))!
		margin := t_crit * se
		lower := mean_val - margin
		upper := mean_val + margin
		if !math.is_finite(margin) || !math.is_finite(lower) || !math.is_finite(upper) {
			return errors.new_literal(err_overflow, .invalid_input, 'confidence interval overflow')
		}
		return ConfidenceInterval{
			estimate:         mean_val
			lower:            lower
			upper:            upper
			confidence_level: level
			method:           .student_t
			valid:            true
		}
	}

	validate_bootstrap_params(seed, resamples, u64(samples.len))!
	mut est := 0.0
	if estimator == .mean {
		mut m := stats.new_moments(.reject)!
		for x in samples {
			m.add(x) or {
				errors.destroy_error(err)
				return errors.new_literal(err_overflow, .invalid_input, 'moments overflow')
			}
		}
		est = m.mean()!
	} else {
		mut sorted := alloc_f64_buf(samples.len)!
		defer {
			unsafe { sorted.free() }
		}
		for i := 0; i < samples.len; i++ {
			sorted[i] = samples[i]
		}
		heapsort_f64(mut sorted)
		est = quantile_sorted_unchecked(sorted, 0.5, .linear_r7)
	}

	mut boot_ests := alloc_f64_buf(resamples)!
	defer {
		unsafe { boot_ests.free() }
	}
	mut draw := if estimator == .median {
		alloc_f64_buf(samples.len)!
	} else {
		[]f64{}
	}
	defer {
		if draw.len > 0 {
			unsafe { draw.free() }
		}
	}

	mut rng := seed.rng()!
	for r := 0; r < resamples; r++ {
		est_r := if estimator == .mean {
			bootstrap_mean_draw(samples, mut rng)!
		} else {
			// Percentile bootstrap CI uses linear_r7 by convention when no QuantileMethod is specified.
			bootstrap_median_draw(samples, .linear_r7, mut draw, mut rng)!
		}
		if !math.is_finite(est_r) {
			return errors.new_literal(err_overflow, .invalid_input, 'bootstrap replicate overflow')
		}
		boot_ests[r] = est_r
	}
	heapsort_f64(mut boot_ests)
	alpha := 1.0 - level
	// Percentile CI endpoints use linear_r7 interpolation.
	lower := quantile_sorted_unchecked(boot_ests, 0.5 * alpha, .linear_r7)
	upper := quantile_sorted_unchecked(boot_ests, 1.0 - 0.5 * alpha, .linear_r7)
	if !math.is_finite(est) || !math.is_finite(lower) || !math.is_finite(upper) {
		return errors.new_literal(err_overflow, .invalid_input, 'confidence interval overflow')
	}
	return ConfidenceInterval{
		estimate:         est
		lower:            lower
		upper:            upper
		confidence_level: level
		method:           .bootstrap_percentile
		valid:            true
	}
}

fn welch_se_and_df(var_a f64, n_a int, var_b f64, n_b int) !(f64, f64) {
	naf := f64(n_a)
	nbf := f64(n_b)
	se_a := var_a / naf
	se_b := var_b / nbf
	se_max := math.max(se_a, se_b)
	se_min := math.min(se_a, se_b)
	se_sum := se_max * (1.0 + se_min / se_max)
	if !math.is_finite(se_sum) {
		return errors.new_literal(err_overflow, .invalid_input, 'welch standard error overflow')
	}
	se := math.sqrt(se_sum)
	mut df := naf + nbf - 2.0
	if se_a == 0.0 {
		df = nbf - 1.0
	} else if se_b == 0.0 {
		df = naf - 1.0
	} else {
		ra := se_a / se_max
		rb := se_b / se_max
		num := (ra + rb) * (ra + rb)
		den := (ra * ra) / (naf - 1.0) + (rb * rb) / (nbf - 1.0)
		df = num / den
	}
	if df < min_student_t_df {
		df = min_student_t_df
	}
	if df > max_student_t_df {
		df = max_student_t_df
	}
	return se, df
}

fn welch_t_test_internal(baseline []f64, candidate []f64) !(WelchTestResult, f64) {
	validate_samples(baseline, 2)!
	validate_samples(candidate, 2)!

	mut m_a := stats.new_moments(.reject)!
	mut min_a := baseline[0]
	mut max_a := baseline[0]
	for x in baseline {
		if x < min_a {
			min_a = x
		}
		if x > max_a {
			max_a = x
		}
		m_a.add(x) or {
			errors.destroy_error(err)
			return errors.new_literal(err_overflow, .invalid_input, 'baseline moments overflow')
		}
	}
	mut m_b := stats.new_moments(.reject)!
	mut min_b := candidate[0]
	mut max_b := candidate[0]
	for x in candidate {
		if x < min_b {
			min_b = x
		}
		if x > max_b {
			max_b = x
		}
		m_b.add(x) or {
			errors.destroy_error(err)
			return errors.new_literal(err_overflow, .invalid_input, 'candidate moments overflow')
		}
	}
	mean_a := m_a.mean()!
	mean_b := m_b.mean()!

	mut scale := 0.0
	for x in baseline {
		d := math.abs(x - mean_a)
		if d > scale {
			scale = d
		}
	}
	for x in candidate {
		d := math.abs(x - mean_b)
		if d > scale {
			scale = d
		}
	}
	if !math.is_finite(scale) {
		return errors.new_literal(err_overflow, .invalid_input, 'welch scale overflow')
	}

	if (min_a == max_a && min_b == max_b) || scale == 0.0 {
		df_deg := f64(baseline.len) + f64(candidate.len) - 2.0
		if mean_a == mean_b {
			return WelchTestResult{
				t_stat:     0.0
				has_t_stat: true
				df:         df_deg
				p_value:    1.0
				degenerate: true
				valid:      true
			}, 0.0
		}
		return WelchTestResult{
			t_stat:     0.0
			has_t_stat: false
			df:         df_deg
			p_value:    0.0
			degenerate: true
			valid:      true
		}, 0.0
	}

	mut ss_a := 0.0
	for x in baseline {
		u := (x - mean_a) / scale
		ss_a += u * u
	}
	mut ss_b := 0.0
	for x in candidate {
		u := (x - mean_b) / scale
		ss_b += u * u
	}
	var_a_s := ss_a / f64(baseline.len - 1)
	var_b_s := ss_b / f64(candidate.len - 1)
	if !math.is_finite(var_a_s) || !math.is_finite(var_b_s) {
		return errors.new_literal(err_overflow, .invalid_input, 'welch variance overflow')
	}

	se_s, df := welch_se_and_df(var_a_s, baseline.len, var_b_s, candidate.len)!
	diff_s := (mean_b - mean_a) / scale
	if !math.is_finite(diff_s) {
		return errors.new_literal(err_overflow, .invalid_input, 'welch mean difference overflow')
	}
	t_stat := diff_s / se_s
	if !math.is_finite(t_stat) {
		return errors.new_literal(err_overflow, .invalid_input, 'welch t_stat overflow')
	}
	p_value := student_t_two_sided_p(t_stat, df)!
	se := scale * se_s
	if !math.is_finite(se) {
		return errors.new_literal(err_overflow, .invalid_input, 'welch standard error overflow')
	}
	return WelchTestResult{
		t_stat:     t_stat
		has_t_stat: true
		df:         df
		p_value:    p_value
		degenerate: false
		valid:      true
	}, se
}

// welch_t_test performs a two-sided Welch's t-test (candidate minus baseline orientation).
pub fn welch_t_test(baseline []f64, candidate []f64) !WelchTestResult {
	res, _ := welch_t_test_internal(baseline, candidate)!
	return res
}

fn exact_mann_whitney_p(n1 int, n2 int, u_obs int) !f64 {
	m := if n1 < n2 { n1 } else { n2 }
	total := n1 + n2
	max_u := n1 * n2
	stride := max_u + 1
	dp_len := (m + 1) * stride
	mut dp := alloc_f64_buf(dp_len)!
	defer {
		unsafe { dp.free() }
	}
	dp[0] = 1.0
	for pos := 0; pos < total; pos++ {
		k_max := if pos + 1 < m { pos + 1 } else { m }
		for k := k_max; k >= 1; k-- {
			gain := pos - (k - 1)
			row := k * stride
			prev_row := (k - 1) * stride
			for u := max_u; u >= gain; u-- {
				dp[row + u] += dp[prev_row + (u - gain)]
			}
		}
	}
	base_row := m * stride
	target_dist := math.abs(2 * u_obs - max_u)
	mut total_ways := 0.0
	mut tail_ways := 0.0
	for u := 0; u <= max_u; u++ {
		w := dp[base_row + u]
		total_ways += w
		if math.abs(2 * u - max_u) >= target_dist {
			tail_ways += w
		}
	}
	if total_ways <= 0.0 {
		return 1.0
	}
	mut p := tail_ways / total_ways
	if p > 1.0 {
		p = 1.0
	}
	return p
}

// mann_whitney_u performs a two-sided Mann-Whitney U test (candidate-vs-baseline orientation).
pub fn mann_whitney_u(baseline []f64, candidate []f64) !MannWhitneyResult {
	validate_samples(baseline, 2)!
	validate_samples(candidate, 2)!

	n1 := baseline.len
	n2 := candidate.len
	total := n1 + n2

	mut base_s := alloc_f64_buf(n1)!
	defer {
		unsafe { base_s.free() }
	}
	mut cand_s := alloc_f64_buf(n2)!
	defer {
		unsafe { cand_s.free() }
	}
	for i := 0; i < n1; i++ {
		base_s[i] = baseline[i]
	}
	for j := 0; j < n2; j++ {
		cand_s[j] = candidate[j]
	}
	heapsort_f64(mut base_s)
	heapsort_f64(mut cand_s)

	mut i := 0
	mut j := 0
	mut rank_pos := u64(0)
	mut r_cand := 0.0
	mut tie_cube_sum := 0.0
	mut has_ties := false
	mut all_tied := false

	for i < n1 || j < n2 {
		v := if i < n1 && (j >= n2 || base_s[i] <= cand_s[j]) {
			base_s[i]
		} else {
			cand_s[j]
		}
		mut c1 := u64(0)
		for i < n1 && base_s[i] == v {
			c1++
			i++
		}
		mut c2 := u64(0)
		for j < n2 && cand_s[j] == v {
			c2++
			j++
		}
		t := c1 + c2
		avg_rank := f64(rank_pos) + 0.5 * f64(t + 1)
		r_cand += f64(c2) * avg_rank
		if t > 1 {
			has_ties = true
			tf := f64(t)
			tie_cube_sum += tf * tf * tf - tf
			if t == u64(total) {
				all_tied = true
			}
		}
		rank_pos += t
	}

	n1f := f64(n1)
	n2f := f64(n2)
	max_u := n1f * n2f
	if all_tied {
		return MannWhitneyResult{
			u_stat:       0.5 * max_u
			z_stat:       0.0
			p_value:      1.0
			cliffs_delta: 0.0
			valid:        true
		}
	}

	mut u_stat := r_cand - 0.5 * n2f * f64(n2 + 1)
	if u_stat < 0.0 {
		u_stat = 0.0
	}
	if u_stat > max_u {
		u_stat = max_u
	}
	mut cliffs_delta := 2.0 * u_stat / max_u - 1.0
	if cliffs_delta < -1.0 {
		cliffs_delta = -1.0
	}
	if cliffs_delta > 1.0 {
		cliffs_delta = 1.0
	}

	nf := f64(total)
	mu_u := 0.5 * max_u
	var_u := (max_u / 12.0) * ((nf + 1.0) - tie_cube_sum / (nf * (nf - 1.0)))
	mut z_stat := 0.0
	if var_u > 0.0 {
		diff_u := u_stat - mu_u
		if math.abs(diff_u) > 0.5 {
			cc := if diff_u > 0.0 { diff_u - 0.5 } else { diff_u + 0.5 }
			z_stat = cc / math.sqrt(var_u)
		}
	}

	mut p_value := if u64(n1) * u64(n2) <= 400 && !has_ties {
		exact_mann_whitney_p(n1, n2, int(math.round(u_stat)))!
	} else if var_u <= 0.0 {
		1.0
	} else {
		math.erfc(math.abs(z_stat) / math.sqrt(2.0))
	}
	if p_value < 0.0 {
		p_value = 0.0
	}
	if p_value > 1.0 {
		p_value = 1.0
	}
	return MannWhitneyResult{
		u_stat:       u_stat
		z_stat:       z_stat
		p_value:      p_value
		cliffs_delta: cliffs_delta
		valid:        true
	}
}

fn validate_compare_config(cfg CompareConfig) ! {
	if cfg.direction == .unset || cfg.estimator == .unset || cfg.decision_rule == .unset
		|| cfg.quantile_method == .unset || cfg.outlier_policy == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'unset compare configuration field')
	}
	if !math.is_finite(cfg.alpha) || cfg.alpha <= 0.0 || cfg.alpha >= 0.5 {
		return errors.new_literal(err_invalid_confidence, .invalid_input, 'alpha must be in (0.0, 0.5)')
	}
	if !math.is_finite(cfg.min_effect_ratio) || cfg.min_effect_ratio < 0.0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'min_effect_ratio must be finite >= 0.0')
	}
	if cfg.min_samples < 2 || cfg.min_samples > max_analysis_samples {
		return errors.new_literal(err_invalid_config, .invalid_input, 'min_samples must be in [2, max_analysis_samples]')
	}
	match cfg.decision_rule {
		.bootstrap_ci_and_threshold, .conservative_all {
			if cfg.bootstrap_resamples > max_bootstrap_resamples {
				return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'bootstrap resamples exceed limit')
			}
			if !cfg.bootstrap_seed.is_valid() || cfg.bootstrap_resamples < 100 {
				return errors.new_literal(err_invalid_config, .invalid_input, 'rule requires valid seed and resamples >= 100')
			}
		}
		.welch_and_threshold {
			if cfg.estimator != .mean || cfg.bootstrap_seed.is_valid() || cfg.bootstrap_resamples != 0 {
				return errors.new_literal(err_invalid_config, .invalid_input, 'welch_and_threshold requires mean and no bootstrap')
			}
		}
		.mann_whitney_and_threshold {
			if cfg.estimator != .median || cfg.bootstrap_seed.is_valid()
				|| cfg.bootstrap_resamples != 0 {
				return errors.new_literal(err_invalid_config, .invalid_input, 'mann_whitney_and_threshold requires median and no bootstrap')
			}
		}
		.unset {
			return errors.new_literal(err_invalid_config, .invalid_input, 'unset decision rule')
		}
	}
}

fn direction_verdict(is_smaller bool, dir OptimizationDirection) Verdict {
	if is_smaller {
		return if dir == .lower_is_better { Verdict.improved } else { Verdict.regressed }
	}
	return if dir == .lower_is_better { Verdict.regressed } else { Verdict.improved }
}

// compare_samples compares candidate against baseline under explicit statistical policy cfg.
pub fn compare_samples(baseline []f64, candidate []f64, cfg CompareConfig) !ComparisonStats {
	validate_compare_config(cfg)!
	validate_samples(baseline, 2)!
	validate_samples(candidate, 2)!

	if cfg.decision_rule == .bootstrap_ci_and_threshold || cfg.decision_rule == .conservative_all {
		validate_bootstrap_params(cfg.bootstrap_seed, cfg.bootstrap_resamples, u64(baseline.len) +
			u64(candidate.len))!
	}

	scfg := SummaryConfig{
		quantile_method: cfg.quantile_method
		outlier_policy:  cfg.outlier_policy
		trim_fraction:   0.0
	}
	base_sum := summarize(baseline, scfg)!
	cand_sum := summarize(candidate, scfg)!

	base_est := if cfg.estimator == .mean { base_sum.mean } else { base_sum.p50 }
	cand_est := if cfg.estimator == .mean { cand_sum.mean } else { cand_sum.p50 }
	abs_diff := cand_est - base_est
	if !math.is_finite(abs_diff) {
		return errors.new_literal(err_overflow, .invalid_input, 'abs_diff overflow')
	}

	all_zero := base_sum.min == 0.0 && base_sum.max == 0.0 && cand_sum.min == 0.0
		&& cand_sum.max == 0.0
	mut rel_change := 0.0
	mut has_rel_change := false
	if base_est > 0.0 {
		rc := abs_diff / base_est
		if math.is_finite(rc) {
			rel_change = rc
			has_rel_change = true
		}
	}
	mut speedup := 0.0
	mut has_speedup := false
	if base_est > 0.0 && cand_est > 0.0 {
		sp := if cfg.direction == .lower_is_better {
			base_est / cand_est
		} else {
			cand_est / base_est
		}
		if math.is_finite(sp) {
			speedup = sp
			has_speedup = true
		}
	}

	conf_level := 1.0 - cfg.alpha
	if baseline.len < cfg.min_samples || candidate.len < cfg.min_samples {
		return ComparisonStats{
			verdict:             .inconclusive
			inconclusive_reason: .insufficient_samples
			direction:           cfg.direction
			estimator:           cfg.estimator
			confidence_level:    conf_level
			baseline_summary:    base_sum
			candidate_summary:   cand_sum
			baseline_estimate:   base_est
			candidate_estimate:  cand_est
			abs_diff:            abs_diff
			rel_change:          rel_change
			has_rel_change:      has_rel_change
			speedup:             speedup
			has_speedup:         has_speedup
			valid:               true
		}
	}

	mut abs_diff_ci := ConfidenceInterval{}
	mut rel_change_ci := ConfidenceInterval{}
	mut has_rel_change_ci := false
	mut undefined_boot := 0
	mut welch_res := WelchTestResult{}
	mut mw_res := MannWhitneyResult{}

	if cfg.decision_rule == .welch_and_threshold
		|| (cfg.decision_rule == .conservative_all && cfg.estimator == .mean) {
		w_res, w_se := welch_t_test_internal(baseline, candidate)!
		welch_res = w_res
		if cfg.decision_rule == .welch_and_threshold {
			mut margin := 0.0
			if !welch_res.degenerate {
				t_crit := student_t_critical(0.5 + 0.5 * conf_level, welch_res.df)!
				margin = t_crit * w_se
			}
			abs_diff_ci = ConfidenceInterval{
				estimate:         abs_diff
				lower:            abs_diff - margin
				upper:            abs_diff + margin
				confidence_level: conf_level
				method:           .student_t
				valid:            true
			}
			if has_rel_change {
				rel_change_ci = ConfidenceInterval{
					estimate:         rel_change
					lower:            (abs_diff - margin) / base_est
					upper:            (abs_diff + margin) / base_est
					confidence_level: conf_level
					method:           .student_t
					valid:            true
				}
				has_rel_change_ci = true
			}
		}
	}

	if cfg.decision_rule == .mann_whitney_and_threshold
		|| cfg.decision_rule == .conservative_all {
		mw_res = mann_whitney_u(baseline, candidate)!
	}

	if cfg.decision_rule == .bootstrap_ci_and_threshold || cfg.decision_rule == .conservative_all {
		base_seed, cand_seed := cfg.bootstrap_seed.split()!
		mut rng_b := base_seed.rng()!
		mut rng_c := cand_seed.rng()!

		mut boot_abs := alloc_f64_buf(cfg.bootstrap_resamples)!
		defer {
			unsafe { boot_abs.free() }
		}
		mut boot_rel := alloc_f64_buf(cfg.bootstrap_resamples)!
		defer {
			unsafe { boot_rel.free() }
		}
		mut draw_b := if cfg.estimator == .median {
			alloc_f64_buf(baseline.len)!
		} else {
			[]f64{}
		}
		defer {
			if draw_b.len > 0 {
				unsafe { draw_b.free() }
			}
		}
		mut draw_c := if cfg.estimator == .median {
			alloc_f64_buf(candidate.len)!
		} else {
			[]f64{}
		}
		defer {
			if draw_c.len > 0 {
				unsafe { draw_c.free() }
			}
		}

		mut abs_valid := true
		for r := 0; r < cfg.bootstrap_resamples; r++ {
			eb := if cfg.estimator == .mean {
				bootstrap_mean_draw(baseline, mut rng_b)!
			} else {
				bootstrap_median_draw(baseline, cfg.quantile_method, mut draw_b, mut rng_b)!
			}
			ec := if cfg.estimator == .mean {
				bootstrap_mean_draw(candidate, mut rng_c)!
			} else {
				bootstrap_median_draw(candidate, cfg.quantile_method, mut draw_c, mut rng_c)!
			}
			d := ec - eb
			if !math.is_finite(d) {
				abs_valid = false
				undefined_boot++
				boot_abs[r] = 0.0
				continue
			}
			boot_abs[r] = d
			if eb <= 0.0 || !math.is_finite(d / eb) {
				undefined_boot++
			} else {
				boot_rel[r] = d / eb
			}
		}
		if abs_valid {
			heapsort_f64(mut boot_abs)
			abs_lo := quantile_sorted_unchecked(boot_abs, 0.5 * cfg.alpha, .linear_r7)
			abs_hi := quantile_sorted_unchecked(boot_abs, 1.0 - 0.5 * cfg.alpha, .linear_r7)
			if math.is_finite(abs_lo) && math.is_finite(abs_hi) {
				abs_diff_ci = ConfidenceInterval{
					estimate:         abs_diff
					lower:            abs_lo
					upper:            abs_hi
					confidence_level: conf_level
					method:           .bootstrap_percentile
					valid:            true
				}
			}
		}
		if undefined_boot == 0 && has_rel_change {
			heapsort_f64(mut boot_rel)
			rel_lo := quantile_sorted_unchecked(boot_rel, 0.5 * cfg.alpha, .linear_r7)
			rel_hi := quantile_sorted_unchecked(boot_rel, 1.0 - 0.5 * cfg.alpha, .linear_r7)
			if math.is_finite(rel_lo) && math.is_finite(rel_hi) {
				rel_change_ci = ConfidenceInterval{
					estimate:         rel_change
					lower:            rel_lo
					upper:            rel_hi
					confidence_level: conf_level
					method:           .bootstrap_percentile
					valid:            true
				}
				has_rel_change_ci = true
			}
		}
	}

	mut verdict := Verdict.inconclusive
	mut reason := InconclusiveReason.none

	if all_zero {
		verdict = .no_change
	} else if !has_rel_change {
		verdict = .inconclusive
		reason = .zero_baseline
	} else {
		match cfg.decision_rule {
			.bootstrap_ci_and_threshold {
				if !has_rel_change_ci {
					verdict = .inconclusive
					reason = .zero_baseline
				} else if rel_change_ci.upper < -cfg.min_effect_ratio {
					verdict = direction_verdict(true, cfg.direction)
				} else if rel_change_ci.lower > cfg.min_effect_ratio {
					verdict = direction_verdict(false, cfg.direction)
				} else if rel_change_ci.lower >= -cfg.min_effect_ratio
					&& rel_change_ci.upper <= cfg.min_effect_ratio {
					verdict = .no_change
				} else {
					verdict = .inconclusive
					reason = .high_noise_ci_spans_threshold
				}
			}
			.welch_and_threshold {
				if !has_rel_change_ci {
					verdict = .inconclusive
					reason = .zero_baseline
				} else if welch_res.p_value < cfg.alpha && rel_change < -cfg.min_effect_ratio
					&& abs_diff_ci.upper < 0.0 {
					verdict = direction_verdict(true, cfg.direction)
				} else if welch_res.p_value < cfg.alpha && rel_change > cfg.min_effect_ratio
					&& abs_diff_ci.lower > 0.0 {
					verdict = direction_verdict(false, cfg.direction)
				} else if rel_change_ci.lower >= -cfg.min_effect_ratio
					&& rel_change_ci.upper <= cfg.min_effect_ratio {
					verdict = .no_change
				} else {
					verdict = .inconclusive
					reason = .high_noise_ci_spans_threshold
				}
			}
			.mann_whitney_and_threshold {
				if mw_res.p_value < cfg.alpha && math.abs(rel_change) > cfg.min_effect_ratio {
					if abs_diff < 0.0 && mw_res.cliffs_delta < 0.0 {
						verdict = direction_verdict(true, cfg.direction)
					} else if abs_diff > 0.0 && mw_res.cliffs_delta > 0.0 {
						verdict = direction_verdict(false, cfg.direction)
					} else {
						verdict = .inconclusive
						reason = .conflicting_signals
					}
				} else if mw_res.p_value < cfg.alpha && ((abs_diff < 0.0
					&& mw_res.cliffs_delta > 0.0) || (abs_diff > 0.0 && mw_res.cliffs_delta < 0.0)) {
					verdict = .inconclusive
					reason = .conflicting_signals
				} else {
					verdict = .inconclusive
					reason = .not_significant_no_equivalence_bound
				}
			}
			.conservative_all {
				if !has_rel_change_ci {
					verdict = .inconclusive
					reason = .zero_baseline
				} else {
					ci_neg := rel_change_ci.upper < -cfg.min_effect_ratio
					ci_pos := rel_change_ci.lower > cfg.min_effect_ratio
					mw_neg := mw_res.p_value < cfg.alpha && mw_res.cliffs_delta < 0.0
					mw_pos := mw_res.p_value < cfg.alpha && mw_res.cliffs_delta > 0.0
					welch_neg := if cfg.estimator == .mean {
						welch_res.p_value < cfg.alpha && abs_diff < 0.0
					} else {
						true
					}
					welch_pos := if cfg.estimator == .mean {
						welch_res.p_value < cfg.alpha && abs_diff > 0.0
					} else {
						true
					}
					if ci_neg && mw_neg && welch_neg {
						verdict = direction_verdict(true, cfg.direction)
					} else if ci_pos && mw_pos && welch_pos {
						verdict = direction_verdict(false, cfg.direction)
					} else if rel_change_ci.lower >= -cfg.min_effect_ratio
						&& rel_change_ci.upper <= cfg.min_effect_ratio {
						verdict = .no_change
					} else if ci_neg || ci_pos {
						verdict = .inconclusive
						reason = .conflicting_signals
					} else {
						verdict = .inconclusive
						reason = .high_noise_ci_spans_threshold
					}
				}
			}
			.unset {}
		}
	}

	return ComparisonStats{
		verdict:                   verdict
		inconclusive_reason:       reason
		direction:                 cfg.direction
		estimator:                 cfg.estimator
		confidence_level:          conf_level
		baseline_summary:          base_sum
		candidate_summary:         cand_sum
		baseline_estimate:         base_est
		candidate_estimate:        cand_est
		abs_diff:                  abs_diff
		rel_change:                rel_change
		has_rel_change:            has_rel_change
		speedup:                   speedup
		has_speedup:               has_speedup
		abs_diff_ci:               abs_diff_ci
		rel_change_ci:             rel_change_ci
		has_rel_change_ci:         has_rel_change_ci
		undefined_bootstrap_count: undefined_boot
		welch:                     welch_res
		mann_whitney:              mw_res
		valid:                     true
	}
}
