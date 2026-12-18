module analysis

import base.errors
import check
import kernels.random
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
	if total_samples > 0 && u64(resamples) > max_bootstrap_work / total_samples {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'bootstrap work exceeds max_bootstrap_work')
	}
}

fn bootstrap_two_band_sum(samples []f64, mut rng random.Rng) !TwoBandSum {
	split := math.ldexp(1.0, -500)
	mut tb := TwoBandSum{
		n: samples.len
	}
	n_u64 := u64(samples.len)
	for _ in 0 .. samples.len {
		idx := int(rng.next_u64_bounded(n_u64)!)
		x := samples[idx]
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

fn bootstrap_median_draw(samples []f64, method QuantileMethod, mut draw []f64, mut rng random.Rng) !f64 {
	n_u64 := u64(samples.len)
	for i := 0; i < samples.len; i++ {
		idx := int(rng.next_u64_bounded(n_u64)!)
		draw[i] = samples[idx]
	}
	return select_single_quantile_inplace(mut draw, 0.5, method)
}

// confidence_interval computes a confidence interval for the mean or median of samples.
pub fn confidence_interval(samples []f64, level f64, estimator EstimatorKind, method CiMethod, seed check.Seed, resamples int) !ConfidenceInterval {
	if !math.is_finite(level) || level <= 0.5 || level >= 1.0 {
		return errors.new_literal(err_invalid_confidence, .invalid_input, 'confidence level must be in (0.5, 1.0)')
	}
	alpha := 1.0 - level
	if alpha <= 0.0 || (0.5 * alpha) <= 0.0 || (1.0 - 0.5 * alpha) >= 1.0 {
		return errors.new_literal(err_invalid_confidence, .invalid_input, 'confidence level tail probability is not representable')
	}
	if estimator == .unset || method == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'unset estimator or ci method')
	}
	validate_samples(samples, 2)!

	if method == .student_t {
		if estimator != .mean || seed.is_valid() || resamples != 0 {
			return errors.new_literal(err_invalid_config, .invalid_input, 'student_t ci requires mean, invalid seed, and resamples == 0')
		}
		min_v, max_v, max_abs := scan_bounds(samples)
		scale_exp := choose_scale_exp(max_abs)
		mean_tb := two_band_sum_samples(samples)
		mean_val := two_band_mean_to_f64_clamped(mean_tb, min_v, max_v)!
		if min_v == max_v {
			return ConfidenceInterval{
				estimate:         mean_val
				lower:            mean_val
				upper:            mean_val
				confidence_level: level
				method:           .student_t
				valid:            true
			}
		}
		mean_hi, mean_lo := exact_mean_hi_lo_scaled(samples, scale_exp)
		std_dev_s, _, _ := accurate_sample_std_and_var(samples, mean_hi, mean_lo, scale_exp)!
		se_s := std_dev_s / math.sqrt(f64(samples.len))
		t_crit := -student_t_critical(0.5 * alpha, f64(samples.len - 1))!
		margin_s := t_crit * se_s
		lower, lo_ok := two_band_mean_add_scaled_f64(mean_tb, -margin_s, scale_exp)
		upper, hi_ok := two_band_mean_add_scaled_f64(mean_tb, margin_s, scale_exp)
		if !math.is_finite(margin_s) || !lo_ok || !hi_ok {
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
	mut sample_min := 0.0
	mut sample_max := 0.0
	if estimator == .mean {
		sample_min, sample_max, _ = scan_bounds(samples)
		mean_tb := two_band_sum_samples(samples)
		est = two_band_mean_to_f64_clamped(mean_tb, sample_min, sample_max)!
	} else {
		mut work := alloc_f64_buf(samples.len)!
		defer {
			unsafe { work.free() }
		}
		for i := 0; i < samples.len; i++ {
			work[i] = samples[i]
		}
		est = select_single_quantile_inplace(mut work, 0.5, .linear_r7)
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
			tb_r := bootstrap_two_band_sum(samples, mut rng)!
			two_band_mean_to_f64_clamped(tb_r, sample_min, sample_max)!
		} else {
			// Percentile bootstrap CI uses linear_r7 by convention when no QuantileMethod is specified.
			bootstrap_median_draw(samples, .linear_r7, mut draw, mut rng)!
		}
		if !math.is_finite(est_r) {
			return errors.new_literal(err_overflow, .invalid_input, 'bootstrap replicate overflow')
		}
		boot_ests[r] = est_r
	}
	// Percentile CI endpoints use linear_r7 interpolation.
	lower, upper := select_two_quantiles_inplace(mut boot_ests, 0.5 * alpha, 1.0 - 0.5 * alpha,
		.linear_r7)!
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

struct WelchInternal {
	res      WelchTestResult
	se_val   f64
	se_exp   int
	base_pos bool
}

// welch_t_test_internal computes Welch's t-test with exact two-band mean differences
// and scaled variance normalization, avoiding premature unscaling or subnormal
// cancellation loss across [-1e308, 1e308] and down to 2^-1074.
fn welch_t_test_internal(baseline []f64, candidate []f64) !WelchInternal {
	validate_samples(baseline, 2)!
	validate_samples(candidate, 2)!

	min_a, max_a, max_abs_a := scan_bounds(baseline)
	min_b, max_b, max_abs_b := scan_bounds(candidate)
	tb_a := two_band_sum_samples(baseline)
	tb_b := two_band_sum_samples(candidate)
	diff_num := two_band_diff_num(tb_a, tb_b)
	diff_v, _ := finalize_two_band_total(diff_num.es_hi, diff_num.es_lo)
	base_v, _ := finalize_two_band_total(tb_a.es_hi, tb_a.es_lo)
	if !math.is_finite(diff_v) || !math.is_finite(base_v) {
		return errors.new_literal(err_overflow, .invalid_input, 'welch mean difference overflow')
	}

	scale_exp := choose_pair_scale_exp(max_abs_a, max_abs_b)
	hi_a, lo_a := exact_mean_hi_lo_scaled(baseline, scale_exp)
	hi_b, lo_b := exact_mean_hi_lo_scaled(candidate, scale_exp)

	mut scale := 0.0
	for x in baseline {
		xs := if scale_exp != 0 { math.ldexp(x, scale_exp) } else { x }
		d := math.abs((xs - hi_a) - lo_a)
		if d > scale {
			scale = d
		}
	}
	for x in candidate {
		xs := if scale_exp != 0 { math.ldexp(x, scale_exp) } else { x }
		d := math.abs((xs - hi_b) - lo_b)
		if d > scale {
			scale = d
		}
	}
	if !math.is_finite(scale) {
		return errors.new_literal(err_overflow, .invalid_input, 'welch scale overflow')
	}

	if min_a == max_a && min_b == max_b {
		df_deg := f64(baseline.len) + f64(candidate.len) - 2.0
		if diff_v == 0.0 {
			return WelchInternal{
				res:      WelchTestResult{
					t_stat:     0.0
					has_t_stat: true
					df:         df_deg
					p_value:    1.0
					degenerate: true
					valid:      true
				}
				se_val:   0.0
				se_exp:   scale_exp
				base_pos: base_v > 0.0
			}
		}
		return WelchInternal{
			res:      WelchTestResult{
				t_stat:     0.0
				has_t_stat: false
				df:         df_deg
				p_value:    0.0
				degenerate: true
				valid:      true
			}
			se_val:   0.0
			se_exp:   scale_exp
			base_pos: base_v > 0.0
		}
	}
	if scale == 0.0 {
		return errors.new_literal(err_overflow, .invalid_input, 'welch scale underflow')
	}

	mut ss_a := ExactSum{}
	for x in baseline {
		xs := if scale_exp != 0 { math.ldexp(x, scale_exp) } else { x }
		u := ((xs - hi_a) - lo_a) / scale
		ss_a.add(u * u)
	}
	mut ss_b := ExactSum{}
	for x in candidate {
		xs := if scale_exp != 0 { math.ldexp(x, scale_exp) } else { x }
		u := ((xs - hi_b) - lo_b) / scale
		ss_b.add(u * u)
	}
	var_a_s := ss_a.total() / f64(baseline.len - 1)
	var_b_s := ss_b.total() / f64(candidate.len - 1)
	if !math.is_finite(var_a_s) || !math.is_finite(var_b_s) {
		return errors.new_literal(err_overflow, .invalid_input, 'welch variance overflow')
	}

	se_s, df := welch_se_and_df(var_a_s, baseline.len, var_b_s, candidate.len)!
	se_scaled := scale * se_s
	if !math.is_finite(se_scaled) {
		return errors.new_literal(err_overflow, .invalid_input, 'welch standard error overflow')
	}
	se_den, se_ok := two_band_exp_add_scaled_prod(TwoBandExp{}, se_scaled, f64(baseline.len) * f64(candidate.len),
		scale_exp)
	if !se_ok {
		return errors.new_literal(err_overflow, .invalid_input, 'welch standard error overflow')
	}
	t_stat := two_band_div_exact_f64(diff_num, se_den)
	if !math.is_finite(t_stat) {
		return errors.new_literal(err_overflow, .invalid_input, 'welch t_stat overflow')
	}
	p_value := student_t_two_sided_p(t_stat, df)!
	return WelchInternal{
		res:      WelchTestResult{
			t_stat:     t_stat
			has_t_stat: true
			df:         df
			p_value:    p_value
			degenerate: false
			valid:      true
		}
		se_val:   se_scaled
		se_exp:   scale_exp
		base_pos: base_v > 0.0
	}
}

// welch_t_test performs a two-sided Welch's t-test (candidate minus baseline orientation).
pub fn welch_t_test(baseline []f64, candidate []f64) !WelchTestResult {
	wi := welch_t_test_internal(baseline, candidate)!
	return wi.res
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
	introsort_f64(mut base_s)
	introsort_f64(mut cand_s)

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

// validate checks that all fields of cfg are explicitly set, representable, and mutually consistent.
pub fn (cfg CompareConfig) validate() ! {
	if cfg.direction !in [.lower_is_better, .higher_is_better]
		|| cfg.estimator !in [.median, .mean]
		|| cfg.decision_rule !in [.bootstrap_ci_and_threshold, .welch_and_threshold,
			.mann_whitney_and_threshold, .conservative_all]
		|| cfg.quantile_method !in [.nearest_rank, .linear_r7]
		|| cfg.outlier_policy !in [.none, .tukey_iqr, .modified_z_mad] {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid compare configuration field')
	}
	if !math.is_finite(cfg.alpha) || cfg.alpha <= 0.0 || cfg.alpha >= 0.5
		|| (1.0 - cfg.alpha) >= 1.0 || (1.0 - cfg.alpha) <= 0.5
		|| (0.5 * cfg.alpha) <= 0.0 || (1.0 - 0.5 * cfg.alpha) >= 1.0 {
		return errors.new_literal(err_invalid_confidence, .invalid_input, 'alpha must be representable in (0.0, 0.5)')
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
	cfg.validate()!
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

	mut abs_diff := cand_est - base_est
	mut rel_change := 0.0
	mut has_rel_change := false
	mut speedup := 0.0
	mut has_speedup := false
	mut mean_diff_num := TwoBandExp{}
	mut mean_base_den := TwoBandExp{}

	if cfg.estimator == .mean {
		tb_a := two_band_sum_samples(baseline)
		tb_b := two_band_sum_samples(candidate)
		mean_diff_num = two_band_diff_num(tb_a, tb_b)
		mean_base_den = two_band_scale_int(tb_a, f64(tb_b.n))
		mean_cand_den := two_band_scale_int(tb_b, f64(tb_a.n))
		abs_diff = two_band_div_scalar_exact_f64(mean_diff_num, f64(tb_a.n) * f64(tb_b.n))
		if !math.is_finite(abs_diff) {
			return errors.new_literal(err_overflow, .invalid_input, 'abs_diff overflow')
		}
		base_v, _ := finalize_two_band_total(tb_a.es_hi, tb_a.es_lo)
		cand_v, _ := finalize_two_band_total(tb_b.es_hi, tb_b.es_lo)
		if base_v > 0.0 {
			rc := two_band_div_exact_f64(mean_diff_num, mean_base_den)
			if math.is_finite(rc) {
				rel_change = rc
				has_rel_change = true
			}
		}
		if base_v > 0.0 && cand_v > 0.0 {
			sp := if cfg.direction == .lower_is_better {
				two_band_div_exact_f64(mean_base_den, mean_cand_den)
			} else {
				two_band_div_exact_f64(mean_cand_den, mean_base_den)
			}
			if math.is_finite(sp) {
				speedup = sp
				has_speedup = true
			}
		}
	} else {
		if !math.is_finite(abs_diff) {
			return errors.new_literal(err_overflow, .invalid_input, 'abs_diff overflow')
		}
		if base_est > 0.0 {
			rc := abs_diff / base_est
			if math.is_finite(rc) {
				rel_change = rc
				has_rel_change = true
			}
		}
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
	}

	all_zero := base_sum.min == 0.0 && base_sum.max == 0.0 && cand_sum.min == 0.0
		&& cand_sum.max == 0.0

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
		wi := welch_t_test_internal(baseline, candidate)!
		welch_res = wi.res
		if cfg.decision_rule == .welch_and_threshold {
			mut margin_s := 0.0
			if !welch_res.degenerate {
				t_crit := -student_t_critical(0.5 * cfg.alpha, welch_res.df)!
				margin_s = t_crit * wi.se_val
			}
			nn := f64(baseline.len) * f64(candidate.len)
			lo_num, lo_ok := two_band_exp_add_scaled_prod(mean_diff_num, -margin_s, nn,
				wi.se_exp)
			hi_num, hi_ok := two_band_exp_add_scaled_prod(mean_diff_num, margin_s, nn,
				wi.se_exp)
			abs_est := abs_diff
			abs_lo := if lo_ok { two_band_div_scalar_exact_f64(lo_num, nn) } else { math.nan() }
			abs_hi := if hi_ok { two_band_div_scalar_exact_f64(hi_num, nn) } else { math.nan() }
			if math.is_finite(margin_s) && lo_ok && hi_ok && math.is_finite(abs_est)
				&& math.is_finite(abs_lo) && math.is_finite(abs_hi) {
				abs_diff_ci = ConfidenceInterval{
					estimate:         abs_est
					lower:            abs_lo
					upper:            abs_hi
					confidence_level: conf_level
					method:           .student_t
					valid:            true
				}
				if has_rel_change && wi.base_pos {
					rel_est := rel_change
					rel_lo := if margin_s == 0.0 {
						rel_est
					} else {
						two_band_div_exact_f64(lo_num, mean_base_den)
					}
					rel_hi := if margin_s == 0.0 {
						rel_est
					} else {
						two_band_div_exact_f64(hi_num, mean_base_den)
					}
					if math.is_finite(rel_est) && math.is_finite(rel_lo) && math.is_finite(rel_hi) {
						rel_change_ci = ConfidenceInterval{
							estimate:         rel_est
							lower:            rel_lo
							upper:            rel_hi
							confidence_level: conf_level
							method:           .student_t
							valid:            true
						}
						has_rel_change_ci = true
					}
				}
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
			mut d := 0.0
			mut rel_r := 0.0
			mut rel_ok := false
			if cfg.estimator == .mean {
				tb_b := bootstrap_two_band_sum(baseline, mut rng_b)!
				tb_c := bootstrap_two_band_sum(candidate, mut rng_c)!
				d_num := two_band_diff_num(tb_b, tb_c)
				d = two_band_div_scalar_exact_f64(d_num, f64(tb_b.n) * f64(tb_c.n))
				eb_v, _ := finalize_two_band_total(tb_b.es_hi, tb_b.es_lo)
				if math.is_finite(d) && eb_v > 0.0 {
					b_den := two_band_scale_int(tb_b, f64(tb_c.n))
					rc := two_band_div_exact_f64(d_num, b_den)
					if math.is_finite(rc) {
						rel_r = rc
						rel_ok = true
					}
				}
			} else {
				eb := bootstrap_median_draw(baseline, cfg.quantile_method, mut draw_b, mut
					rng_b)!
				ec := bootstrap_median_draw(candidate, cfg.quantile_method, mut draw_c, mut
					rng_c)!
				d = ec - eb
				if math.is_finite(d) && eb > 0.0 && math.is_finite(d / eb) {
					rel_r = d / eb
					rel_ok = true
				}
			}
			if !math.is_finite(d) {
				abs_valid = false
				undefined_boot++
				boot_abs[r] = 0.0
				continue
			}
			boot_abs[r] = d
			if !rel_ok {
				undefined_boot++
			} else {
				boot_rel[r] = rel_r
			}
		}
		if abs_valid {
			abs_lo, abs_hi := select_two_quantiles_inplace(mut boot_abs, 0.5 * cfg.alpha,
				1.0 - 0.5 * cfg.alpha, .linear_r7)!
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
			rel_lo, rel_hi := select_two_quantiles_inplace(mut boot_rel, 0.5 * cfg.alpha,
				1.0 - 0.5 * cfg.alpha, .linear_r7)!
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
				} else if welch_res.p_value < cfg.alpha
					&& rel_change_ci.estimate < -cfg.min_effect_ratio && rel_change_ci.upper < 0.0 {
					verdict = direction_verdict(true, cfg.direction)
				} else if welch_res.p_value < cfg.alpha
					&& rel_change_ci.estimate > cfg.min_effect_ratio && rel_change_ci.lower > 0.0 {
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
						welch_res.p_value < cfg.alpha
							&& (if welch_res.has_t_stat {
								welch_res.t_stat < 0.0
							} else {
								rel_change < 0.0
							})
					} else {
						true
					}
					welch_pos := if cfg.estimator == .mean {
						welch_res.p_value < cfg.alpha
							&& (if welch_res.has_t_stat {
								welch_res.t_stat > 0.0
							} else {
								rel_change > 0.0
							})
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

pub enum PairedRatioEstimator {
	unset
	geometric_mean_of_ratios
	median_of_ratios
	ratio_of_medians
	ratio_of_means
}

pub enum RatioIntervalSemantics {
	unset
	two_sided_equal_tailed
	one_sided_alpha
}

pub struct PairedRatioConfig {
pub:
	direction           OptimizationDirection
	estimator           PairedRatioEstimator
	interval_semantics  RatioIntervalSemantics
	quantile_method     QuantileMethod
	alpha               f64
	min_effect_ratio    f64
	min_samples         int
	bootstrap_seed      check.Seed
	bootstrap_resamples int
}

pub struct PairedRatioResult {
pub:
	verdict               Verdict
	inconclusive_reason   InconclusiveReason
	direction             OptimizationDirection
	estimator             PairedRatioEstimator
	interval_semantics    RatioIntervalSemantics
	pair_count            int
	alpha                 f64
	confidence_level      f64
	ratio_estimate        f64
	rel_change            f64
	speedup               f64
	has_interval          bool
	two_sided_ci          ConfidenceInterval
	one_sided_lower_bound f64
	one_sided_upper_bound f64
	decision_lower_bound  f64
	decision_upper_bound  f64
	valid                 bool
}

fn validate_paired_ratio_config(cfg PairedRatioConfig) ! {
	if cfg.direction !in [.lower_is_better, .higher_is_better]
		|| cfg.estimator !in [.geometric_mean_of_ratios, .median_of_ratios, .ratio_of_medians,
			.ratio_of_means]
		|| cfg.interval_semantics !in [.two_sided_equal_tailed, .one_sided_alpha]
		|| cfg.quantile_method !in [.nearest_rank, .linear_r7] {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid paired ratio configuration field')
	}
	if !math.is_finite(cfg.alpha) || cfg.alpha <= 0.0 || cfg.alpha >= 0.5
		|| (1.0 - cfg.alpha) >= 1.0 || (1.0 - cfg.alpha) <= 0.5
		|| (0.5 * cfg.alpha) <= 0.0 || (1.0 - 0.5 * cfg.alpha) >= 1.0 {
		return errors.new_literal(err_invalid_confidence, .invalid_input, 'alpha must be representable in (0.0, 0.5)')
	}
	if !math.is_finite(cfg.min_effect_ratio) || cfg.min_effect_ratio < 0.0
		|| cfg.min_effect_ratio >= 1.0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'min_effect_ratio must be finite in [0.0, 1.0)')
	}
	if cfg.min_samples < 2 || cfg.min_samples > max_analysis_samples {
		return errors.new_literal(err_invalid_config, .invalid_input, 'min_samples must be in [2, max_analysis_samples]')
	}
	if cfg.bootstrap_resamples > max_bootstrap_resamples {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'bootstrap resamples exceed max_bootstrap_resamples')
	}
	if !cfg.bootstrap_seed.is_valid() || cfg.bootstrap_resamples < 100 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'paired ratio bootstrap requires valid seed and resamples >= 100')
	}
}

fn validate_paired_positive_samples(baseline []f64, candidate []f64) ! {
	if baseline.len == 0 || candidate.len == 0 {
		return errors.new_literal(err_empty_samples, .invalid_input, 'paired samples must not be empty')
	}
	if baseline.len != candidate.len {
		return errors.new_literal(err_length_mismatch, .invalid_input, 'baseline and candidate must have identical length')
	}
	if baseline.len > max_analysis_samples {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'paired samples exceed max_analysis_samples')
	}
	if baseline.len < 2 {
		return errors.new_literal(err_insufficient_samples, .invalid_input, 'paired ratio comparison requires at least 2 pairs')
	}
	for i := 0; i < baseline.len; i++ {
		a := baseline[i]
		b := candidate[i]
		if !math.is_finite(a) || !math.is_finite(b) {
			return errors.new_literal(err_nan_or_inf, .invalid_input, 'non-finite paired sample value')
		}
		if a <= 0.0 || b <= 0.0 {
			return errors.new_literal(err_non_positive_sample, .invalid_input, 'paired ratio samples must be strictly positive')
		}
	}
}

fn safe_log_ratio(base f64, cand f64) !f64 {
	if base == cand {
		return 0.0
	}
	r := cand / base
	lr := if math.is_finite(r) && r > 0.0 {
		math.log(r)
	} else {
		math.log(cand) - math.log(base)
	}
	if !math.is_finite(lr) {
		return errors.new_literal(err_overflow, .invalid_input, 'paired log-ratio overflow')
	}
	return lr
}

fn neumaier_mean_slice(values []f64) !f64 {
	mut sum := 0.0
	mut comp := 0.0
	for x in values {
		t := sum + x
		if math.abs(sum) >= math.abs(x) {
			comp += (sum - t) + x
		} else {
			comp += (x - t) + sum
		}
		sum = t
	}
	val := (sum + comp) / f64(values.len)
	if !math.is_finite(val) {
		return errors.new_literal(err_overflow, .invalid_input, 'paired ratio mean overflow')
	}
	return val
}

fn scaled_ratio_of_means_slice(baseline []f64, candidate []f64) !f64 {
	mut max_a := baseline[0]
	mut max_b := candidate[0]
	for i := 1; i < baseline.len; i++ {
		if baseline[i] > max_a {
			max_a = baseline[i]
		}
		if candidate[i] > max_b {
			max_b = candidate[i]
		}
	}
	mut sum_a := 0.0
	mut comp_a := 0.0
	mut sum_b := 0.0
	mut comp_b := 0.0
	for i := 0; i < baseline.len; i++ {
		xa := baseline[i] / max_a
		ta := sum_a + xa
		if math.abs(sum_a) >= math.abs(xa) {
			comp_a += (sum_a - ta) + xa
		} else {
			comp_a += (xa - ta) + sum_a
		}
		sum_a = ta

		xb := candidate[i] / max_b
		tb := sum_b + xb
		if math.abs(sum_b) >= math.abs(xb) {
			comp_b += (sum_b - tb) + xb
		} else {
			comp_b += (xb - tb) + sum_b
		}
		sum_b = tb
	}
	sa := sum_a + comp_a
	sb := sum_b + comp_b
	if !math.is_finite(sa) || sa <= 0.0 || !math.is_finite(sb) || sb <= 0.0 {
		return errors.new_literal(err_overflow, .invalid_input, 'paired scaled sum overflow')
	}
	scale_ratio := max_b / max_a
	mut est := 0.0
	if math.is_finite(scale_ratio) && scale_ratio > 0.0 {
		est = (sb / sa) * scale_ratio
	} else {
		est = math.exp((math.log(sb) - math.log(sa)) + (math.log(max_b) - math.log(max_a)))
	}
	if !math.is_finite(est) || est <= 0.0 {
		return errors.new_literal(err_overflow, .invalid_input, 'paired ratio of means overflow')
	}
	return est
}

fn paired_ratio_draw(baseline []f64, candidate []f64, precomp []f64, estimator PairedRatioEstimator, qmethod QuantileMethod, mut draw_a []f64, mut draw_b []f64, mut draw_idx []int, mut rng random.Rng) !f64 {
	n := baseline.len
	n_u64 := u64(n)
	match estimator {
		.geometric_mean_of_ratios {
			mut sum := 0.0
			mut comp := 0.0
			for _ in 0 .. n {
				idx := int(rng.next_u64_bounded(n_u64)!)
				x := precomp[idx]
				t := sum + x
				if math.abs(sum) >= math.abs(x) {
					comp += (sum - t) + x
				} else {
					comp += (x - t) + sum
				}
				sum = t
			}
			mean_lr := (sum + comp) / f64(n)
			est := math.exp(mean_lr)
			if !math.is_finite(est) || est <= 0.0 {
				return errors.new_literal(err_overflow, .invalid_input, 'paired geometric mean ratio overflow')
			}
			return est
		}
		.median_of_ratios {
			for i := 0; i < n; i++ {
				idx := int(rng.next_u64_bounded(n_u64)!)
				draw_a[i] = precomp[idx]
			}
			est := select_single_quantile_inplace(mut draw_a, 0.5, qmethod)
			if !math.is_finite(est) || est <= 0.0 {
				return errors.new_literal(err_overflow, .invalid_input, 'paired median ratio overflow')
			}
			return est
		}
		.ratio_of_medians {
			for i := 0; i < n; i++ {
				idx := int(rng.next_u64_bounded(n_u64)!)
				draw_a[i] = baseline[idx]
				draw_b[i] = candidate[idx]
			}
			med_a := select_single_quantile_inplace(mut draw_a, 0.5, qmethod)
			med_b := select_single_quantile_inplace(mut draw_b, 0.5, qmethod)
			if !math.is_finite(med_a) || med_a <= 0.0 || !math.is_finite(med_b) || med_b <= 0.0 {
				return errors.new_literal(err_overflow, .invalid_input, 'paired median overflow')
			}
			est := med_b / med_a
			if !math.is_finite(est) || est <= 0.0 {
				return errors.new_literal(err_overflow, .invalid_input, 'paired ratio of medians overflow')
			}
			return est
		}
		.ratio_of_means {
			mut max_a := 0.0
			mut max_b := 0.0
			for i := 0; i < n; i++ {
				idx := int(rng.next_u64_bounded(n_u64)!)
				draw_idx[i] = idx
				a := baseline[idx]
				b := candidate[idx]
				if i == 0 || a > max_a {
					max_a = a
				}
				if i == 0 || b > max_b {
					max_b = b
				}
			}
			mut sum_a := 0.0
			mut comp_a := 0.0
			mut sum_b := 0.0
			mut comp_b := 0.0
			for i := 0; i < n; i++ {
				idx := draw_idx[i]
				xa := baseline[idx] / max_a
				ta := sum_a + xa
				if math.abs(sum_a) >= math.abs(xa) {
					comp_a += (sum_a - ta) + xa
				} else {
					comp_a += (xa - ta) + sum_a
				}
				sum_a = ta

				xb := candidate[idx] / max_b
				tb := sum_b + xb
				if math.abs(sum_b) >= math.abs(xb) {
					comp_b += (sum_b - tb) + xb
				} else {
					comp_b += (xb - tb) + sum_b
				}
				sum_b = tb
			}
			sa := sum_a + comp_a
			sb := sum_b + comp_b
			if !math.is_finite(sa) || sa <= 0.0 || !math.is_finite(sb) || sb <= 0.0 {
				return errors.new_literal(err_overflow, .invalid_input, 'paired mean overflow')
			}
			scale_ratio := max_b / max_a
			mut est := 0.0
			if math.is_finite(scale_ratio) && scale_ratio > 0.0 {
				est = (sb / sa) * scale_ratio
			} else {
				est = math.exp((math.log(sb) - math.log(sa)) + (math.log(max_b) - math.log(max_a)))
			}
			if !math.is_finite(est) || est <= 0.0 {
				return errors.new_literal(err_overflow, .invalid_input, 'paired ratio of means overflow')
			}
			return est
		}
		.unset {
			return errors.new_literal(err_invalid_config, .invalid_input, 'unset paired ratio estimator')
		}
	}
}

// compare_paired_ratios performs deterministic paired bootstrap analysis of candidate/baseline ratios (B/A)
// over strictly positive aligned pairs, reporting both two-sided (1-alpha) equal-tailed CI and one-sided (1-alpha) bounds.
pub fn compare_paired_ratios(baseline []f64, candidate []f64, cfg PairedRatioConfig) !PairedRatioResult {
	validate_paired_ratio_config(cfg)!
	validate_paired_positive_samples(baseline, candidate)!
	n := baseline.len
	validate_bootstrap_params(cfg.bootstrap_seed, cfg.bootstrap_resamples, u64(n) * u64(2))!

	need_precomp := cfg.estimator == .geometric_mean_of_ratios
		|| cfg.estimator == .median_of_ratios
	mut precomp := if need_precomp {
		alloc_f64_buf(n)!
	} else {
		[]f64{}
	}
	defer {
		if precomp.len > 0 {
			unsafe { precomp.free() }
		}
	}

	if cfg.estimator == .geometric_mean_of_ratios {
		for i := 0; i < n; i++ {
			precomp[i] = safe_log_ratio(baseline[i], candidate[i])!
		}
	} else if cfg.estimator == .median_of_ratios {
		for i := 0; i < n; i++ {
			r := candidate[i] / baseline[i]
			if !math.is_finite(r) || r <= 0.0 {
				return errors.new_literal(err_overflow, .invalid_input, 'paired ratio overflow or underflow')
			}
			precomp[i] = r
		}
	}

	need_draw_a := cfg.estimator == .median_of_ratios || cfg.estimator == .ratio_of_medians
	need_draw_b := cfg.estimator == .ratio_of_medians
	need_draw_idx := cfg.estimator == .ratio_of_means
	mut draw_a := if need_draw_a { alloc_f64_buf(n)! } else { []f64{} }
	defer {
		if draw_a.len > 0 {
			unsafe { draw_a.free() }
		}
	}
	mut draw_b := if need_draw_b { alloc_f64_buf(n)! } else { []f64{} }
	defer {
		if draw_b.len > 0 {
			unsafe { draw_b.free() }
		}
	}
	mut draw_idx := if need_draw_idx { alloc_int_buf(n)! } else { []int{} }
	defer {
		if draw_idx.len > 0 {
			unsafe { draw_idx.free() }
		}
	}

	mut ratio_est := 0.0
	match cfg.estimator {
		.geometric_mean_of_ratios {
			mean_lr := neumaier_mean_slice(precomp)!
			ratio_est = math.exp(mean_lr)
		}
		.median_of_ratios {
			for i := 0; i < n; i++ {
				draw_a[i] = precomp[i]
			}
			ratio_est = select_single_quantile_inplace(mut draw_a, 0.5, cfg.quantile_method)
		}
		.ratio_of_medians {
			for i := 0; i < n; i++ {
				draw_a[i] = baseline[i]
				draw_b[i] = candidate[i]
			}
			med_a := select_single_quantile_inplace(mut draw_a, 0.5, cfg.quantile_method)
			med_b := select_single_quantile_inplace(mut draw_b, 0.5, cfg.quantile_method)
			if !math.is_finite(med_a) || med_a <= 0.0 || !math.is_finite(med_b) || med_b <= 0.0 {
				return errors.new_literal(err_overflow, .invalid_input, 'paired median point estimate overflow')
			}
			ratio_est = med_b / med_a
		}
		.ratio_of_means {
			ratio_est = scaled_ratio_of_means_slice(baseline, candidate)!
		}
		.unset {
			return errors.new_literal(err_invalid_config, .invalid_input, 'unset paired ratio estimator')
		}
	}
	if !math.is_finite(ratio_est) || ratio_est <= 0.0 {
		return errors.new_literal(err_overflow, .invalid_input, 'paired ratio estimate overflow')
	}
	rel_change := ratio_est - 1.0
	speedup := if cfg.direction == .lower_is_better { 1.0 / ratio_est } else { ratio_est }
	if !math.is_finite(rel_change) || !math.is_finite(speedup) || speedup <= 0.0 {
		return errors.new_literal(err_overflow, .invalid_input, 'paired ratio derived metric overflow')
	}

	conf_level := 1.0 - cfg.alpha
	if n < cfg.min_samples {
		return PairedRatioResult{
			verdict:             .inconclusive
			inconclusive_reason: .insufficient_samples
			direction:           cfg.direction
			estimator:           cfg.estimator
			interval_semantics:  cfg.interval_semantics
			pair_count:          n
			alpha:               cfg.alpha
			confidence_level:    conf_level
			ratio_estimate:      ratio_est
			rel_change:          rel_change
			speedup:             speedup
			has_interval:        false
			valid:               true
		}
	}

	mut boot_ratios := alloc_f64_buf(cfg.bootstrap_resamples)!
	defer {
		unsafe { boot_ratios.free() }
	}
	mut rng := cfg.bootstrap_seed.rng()!
	for r := 0; r < cfg.bootstrap_resamples; r++ {
		boot_ratios[r] = paired_ratio_draw(baseline, candidate, precomp, cfg.estimator,
			cfg.quantile_method, mut draw_a, mut draw_b, mut draw_idx, mut rng)!
	}

	two_lo, one_lo, one_hi, two_hi := select_four_quantiles_inplace(mut boot_ratios,
		0.5 * cfg.alpha, cfg.alpha, 1.0 - cfg.alpha, 1.0 - 0.5 * cfg.alpha, .linear_r7)!
	if !math.is_finite(two_lo) || two_lo <= 0.0 || !math.is_finite(two_hi) || two_hi <= 0.0
		|| !math.is_finite(one_lo) || one_lo <= 0.0 || !math.is_finite(one_hi) || one_hi <= 0.0 {
		return errors.new_literal(err_overflow, .invalid_input, 'paired ratio bootstrap interval overflow')
	}

	two_sided_ci := ConfidenceInterval{
		estimate:         ratio_est
		lower:            two_lo
		upper:            two_hi
		confidence_level: conf_level
		method:           .bootstrap_percentile
		valid:            true
	}
	dec_lo := if cfg.interval_semantics == .two_sided_equal_tailed { two_lo } else { one_lo }
	dec_hi := if cfg.interval_semantics == .two_sided_equal_tailed { two_hi } else { one_hi }

	lower_thresh := 1.0 - cfg.min_effect_ratio
	upper_thresh := 1.0 + cfg.min_effect_ratio

	mut verdict := Verdict.inconclusive
	mut reason := InconclusiveReason.none
	if dec_hi < lower_thresh {
		verdict = direction_verdict(true, cfg.direction)
	} else if dec_lo > upper_thresh {
		verdict = direction_verdict(false, cfg.direction)
	} else if dec_lo >= lower_thresh && dec_hi <= upper_thresh {
		verdict = .no_change
	} else {
		verdict = .inconclusive
		reason = .high_noise_ci_spans_threshold
	}

	return PairedRatioResult{
		verdict:               verdict
		inconclusive_reason:   reason
		direction:             cfg.direction
		estimator:             cfg.estimator
		interval_semantics:    cfg.interval_semantics
		pair_count:            n
		alpha:                 cfg.alpha
		confidence_level:      conf_level
		ratio_estimate:        ratio_est
		rel_change:            rel_change
		speedup:               speedup
		has_interval:          true
		two_sided_ci:          two_sided_ci
		one_sided_lower_bound: one_lo
		one_sided_upper_bound: one_hi
		decision_lower_bound:  dec_lo
		decision_upper_bound:  dec_hi
		valid:                 true
	}
}

pub struct HolmConfig {
pub:
	alpha            f64
	min_effect_ratio f64
}

pub struct HolmEntry {
pub:
	original_index          int
	sorted_rank             int
	raw_p_value             f64
	adjusted_p_value        f64
	statistically_rejected  bool
	has_effect              bool
	abs_rel_change          f64
	practically_relevant    bool
	practically_significant bool
	valid                   bool
}

pub struct HolmSummary {
pub:
	family_size                   int
	alpha                         f64
	has_effects                   bool
	min_effect_ratio              f64
	statistically_rejected_count  int
	practically_significant_count int
	valid                         bool
}

fn holm_idx_less(p_values []f64, a int, b int) bool {
	pa := p_values[a]
	pb := p_values[b]
	if pa < pb {
		return true
	}
	if pa > pb {
		return false
	}
	return a < b
}

fn sift_down_holm_idx(p_values []f64, mut order []int, start int, end int) {
	mut root := start
	for {
		left := 2 * root + 1
		if left > end {
			break
		}
		mut swap_idx := root
		if holm_idx_less(p_values, order[swap_idx], order[left]) {
			swap_idx = left
		}
		right := left + 1
		if right <= end && holm_idx_less(p_values, order[swap_idx], order[right]) {
			swap_idx = right
		}
		if swap_idx == root {
			break
		}
		tmp := order[root]
		order[root] = order[swap_idx]
		order[swap_idx] = tmp
		root = swap_idx
	}
}

fn heapsort_holm_idx(p_values []f64, mut order []int) {
	n := order.len
	if n <= 1 {
		return
	}
	mut start := (n - 2) / 2
	for start >= 0 {
		sift_down_holm_idx(p_values, mut order, start, n - 1)
		if start == 0 {
			break
		}
		start--
	}
	mut end := n - 1
	for end > 0 {
		tmp := order[0]
		order[0] = order[end]
		order[end] = tmp
		end--
		sift_down_holm_idx(p_values, mut order, 0, end)
	}
}

fn holm_bonferroni_core(p_values []f64, rel_changes []f64, has_effects bool, alpha f64, min_effect_ratio f64, mut dst []HolmEntry) !HolmSummary {
	if !math.is_finite(alpha) || alpha <= 0.0 || alpha >= 0.5 {
		return errors.new_literal(err_invalid_confidence, .invalid_input, 'alpha must be in (0.0, 0.5)')
	}
	if has_effects && (!math.is_finite(min_effect_ratio) || min_effect_ratio < 0.0) {
		return errors.new_literal(err_invalid_config, .invalid_input, 'min_effect_ratio must be finite >= 0.0')
	}
	m := p_values.len
	if m == 0 {
		return errors.new_literal(err_empty_samples, .invalid_input, 'p_values must not be empty')
	}
	if m > max_analysis_samples {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'p_values exceed max_analysis_samples')
	}
	if has_effects && rel_changes.len != m {
		return errors.new_literal(err_length_mismatch, .invalid_input, 'rel_changes length must match p_values length')
	}
	if dst.len < m {
		return errors.new_literal(err_buffer_too_small, .invalid_input, 'destination buffer smaller than p_values')
	}
	for i := 0; i < m; i++ {
		p := p_values[i]
		if !math.is_finite(p) {
			return errors.new_literal(err_nan_or_inf, .invalid_input, 'non-finite p-value')
		}
		if p < 0.0 || p > 1.0 {
			return errors.new_literal(err_invalid_p_value, .invalid_input, 'p-value must be in [0.0, 1.0]')
		}
		if has_effects && !math.is_finite(rel_changes[i]) {
			return errors.new_literal(err_nan_or_inf, .invalid_input, 'non-finite relative change')
		}
	}

	mut order := alloc_int_buf(m)!
	defer {
		unsafe { order.free() }
	}
	for i := 0; i < m; i++ {
		order[i] = i
	}
	heapsort_holm_idx(p_values, mut order)

	mut running_max := 0.0
	mut stat_rej_count := 0
	mut prac_sig_count := 0

	for k := 0; k < m; k++ {
		orig := order[k]
		raw_p := if p_values[orig] == 0.0 { 0.0 } else { p_values[orig] }
		mut adj := f64(m - k) * raw_p
		if adj < running_max {
			adj = running_max
		}
		if adj > 1.0 {
			adj = 1.0
		}
		running_max = adj

		stat_rej := adj < alpha
		if stat_rej {
			stat_rej_count++
		}
		mut abs_rc := 0.0
		mut prac_rel := false
		mut prac_sig := false
		if has_effects {
			abs_rc = math.abs(rel_changes[orig])
			prac_rel = abs_rc > min_effect_ratio
			prac_sig = stat_rej && prac_rel
			if prac_sig {
				prac_sig_count++
			}
		}

		dst[orig] = HolmEntry{
			original_index:          orig
			sorted_rank:             k
			raw_p_value:             raw_p
			adjusted_p_value:        adj
			statistically_rejected:  stat_rej
			has_effect:              has_effects
			abs_rel_change:          abs_rc
			practically_relevant:    prac_rel
			practically_significant: prac_sig
			valid:                   true
		}
	}

	return HolmSummary{
		family_size:                   m
		alpha:                         alpha
		has_effects:                   has_effects
		min_effect_ratio:              if has_effects { min_effect_ratio } else { 0.0 }
		statistically_rejected_count:  stat_rej_count
		practically_significant_count: prac_sig_count
		valid:                         true
	}
}

// holm_bonferroni_into applies step-down Holm-Bonferroni multiple-testing correction
// across all m hypotheses (zero-based k, monotone cumulative max, clamped to 1.0),
// writing results back at original indices into dst atomically.
pub fn holm_bonferroni_into(p_values []f64, alpha f64, mut dst []HolmEntry) !HolmSummary {
	return holm_bonferroni_core(p_values, []f64{}, false, alpha, 0.0, mut dst)
}

// holm_bonferroni_with_effects_into applies Holm-Bonferroni correction across the full family m
// and separately evaluates practical effect significance (|rel_changes[i]| > min_effect_ratio)
// without shrinking m. Pass signed relative changes (B/A - 1, e.g. PairedRatioResult.rel_change),
// never raw B/A ratios.
pub fn holm_bonferroni_with_effects_into(p_values []f64, rel_changes []f64, cfg HolmConfig, mut dst []HolmEntry) !HolmSummary {
	return holm_bonferroni_core(p_values, rel_changes, true, cfg.alpha, cfg.min_effect_ratio, mut
		dst)
}
