module analysis

import base.errors
import check
import math

fn assert_err_code(err IError, expected int) {
	assert err.code() == expected
	errors.destroy_error(err)
}

fn test_quantile_methods_distinguished() {
	s := [0.0, 10.0]
	defer {
		unsafe { s.free() }
	}
	q_r7 := quantile_sorted(s, 0.25, .linear_r7) or { panic(err.msg()) }
	q_nr := quantile_sorted(s, 0.25, .nearest_rank) or { panic(err.msg()) }
	assert math.abs(q_r7 - 2.5) < 1e-12
	assert math.abs(q_nr - 0.0) < 1e-12

	// Overflow-safe linear_r7 interpolation when hi - lo overflows f64.
	huge := [-1e308, 1e308]
	defer {
		unsafe { huge.free() }
	}
	q_huge := quantile_sorted(huge, 0.5, .linear_r7) or { panic(err.msg()) }
	assert math.is_finite(q_huge)
	assert math.abs(q_huge) < 1e295
}

fn test_quantile_sorted_negatives() {
	s12 := [1.0, 2.0]
	s21 := [2.0, 1.0]
	empty := []f64{}
	snan := [1.0, math.nan()]
	defer {
		unsafe { s12.free() }
		unsafe { s21.free() }
		unsafe { snan.free() }
	}
	if _ := quantile_sorted(s12, 0.5, .unset) {
		assert false
	} else {
		assert_err_code(err, err_invalid_config)
	}
	if _ := quantile_sorted(empty, 0.5, .linear_r7) {
		assert false
	} else {
		assert_err_code(err, err_empty_samples)
	}
	if _ := quantile_sorted(s21, 0.5, .linear_r7) {
		assert false
	} else {
		assert_err_code(err, err_invalid_config)
	}
	if _ := quantile_sorted(s12, -0.1, .linear_r7) {
		assert false
	} else {
		assert_err_code(err, err_invalid_quantile)
	}
	if _ := quantile_sorted(s12, 1.1, .linear_r7) {
		assert false
	} else {
		assert_err_code(err, err_invalid_quantile)
	}
	if _ := quantile_sorted(snan, 0.5, .linear_r7) {
		assert false
	} else {
		assert_err_code(err, err_nan_or_inf)
	}
}

fn test_summarize_singleton_and_zero_iqr_mad() {
	cfg := SummaryConfig{
		quantile_method: .linear_r7
		outlier_policy:  .tukey_iqr
		trim_fraction:   0.0
	}
	s_single := [42.0]
	defer {
		unsafe { s_single.free() }
	}
	sing := summarize(s_single, cfg) or { panic(err.msg()) }
	assert sing.valid
	assert sing.count == 1
	assert !sing.has_dispersion
	assert sing.variance == 0.0
	assert sing.std_dev == 0.0
	assert sing.std_err == 0.0
	assert !sing.cv_valid
	assert sing.p05 == 42.0 && sing.p50 == 42.0 && sing.p999 == 42.0
	assert sing.total_outliers == 0

	// [1, 1, 1, 1, 10] has p25 == p50 == p75 == 1, iqr == 0, mad == 0.
	skewed := [1.0, 1.0, 1.0, 1.0, 10.0]
	defer {
		unsafe { skewed.free() }
	}
	s_tukey := summarize(skewed, cfg) or { panic(err.msg()) }
	assert s_tukey.iqr == 0.0
	assert s_tukey.mad == 0.0
	assert s_tukey.high_severe_outliers == 1
	assert s_tukey.total_outliers == 1

	cfg_mad := SummaryConfig{
		quantile_method: .linear_r7
		outlier_policy:  .modified_z_mad
		trim_fraction:   0.2
	}
	s_mad := summarize(skewed, cfg_mad) or { panic(err.msg()) }
	assert s_mad.high_severe_outliers == 1
	assert s_mad.total_outliers == 1
	assert math.abs(s_mad.trimmed_mean - 1.0) < 1e-12

	mut dst := []OutlierSeverity{len: 5, cap: 5, init: OutlierSeverity.unclassified}
	defer {
		unsafe { dst.free() }
	}
	cnt := classify_outliers_into(skewed, cfg_mad, mut dst) or { panic(err.msg()) }
	assert cnt == 1
	assert dst[0] == .normal
	assert dst[3] == .normal
	assert dst[4] == .high_severe
}

fn test_summarize_and_classify_errors_atomic() {
	cfg := SummaryConfig{
		quantile_method: .linear_r7
		outlier_policy:  .tukey_iqr
		trim_fraction:   0.0
	}
	s_inf := [1.0, math.inf(1)]
	s_ovf := [1e308, -1e308]
	s123 := [1.0, 2.0, 3.0]
	s_nan3 := [1.0, math.nan(), 3.0]
	defer {
		unsafe { s_inf.free() }
		unsafe { s_ovf.free() }
		unsafe { s123.free() }
		unsafe { s_nan3.free() }
	}
	if _ := summarize(s_inf, cfg) {
		assert false
	} else {
		assert_err_code(err, err_nan_or_inf)
	}
	if _ := summarize(s_ovf, cfg) {
		assert false
	} else {
		assert_err_code(err, err_overflow)
	}

	mut small_dst := []OutlierSeverity{len: 2, cap: 2, init: OutlierSeverity.normal}
	defer {
		unsafe { small_dst.free() }
	}
	if _ := classify_outliers_into(s123, cfg, mut small_dst) {
		assert false
	} else {
		assert_err_code(err, err_buffer_too_small)
	}
	assert small_dst[0] == .normal && small_dst[1] == .normal

	mut ok_dst := []OutlierSeverity{len: 3, cap: 3, init: OutlierSeverity.high_mild}
	defer {
		unsafe { ok_dst.free() }
	}
	if _ := classify_outliers_into(s_nan3, cfg, mut ok_dst) {
		assert false
	} else {
		assert_err_code(err, err_nan_or_inf)
	}
	// Error atomicity: ok_dst must remain untouched on error.
	assert ok_dst[0] == .high_mild && ok_dst[1] == .high_mild && ok_dst[2] == .high_mild
}

fn test_welch_degenerate_and_one_zero_var() {
	c5 := [5.0, 5.0, 5.0]
	c6 := [6.0, 6.0, 6.0]
	v_pos := [10.0, 12.0, 14.0, 16.0]
	defer {
		unsafe { c5.free() }
		unsafe { c6.free() }
		unsafe { v_pos.free() }
	}

	eq := welch_t_test(c5, c5) or { panic(err.msg()) }
	assert eq.valid && eq.degenerate && eq.has_t_stat && eq.t_stat == 0.0 && eq.p_value == 1.0

	uneq := welch_t_test(c5, c6) or { panic(err.msg()) }
	assert uneq.valid && uneq.degenerate && !uneq.has_t_stat && uneq.t_stat == 0.0
		&& uneq.p_value == 0.0

	one_zero := welch_t_test(c5, v_pos) or { panic(err.msg()) }
	assert one_zero.valid && !one_zero.degenerate && one_zero.has_t_stat
	assert math.abs(one_zero.df - 3.0) < 1e-12
	assert one_zero.p_value < 0.05
}

fn test_mann_whitney_ties_and_exact_dp() {
	c3 := [3.0, 3.0, 3.0]
	g1 := [1.0, 2.0, 3.0]
	g2 := [4.0, 5.0, 6.0]
	tb := [1.0, 2.0, 2.0]
	tc := [2.0, 3.0]
	defer {
		unsafe { c3.free() }
		unsafe { g1.free() }
		unsafe { g2.free() }
		unsafe { tb.free() }
		unsafe { tc.free() }
	}

	all_tied := mann_whitney_u(c3, c3) or { panic(err.msg()) }
	assert all_tied.valid
	assert all_tied.z_stat == 0.0
	assert all_tied.p_value == 1.0
	assert all_tied.cliffs_delta == 0.0

	// Exact DP: n1=3, n2=3, completely separated: 2 / C(6,3) = 2/20 = 0.1
	sep := mann_whitney_u(g1, g2) or { panic(err.msg()) }
	assert sep.valid
	assert math.abs(sep.u_stat - 9.0) < 1e-12
	assert math.abs(sep.cliffs_delta - 1.0) < 1e-12
	assert math.abs(sep.p_value - 0.1) < 1e-12

	// With ties: u_stat = #(cand > base) + 0.5*#(cand == base)
	tied := mann_whitney_u(tb, tc) or { panic(err.msg()) }
	assert math.abs(tied.u_stat - 5.0) < 1e-12
	assert math.abs(tied.cliffs_delta - (2.0 * 5.0 / 6.0 - 1.0)) < 1e-12
}

fn test_compare_zero_cases_and_all_rules() {
	seed := check.new_seed(11, 22, .xoshiro256ss_v1) or { panic(err.msg()) }

	z3 := [0.0, 0.0, 0.0]
	p123 := [1.0, 2.0, 3.0]
	p10 := [10.0, 10.0, 10.0]
	neg_b := [-5.0, -4.0, -3.0]
	neg_c := [-2.0, -1.0, -1.5]
	noisy_b := [10.0, 20.0, 30.0, 40.0]
	noisy_c := [10.0, 21.0, 29.0, 42.0]
	wb := [100.0, 101.0, 99.0, 100.0]
	wc := [80.0, 81.0, 79.0, 80.0]
	mwb := [10.0, 11.0, 12.0, 13.0]
	mwc := [20.0, 21.0, 22.0, 23.0]
	cb := [100.0, 101.0, 99.0, 100.0, 102.0]
	cc := [70.0, 71.0, 69.0, 70.0, 72.0]
	defer {
		unsafe { z3.free() }
		unsafe { p123.free() }
		unsafe { p10.free() }
		unsafe { neg_b.free() }
		unsafe { neg_c.free() }
		unsafe { noisy_b.free() }
		unsafe { noisy_c.free() }
		unsafe { wb.free() }
		unsafe { wc.free() }
		unsafe { mwb.free() }
		unsafe { mwc.free() }
		unsafe { cb.free() }
		unsafe { cc.free() }
	}

	// 0 vs 0 allocation comparison -> .no_change without fabricating 0 ratios.
	cfg_boot := CompareConfig{
		direction:           .lower_is_better
		estimator:           .median
		decision_rule:       .bootstrap_ci_and_threshold
		quantile_method:     .linear_r7
		outlier_policy:      .tukey_iqr
		alpha:               0.05
		min_effect_ratio:    0.05
		min_samples:         3
		bootstrap_seed:      seed
		bootstrap_resamples: 200
	}
	z_cmp := compare_samples(z3, z3, cfg_boot) or { panic(err.msg()) }
	assert z_cmp.verdict == .no_change
	assert !z_cmp.has_rel_change
	assert !z_cmp.has_speedup

	// Zero baseline with positive candidate -> .inconclusive (.zero_baseline)
	zb_cmp := compare_samples(z3, p123, cfg_boot) or { panic(err.msg()) }
	assert zb_cmp.verdict == .inconclusive
	assert zb_cmp.inconclusive_reason == .zero_baseline
	assert !zb_cmp.has_rel_change

	// Zero candidate with positive baseline -> has_rel_change == true (-1.0), has_speedup == false
	zc_cmp := compare_samples(p10, z3, cfg_boot) or { panic(err.msg()) }
	assert zc_cmp.verdict == .improved
	assert zc_cmp.has_rel_change && math.abs(zc_cmp.rel_change - (-1.0)) < 1e-12
	assert !zc_cmp.has_speedup

	// Negative baseline -> .inconclusive (.zero_baseline)
	nb_cmp := compare_samples(neg_b, neg_c, cfg_boot) or { panic(err.msg()) }
	assert nb_cmp.verdict == .inconclusive
	assert nb_cmp.inconclusive_reason == .zero_baseline
	assert !nb_cmp.has_rel_change

	// Wide CI spanning threshold -> .inconclusive (.high_noise_ci_spans_threshold)
	noisy_cmp := compare_samples(noisy_b, noisy_c, cfg_boot) or { panic(err.msg()) }
	assert noisy_cmp.verdict == .inconclusive
	assert noisy_cmp.inconclusive_reason == .high_noise_ci_spans_threshold

	// Welch rule
	cfg_welch := CompareConfig{
		direction:        .lower_is_better
		estimator:        .mean
		decision_rule:    .welch_and_threshold
		quantile_method:  .linear_r7
		outlier_policy:   .tukey_iqr
		alpha:            0.05
		min_effect_ratio: 0.05
		min_samples:      4
	}
	w_imp := compare_samples(wb, wc, cfg_welch) or { panic(err.msg()) }
	assert w_imp.verdict == .improved
	assert w_imp.welch.valid && !w_imp.mann_whitney.valid

	// Mann-Whitney rule
	cfg_mw := CompareConfig{
		direction:        .lower_is_better
		estimator:        .median
		decision_rule:    .mann_whitney_and_threshold
		quantile_method:  .linear_r7
		outlier_policy:   .tukey_iqr
		alpha:            0.05
		min_effect_ratio: 0.05
		min_samples:      4
	}
	mw_reg := compare_samples(mwb, mwc, cfg_mw) or { panic(err.msg()) }
	assert mw_reg.verdict == .regressed
	assert mw_reg.mann_whitney.valid && !mw_reg.welch.valid

	// Conservative all rule
	cfg_cons := CompareConfig{
		direction:           .lower_is_better
		estimator:           .mean
		decision_rule:       .conservative_all
		quantile_method:     .linear_r7
		outlier_policy:      .tukey_iqr
		alpha:               0.05
		min_effect_ratio:    0.05
		min_samples:         5
		bootstrap_seed:      seed
		bootstrap_resamples: 200
	}
	cons_imp := compare_samples(cb, cc, cfg_cons) or { panic(err.msg()) }
	assert cons_imp.verdict == .improved
	assert cons_imp.welch.valid && cons_imp.mann_whitney.valid && cons_imp.has_rel_change_ci

	// Insufficient samples (< min_samples)
	cfg_min := CompareConfig{
		...cfg_welch
		min_samples: 10
	}
	ins := compare_samples(wb, wc, cfg_min) or { panic(err.msg()) }
	assert ins.verdict == .inconclusive && ins.inconclusive_reason == .insufficient_samples
}

fn test_compare_contradictory_config_rejected() {
	seed := check.new_seed(1, 2, .pcg32_v1) or { panic(err.msg()) }
	s12 := [1.0, 2.0]
	defer {
		unsafe { s12.free() }
	}
	// Welch with median -> error
	if _ := compare_samples(s12, s12, CompareConfig{
		direction:        .lower_is_better
		estimator:        .median
		decision_rule:    .welch_and_threshold
		quantile_method:  .linear_r7
		outlier_policy:   .tukey_iqr
		alpha:            0.05
		min_effect_ratio: 0.05
		min_samples:      2
	}) {
		assert false
	} else {
		assert_err_code(err, err_invalid_config)
	}
	// Welch with seed -> error
	if _ := compare_samples(s12, s12, CompareConfig{
		direction:        .lower_is_better
		estimator:        .mean
		decision_rule:    .welch_and_threshold
		quantile_method:  .linear_r7
		outlier_policy:   .tukey_iqr
		alpha:            0.05
		min_effect_ratio: 0.05
		min_samples:      2
		bootstrap_seed:   seed
	}) {
		assert false
	} else {
		assert_err_code(err, err_invalid_config)
	}
	// Mann-Whitney with mean -> error
	if _ := compare_samples(s12, s12, CompareConfig{
		direction:        .lower_is_better
		estimator:        .mean
		decision_rule:    .mann_whitney_and_threshold
		quantile_method:  .linear_r7
		outlier_policy:   .tukey_iqr
		alpha:            0.05
		min_effect_ratio: 0.05
		min_samples:      2
	}) {
		assert false
	} else {
		assert_err_code(err, err_invalid_config)
	}
	// Bootstrap without seed -> error
	if _ := compare_samples(s12, s12, CompareConfig{
		direction:           .lower_is_better
		estimator:           .median
		decision_rule:       .bootstrap_ci_and_threshold
		quantile_method:     .linear_r7
		outlier_policy:      .tukey_iqr
		alpha:               0.05
		min_effect_ratio:    0.05
		min_samples:         2
		bootstrap_resamples: 200
	}) {
		assert false
	} else {
		assert_err_code(err, err_invalid_config)
	}
}

fn test_student_t_extreme_tails_and_overflow() {
	// Extreme |t| with tiny df must use log-space asymptotics, not clamp to 0.0.
	p_ext := student_t_two_sided_p(1e151, 0.001) or { panic(err.msg()) }
	assert math.abs(p_ext - 0.7034) < 1e-3

	// Extreme tail quantile for df = 1 (Cauchy): -1 / tan(pi * 1e-20)
	crit := student_t_critical(1e-20, 1.0) or { panic(err.msg()) }
	expected := -1.0 / math.tan(math.pi * 1e-20)
	assert math.abs(crit - expected) / math.abs(expected) < 1e-9

	// Unrepresentable bracket (df = 0.001, prob = 1e-20 -> quantile > 1e308) fails with err_overflow.
	if _ := student_t_critical(1e-20, 0.001) {
		assert false
	} else {
		assert_err_code(err, err_overflow)
	}
}

fn test_welch_scale_invariance_and_bootstrap_edge_cases() {
	// Welch scale invariance at 1e-200 through both welch_t_test and compare_samples.
	b_unit := [1.0, 2.0]
	c_unit := [2.0, 3.0]
	b_tiny := [1e-200, 2e-200]
	c_tiny := [2e-200, 3e-200]
	defer {
		unsafe { b_unit.free() }
		unsafe { c_unit.free() }
		unsafe { b_tiny.free() }
		unsafe { c_tiny.free() }
	}
	w_unit := welch_t_test(b_unit, c_unit) or { panic(err.msg()) }
	w_tiny := welch_t_test(b_tiny, c_tiny) or { panic(err.msg()) }
	assert !w_tiny.degenerate
	assert math.abs(w_tiny.p_value - w_unit.p_value) < 1e-12
	assert math.abs(w_tiny.p_value - 0.2928932188) < 1e-6

	cfg_welch := CompareConfig{
		direction:        .lower_is_better
		estimator:        .mean
		decision_rule:    .welch_and_threshold
		quantile_method:  .linear_r7
		outlier_policy:   .tukey_iqr
		alpha:            0.05
		min_effect_ratio: 0.05
		min_samples:      2
	}
	cmp_tiny := compare_samples(b_tiny, c_tiny, cfg_welch) or { panic(err.msg()) }
	assert cmp_tiny.verdict == .inconclusive
	assert math.abs(cmp_tiny.welch.p_value - w_unit.p_value) < 1e-12

	// Bootstrap median honors quantile_method (.nearest_rank vs .linear_r7) on [1.0, 9.0].
	seed := check.new_seed(42, 99, .xoshiro256ss_v1) or { panic(err.msg()) }
	b_med := [1.0, 9.0]
	c_med := [10.0, 10.0]
	defer {
		unsafe { b_med.free() }
		unsafe { c_med.free() }
	}
	cmp_nr := compare_samples(b_med, c_med, CompareConfig{
		direction:           .lower_is_better
		estimator:           .median
		decision_rule:       .bootstrap_ci_and_threshold
		quantile_method:     .nearest_rank
		outlier_policy:      .tukey_iqr
		alpha:               0.05
		min_effect_ratio:    0.05
		min_samples:         2
		bootstrap_seed:      seed
		bootstrap_resamples: 200
	}) or { panic(err.msg()) }
	// With nearest_rank on 2-element sample [1.0, 9.0], every resample median is 1.0 or 9.0 (never 5.0),
	// so abs_diff = 10 - 1 = 9 and abs_diff_ci bounds are in {1.0, 9.0} (all 1.0 or 9.0).
	assert cmp_nr.baseline_estimate == 1.0
	assert cmp_nr.abs_diff_ci.lower == 1.0 || cmp_nr.abs_diff_ci.lower == 9.0

	// Bootstrap with tiny positive denominator (1e-310 vs 1e10) -> non-finite d/eb invalidated.
	b_denom := [1e-310, 1e-310]
	c_num := [1e10, 1e10]
	defer {
		unsafe { b_denom.free() }
		unsafe { c_num.free() }
	}
	cmp_inf := compare_samples(b_denom, c_num, CompareConfig{
		direction:           .lower_is_better
		estimator:           .median
		decision_rule:       .bootstrap_ci_and_threshold
		quantile_method:     .linear_r7
		outlier_policy:      .tukey_iqr
		alpha:               0.05
		min_effect_ratio:    0.05
		min_samples:         2
		bootstrap_seed:      seed
		bootstrap_resamples: 200
	}) or { panic(err.msg()) }
	assert !cmp_inf.has_rel_change_ci
	assert cmp_inf.undefined_bootstrap_count > 0

	// Mann-Whitney non-significant -> .inconclusive (not_significant_no_equivalence_bound), NEVER .no_change.
	mw_a := [100.0, 102.0, 104.0, 106.0, 108.0, 110.0]
	mw_b := [101.0, 103.0, 105.0, 107.0, 109.0, 111.0]
	defer {
		unsafe { mw_a.free() }
		unsafe { mw_b.free() }
	}
	cmp_mw_ns := compare_samples(mw_a, mw_b, CompareConfig{
		direction:        .lower_is_better
		estimator:        .median
		decision_rule:    .mann_whitney_and_threshold
		quantile_method:  .linear_r7
		outlier_policy:   .tukey_iqr
		alpha:            0.05
		min_effect_ratio: 0.05
		min_samples:      5
	}) or { panic(err.msg()) }
	assert cmp_mw_ns.verdict == .inconclusive
	assert cmp_mw_ns.inconclusive_reason == .not_significant_no_equivalence_bound

	// Mann-Whitney conflicting signals: significant negative Cliff's delta while median increases (+20%).
	cf_opp_a := [49.0, 49.0, 49.0, 49.0, 49.0, 49.0, 49.0, 50.0, 90.0, 90.0, 90.0, 90.0, 90.0,
		90.0, 90.0]
	cf_opp_b := [1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 60.0, 60.0, 60.0, 60.0, 60.0, 60.0, 60.0, 60.0]
	defer {
		unsafe { cf_opp_a.free() }
		unsafe { cf_opp_b.free() }
	}
	cmp_conflict := compare_samples(cf_opp_a, cf_opp_b, CompareConfig{
		direction:        .lower_is_better
		estimator:        .median
		decision_rule:    .mann_whitney_and_threshold
		quantile_method:  .linear_r7
		outlier_policy:   .none
		alpha:            0.05
		min_effect_ratio: 0.05
		min_samples:      5
	}) or { panic(err.msg()) }
	assert cmp_conflict.abs_diff > 0.0
	assert cmp_conflict.mann_whitney.cliffs_delta < 0.0
	assert cmp_conflict.mann_whitney.p_value < 0.05
	assert cmp_conflict.verdict == .inconclusive
	assert cmp_conflict.inconclusive_reason == .conflicting_signals
}

fn test_compare_paired_ratios_estimands_bounds_and_negatives() {
	seed := check.new_seed(69, 77, .xoshiro256ss_v1) or { panic(err.msg()) }
	base_exact := [100.0, 200.0, 400.0, 800.0, 1600.0, 3200.0]
	cand_half := [50.0, 100.0, 200.0, 400.0, 800.0, 1600.0]
	cand_same := [100.0, 200.0, 400.0, 800.0, 1600.0, 3200.0]
	cand_double := [200.0, 400.0, 800.0, 1600.0, 3200.0, 6400.0]
	defer {
		unsafe {
			base_exact.free()
			cand_half.free()
			cand_same.free()
			cand_double.free()
		}
	}

	ests := [
		PairedRatioEstimator.geometric_mean_of_ratios,
		PairedRatioEstimator.median_of_ratios,
		PairedRatioEstimator.ratio_of_medians,
		PairedRatioEstimator.ratio_of_means,
	]!
	for idx := 0; idx < ests.len; idx++ {
		est := ests[idx]
		cfg := PairedRatioConfig{
			direction:           .lower_is_better
			estimator:           est
			interval_semantics:  .two_sided_equal_tailed
			quantile_method:     .linear_r7
			alpha:               0.05
			min_effect_ratio:    0.10
			min_samples:         4
			bootstrap_seed:      seed
			bootstrap_resamples: 200
		}
		r_half := compare_paired_ratios(base_exact, cand_half, cfg) or { panic(err.msg()) }
		assert math.abs(r_half.ratio_estimate - 0.5) < 1e-12
		assert math.abs(r_half.rel_change - (-0.5)) < 1e-12
		assert math.abs(r_half.speedup - 2.0) < 1e-12
		assert r_half.verdict == .improved
		assert r_half.two_sided_ci.upper < 0.90

		r_same := compare_paired_ratios(base_exact, cand_same, cfg) or { panic(err.msg()) }
		assert math.abs(r_same.ratio_estimate - 1.0) < 1e-12
		assert r_same.verdict == .no_change

		r_dbl := compare_paired_ratios(base_exact, cand_double, cfg) or { panic(err.msg()) }
		assert math.abs(r_dbl.ratio_estimate - 2.0) < 1e-12
		assert math.abs(r_dbl.speedup - 0.5) < 1e-12
		assert r_dbl.verdict == .regressed
	}

	// Prove all 4 estimands are genuinely distinct on skewed paired data:
	// A = [1, 10, 100, 100], B = [4, 30, 50, 200] -> ratios = [4.0, 3.0, 0.5, 2.0]
	skew_a := [1.0, 10.0, 100.0, 100.0]
	skew_b := [4.0, 30.0, 50.0, 200.0]
	defer {
		unsafe {
			skew_a.free()
			skew_b.free()
		}
	}
	base_cfg := PairedRatioConfig{
		direction:           .lower_is_better
		estimator:           .geometric_mean_of_ratios
		interval_semantics:  .two_sided_equal_tailed
		quantile_method:     .linear_r7
		alpha:               0.05
		min_effect_ratio:    0.05
		min_samples:         4
		bootstrap_seed:      seed
		bootstrap_resamples: 200
	}
	rg := compare_paired_ratios(skew_a, skew_b, base_cfg) or { panic(err.msg()) }
	rm := compare_paired_ratios(skew_a, skew_b, PairedRatioConfig{
		...base_cfg
		estimator: .median_of_ratios
	}) or { panic(err.msg()) }
	rrm := compare_paired_ratios(skew_a, skew_b, PairedRatioConfig{
		...base_cfg
		estimator: .ratio_of_medians
	}) or { panic(err.msg()) }
	rra := compare_paired_ratios(skew_a, skew_b, PairedRatioConfig{
		...base_cfg
		estimator: .ratio_of_means
	}) or { panic(err.msg()) }
	assert math.abs(rg.ratio_estimate - math.pow(12.0, 0.25)) < 1e-12
	assert math.abs(rm.ratio_estimate - 2.5) < 1e-12
	assert math.abs(rrm.ratio_estimate - (40.0 / 55.0)) < 1e-12
	assert math.abs(rra.ratio_estimate - (71.0 / 52.75)) < 1e-12

	// Explicitly verify two-sided 95% upper (q97.5) vs one-sided 95% upper (q95) ordering & semantics.
	b_var := [100.0, 100.0, 100.0, 100.0, 100.0, 100.0, 100.0, 100.0, 100.0, 100.0]
	c_var := [70.0, 75.0, 80.0, 82.0, 84.0, 85.0, 86.0, 88.0, 95.0, 108.0]
	defer {
		unsafe {
			b_var.free()
			c_var.free()
		}
	}
	res_two := compare_paired_ratios(b_var, c_var, PairedRatioConfig{
		...base_cfg
		interval_semantics:  .two_sided_equal_tailed
		min_effect_ratio:    0.05
		bootstrap_resamples: 500
	}) or { panic(err.msg()) }
	res_one := compare_paired_ratios(b_var, c_var, PairedRatioConfig{
		...base_cfg
		interval_semantics:  .one_sided_alpha
		min_effect_ratio:    0.05
		bootstrap_resamples: 500
	}) or { panic(err.msg()) }
	assert res_two.two_sided_ci.lower <= res_two.one_sided_lower_bound
	assert res_two.one_sided_lower_bound <= res_two.one_sided_upper_bound
	assert res_two.one_sided_upper_bound <= res_two.two_sided_ci.upper
	assert res_two.decision_upper_bound == res_two.two_sided_ci.upper
	assert res_one.decision_upper_bound == res_one.one_sided_upper_bound
	assert res_one.one_sided_upper_bound < res_two.two_sided_ci.upper

	// Insufficient samples (< min_samples) -> .inconclusive / .insufficient_samples & has_interval == false (missing != 0)
	ins := compare_paired_ratios(skew_a, skew_b, PairedRatioConfig{
		...base_cfg
		min_samples: 10
	}) or { panic(err.msg()) }
	assert ins.verdict == .inconclusive && ins.inconclusive_reason == .insufficient_samples
	assert !ins.has_interval && !ins.two_sided_ci.valid

	// Exact boundary 90/100 and 110/100 at min_effect_ratio = 0.10 MUST NOT falsely report improved/regressed!
	b100 := [100.0, 100.0, 100.0, 100.0]
	c90 := [90.0, 90.0, 90.0, 90.0]
	c110 := [110.0, 110.0, 110.0, 110.0]
	defer {
		unsafe {
			b100.free()
			c90.free()
			c110.free()
		}
	}
	for idx := 0; idx < ests.len; idx++ {
		bcfg := PairedRatioConfig{
			...base_cfg
			estimator:        ests[idx]
			min_effect_ratio: 0.10
		}
		r90 := compare_paired_ratios(b100, c90, bcfg) or { panic(err.msg()) }
		assert r90.has_interval && r90.verdict == .no_change
		r110 := compare_paired_ratios(b100, c110, bcfg) or { panic(err.msg()) }
		assert r110.has_interval && r110.verdict == .no_change
	}

	// Higher-is-better direction flips improved <-> regressed and speedup == ratio_estimate.
	hi_imp := compare_paired_ratios(base_exact, cand_double, PairedRatioConfig{
		...base_cfg
		direction:        .higher_is_better
		min_effect_ratio: 0.10
	}) or { panic(err.msg()) }
	assert hi_imp.verdict == .improved && math.abs(hi_imp.speedup - 2.0) < 1e-12
	hi_reg := compare_paired_ratios(base_exact, cand_half, PairedRatioConfig{
		...base_cfg
		direction:        .higher_is_better
		min_effect_ratio: 0.10
	}) or { panic(err.msg()) }
	assert hi_reg.verdict == .regressed && math.abs(hi_reg.speedup - 0.5) < 1e-12

	// Subnormal order-invariance and 1e308 overflow immunity in .ratio_of_means:
	// u = 5e-324: A=[u,u,u,u], B=[u,2u,2u,2u] and [2u,2u,2u,u] must both give exact 1.75!
	u_sub := math.f64_from_bits(u64(1))
	sub_a := [u_sub, u_sub, u_sub, u_sub]
	sub_b1 := [u_sub, 2.0 * u_sub, 2.0 * u_sub, 2.0 * u_sub]
	sub_b2 := [2.0 * u_sub, 2.0 * u_sub, 2.0 * u_sub, u_sub]
	big_same := [1e308, 1e308, 1e308, 1e308]
	defer {
		unsafe {
			sub_a.free()
			sub_b1.free()
			sub_b2.free()
			big_same.free()
		}
	}
	sub_cfg := PairedRatioConfig{
		...base_cfg
		estimator: .ratio_of_means
	}
	rs1 := compare_paired_ratios(sub_a, sub_b1, sub_cfg) or { panic(err.msg()) }
	rs2 := compare_paired_ratios(sub_a, sub_b2, sub_cfg) or { panic(err.msg()) }
	assert math.abs(rs1.ratio_estimate - 1.75) < 1e-12
	assert math.abs(rs2.ratio_estimate - 1.75) < 1e-12
	rbig := compare_paired_ratios(big_same, big_same, sub_cfg) or { panic(err.msg()) }
	assert math.abs(rbig.ratio_estimate - 1.0) < 1e-12 && rbig.verdict == .no_change

	// Tiny alpha that rounds 1.0 - alpha/2 to 1.0 fails closed with err_invalid_confidence.
	if _ := compare_paired_ratios(skew_a, skew_b, PairedRatioConfig{
		...base_cfg
		alpha: 1e-20
	}) {
		assert false
	} else {
		assert_err_code(err, err_invalid_confidence)
	}

	// Fail-closed negatives
	short_b := [1.0, 2.0]
	singleton := [1.0]
	with_zero := [1.0, 0.0, 2.0, 3.0]
	with_neg_zero := [1.0, math.copysign(0.0, -1.0), 2.0, 3.0]
	with_neg := [1.0, -5.0, 2.0, 3.0]
	with_nan := [1.0, math.nan(), 2.0, 3.0]
	with_inf := [1.0, math.inf(1), 2.0, 3.0]
	huge_num := [1e308, 1e308]
	tiny_den := [1e-308, 1e-308]
	defer {
		unsafe {
			short_b.free()
			singleton.free()
			with_zero.free()
			with_neg_zero.free()
			with_neg.free()
			with_nan.free()
			with_inf.free()
			huge_num.free()
			tiny_den.free()
		}
	}
	if _ := compare_paired_ratios(skew_a, short_b, base_cfg) {
		assert false
	} else {
		assert_err_code(err, err_length_mismatch)
	}
	if _ := compare_paired_ratios([]f64{}, []f64{}, base_cfg) {
		assert false
	} else {
		assert_err_code(err, err_empty_samples)
	}
	if _ := compare_paired_ratios(singleton, singleton, base_cfg) {
		assert false
	} else {
		assert_err_code(err, err_insufficient_samples)
	}
	if _ := compare_paired_ratios(with_zero, skew_b, base_cfg) {
		assert false
	} else {
		assert_err_code(err, err_non_positive_sample)
	}
	if _ := compare_paired_ratios(skew_a, with_neg_zero, base_cfg) {
		assert false
	} else {
		assert_err_code(err, err_non_positive_sample)
	}
	if _ := compare_paired_ratios(skew_a, with_neg, base_cfg) {
		assert false
	} else {
		assert_err_code(err, err_non_positive_sample)
	}
	if _ := compare_paired_ratios(with_nan, skew_b, base_cfg) {
		assert false
	} else {
		assert_err_code(err, err_nan_or_inf)
	}
	if _ := compare_paired_ratios(skew_a, with_inf, base_cfg) {
		assert false
	} else {
		assert_err_code(err, err_nan_or_inf)
	}
	if _ := compare_paired_ratios(tiny_den, huge_num, PairedRatioConfig{
		...base_cfg
		estimator:   .median_of_ratios
		min_samples: 2
	}) {
		assert false
	} else {
		assert_err_code(err, err_overflow)
	}
	if _ := compare_paired_ratios(skew_a, skew_b, PairedRatioConfig{
		...base_cfg
		estimator: .unset
	}) {
		assert false
	} else {
		assert_err_code(err, err_invalid_config)
	}
	if _ := compare_paired_ratios(skew_a, skew_b, PairedRatioConfig{
		...base_cfg
		interval_semantics: .unset
	}) {
		assert false
	} else {
		assert_err_code(err, err_invalid_config)
	}
	if _ := compare_paired_ratios(skew_a, skew_b, PairedRatioConfig{
		...base_cfg
		min_effect_ratio: 1.0
	}) {
		assert false
	} else {
		assert_err_code(err, err_invalid_config)
	}
	if _ := compare_paired_ratios(skew_a, skew_b, PairedRatioConfig{
		...base_cfg
		bootstrap_seed: check.Seed{}
	}) {
		assert false
	} else {
		assert_err_code(err, err_invalid_config)
	}
}

fn test_holm_bonferroni_golden_ties_effects_and_negatives() {
	// 1. m = 1 boundary + exact 0.0 / 1.0 / -0.0 normalization
	p1 := [0.03]
	mut dst1 := []HolmEntry{len: 1, cap: 1}
	defer {
		unsafe {
			p1.free()
			dst1.free()
		}
	}
	s1 := holm_bonferroni_into(p1, 0.05, mut dst1) or { panic(err.msg()) }
	assert s1.valid && s1.family_size == 1 && s1.statistically_rejected_count == 1
	assert !s1.has_effects && s1.practically_significant_count == 0
	assert dst1[0].original_index == 0 && dst1[0].sorted_rank == 0
	assert math.abs(dst1[0].adjusted_p_value - 0.03) < 1e-12
	assert dst1[0].statistically_rejected

	// 2. Unsorted with ties, cumulative max monotonicity, and clamp to 1.0:
	// raw = [0.04, 0.01, 0.01, 0.60, 0.0, 1.0] (m = 6)
	// sorted: (0.0@4, 0.01@1, 0.01@2, 0.04@0, 0.60@3, 1.0@5)
	// k=0: 6*0.0=0.0 -> 0.0
	// k=1: 5*0.01=0.05 -> 0.05
	// k=2: max(0.05, 4*0.01=0.04) -> 0.05 (tie preserves equal p_adj!)
	// k=3: max(0.05, 3*0.04=0.12) -> 0.12
	// k=4: min(1.0, max(0.12, 2*0.60=1.20)) -> 1.0
	// k=5: min(1.0, max(1.0, 1*1.0=1.0)) -> 1.0
	p_ties := [0.04, 0.01, 0.01, 0.60, math.copysign(0.0, -1.0), 1.0]
	mut dst_t := []HolmEntry{len: 6, cap: 6}
	defer {
		unsafe {
			p_ties.free()
			dst_t.free()
		}
	}
	st := holm_bonferroni_into(p_ties, 0.06, mut dst_t) or { panic(err.msg()) }
	assert st.family_size == 6 && st.statistically_rejected_count == 3
	assert math.f64_bits(dst_t[4].raw_p_value) == u64(0)
	assert dst_t[4].sorted_rank == 0 && dst_t[4].adjusted_p_value == 0.0
		&& dst_t[4].statistically_rejected
	assert dst_t[1].sorted_rank == 1 && math.abs(dst_t[1].adjusted_p_value - 0.05) < 1e-12
		&& dst_t[1].statistically_rejected
	assert dst_t[2].sorted_rank == 2 && math.abs(dst_t[2].adjusted_p_value - 0.05) < 1e-12
		&& dst_t[2].statistically_rejected
	assert dst_t[0].sorted_rank == 3 && math.abs(dst_t[0].adjusted_p_value - 0.12) < 1e-12
		&& !dst_t[0].statistically_rejected
	assert dst_t[3].sorted_rank == 4 && dst_t[3].adjusted_p_value == 1.0
		&& !dst_t[3].statistically_rejected
	assert dst_t[5].sorted_rank == 5 && dst_t[5].adjusted_p_value == 1.0
		&& !dst_t[5].statistically_rejected

	// 3. Practical effect gating MUST NOT shrink family size m!
	// p = [0.005, 0.02, 0.40, 0.80], effects = [-0.01, -0.25, 0.01, 0.01], alpha = 0.05, min_eff = 0.05
	// Full m = 4: k=0 -> 4*0.005 = 0.02 (< 0.05, NOT practically relevant); k=1 -> 3*0.02 = 0.06 (>= 0.05, NOT rejected!).
	p_eff := [0.005, 0.02, 0.40, 0.80]
	effs := [-0.01, -0.25, 0.01, 0.01]
	mut dst_e := []HolmEntry{len: 4, cap: 4}
	defer {
		unsafe {
			p_eff.free()
			effs.free()
			dst_e.free()
		}
	}
	se := holm_bonferroni_with_effects_into(p_eff, effs, HolmConfig{
		alpha:            0.05
		min_effect_ratio: 0.05
	}, mut dst_e) or { panic(err.msg()) }
	assert se.family_size == 4
	assert se.has_effects
	assert se.statistically_rejected_count == 1
	assert se.practically_significant_count == 0
	assert dst_e[0].statistically_rejected && !dst_e[0].practically_relevant
		&& !dst_e[0].practically_significant
	assert math.abs(dst_e[0].abs_rel_change - 0.01) < 1e-12
	assert !dst_e[1].statistically_rejected && dst_e[1].practically_relevant
		&& !dst_e[1].practically_significant
	assert math.abs(dst_e[1].abs_rel_change - 0.25) < 1e-12
	assert math.abs(dst_e[1].adjusted_p_value - 0.06) < 1e-12

	// Positive practical-significance fixture (both statistically rejected AND |rel_change| > min_effect_ratio)
	// plus binary64 boundary fixture (m = 19, alpha = 0.05, p = 0.05 / 19 -> adj = 19 * p < 0.05 in binary64).
	p_pos := [0.001, 0.004, 0.50, 0.90]
	rc_pos := [-0.20, 0.15, -0.30, 0.01]
	mut dst_pos := []HolmEntry{len: 4, cap: 4}
	defer {
		unsafe {
			p_pos.free()
			rc_pos.free()
			dst_pos.free()
		}
	}
	s_pos := holm_bonferroni_with_effects_into(p_pos, rc_pos, HolmConfig{
		alpha:            0.05
		min_effect_ratio: 0.10
	}, mut dst_pos) or { panic(err.msg()) }
	assert s_pos.statistically_rejected_count == 2
	assert s_pos.practically_significant_count == 2
	assert dst_pos[0].practically_significant && dst_pos[1].practically_significant
	assert !dst_pos[2].statistically_rejected && dst_pos[2].practically_relevant
		&& !dst_pos[2].practically_significant

	mut p_b19 := []f64{len: 19, cap: 19, init: 0.9}
	p_b19[0] = 0.05 / 19.0
	mut dst_b19 := []HolmEntry{len: 19, cap: 19}
	defer {
		unsafe {
			p_b19.free()
			dst_b19.free()
		}
	}
	s_b19 := holm_bonferroni_into(p_b19, 0.05, mut dst_b19) or { panic(err.msg()) }
	assert dst_b19[0].adjusted_p_value == 19.0 * (0.05 / 19.0)
	assert s_b19.statistically_rejected_count == if dst_b19[0].adjusted_p_value < 0.05 {
		1
	} else {
		0
	}

	// 4. Fail-closed negatives & error atomicity (dst sentinel untouched).
	sentinel := HolmEntry{
		original_index: 999
		raw_p_value:    0.42
	}
	mut dst_guard := [sentinel, sentinel, sentinel, sentinel]
	mut dst_small := [sentinel]
	p_neg := [0.01, -0.001]
	p_gt1 := [0.01, 1.001]
	p_nan := [0.01, math.nan()]
	p_inf := [0.01, math.inf(1)]
	p_two := [0.01, 0.02]
	eff_nan := [0.1, math.nan()]
	defer {
		unsafe {
			dst_guard.free()
			dst_small.free()
			p_neg.free()
			p_gt1.free()
			p_nan.free()
			p_inf.free()
			p_two.free()
			eff_nan.free()
		}
	}
	if _ := holm_bonferroni_into(p_eff, 0.05, mut dst_small) {
		assert false
	} else {
		assert_err_code(err, err_buffer_too_small)
	}
	assert dst_small[0].original_index == 999

	if _ := holm_bonferroni_into(p_neg, 0.05, mut dst_guard) {
		assert false
	} else {
		assert_err_code(err, err_invalid_p_value)
	}
	if _ := holm_bonferroni_into(p_gt1, 0.05, mut dst_guard) {
		assert false
	} else {
		assert_err_code(err, err_invalid_p_value)
	}
	if _ := holm_bonferroni_into(p_nan, 0.05, mut dst_guard) {
		assert false
	} else {
		assert_err_code(err, err_nan_or_inf)
	}
	if _ := holm_bonferroni_into(p_inf, 0.05, mut dst_guard) {
		assert false
	} else {
		assert_err_code(err, err_nan_or_inf)
	}
	if _ := holm_bonferroni_into([]f64{}, 0.05, mut dst_guard) {
		assert false
	} else {
		assert_err_code(err, err_empty_samples)
	}
	if _ := holm_bonferroni_into(p_eff, 0.0, mut dst_guard) {
		assert false
	} else {
		assert_err_code(err, err_invalid_confidence)
	}
	if _ := holm_bonferroni_into(p_eff, 0.5, mut dst_guard) {
		assert false
	} else {
		assert_err_code(err, err_invalid_confidence)
	}
	if _ := holm_bonferroni_with_effects_into(p_eff, p_neg, HolmConfig{
		alpha:            0.05
		min_effect_ratio: 0.05
	}, mut dst_guard) {
		assert false
	} else {
		assert_err_code(err, err_length_mismatch)
	}
	if _ := holm_bonferroni_with_effects_into(p1, eff_nan[..1], HolmConfig{
		alpha:            0.05
		min_effect_ratio: -0.1
	}, mut dst_guard) {
		assert false
	} else {
		assert_err_code(err, err_invalid_config)
	}
	if _ := holm_bonferroni_with_effects_into(p_two, eff_nan, HolmConfig{
		alpha:            0.05
		min_effect_ratio: 0.05
	}, mut dst_guard) {
		assert false
	} else {
		assert_err_code(err, err_nan_or_inf)
	}
	for g in dst_guard {
		assert g.original_index == 999 && g.raw_p_value == 0.42 && !g.valid
	}
}

fn test_quantiles_into_golden_signed_zeros_overlap_and_negatives() {
	// 1. Singleton, unsorted multi-rank with duplicates, and non-mutating input check.
	single := [-0.0]
	qs_single := [0.0, 0.5, 1.0]
	mut dst_single := []f64{len: 4, cap: 4, init: 999.0}
	defer {
		unsafe {
			single.free()
			qs_single.free()
			dst_single.free()
		}
	}
	n_s := quantiles_into(single, qs_single, .linear_r7, mut dst_single) or { panic(err.msg()) }
	assert n_s == 3
	neg_zero_bits := u64(0x8000_0000_0000_0000)
	assert math.f64_bits(dst_single[0]) == neg_zero_bits
	assert math.f64_bits(dst_single[1]) == neg_zero_bits
	assert math.f64_bits(dst_single[2]) == neg_zero_bits
	assert dst_single[3] == 999.0 // trailing dst untouched

	// 2. Mixed signed zeros: IEEE 754 totalOrder orders -0.0 < +0.0 regardless of input permutation.
	neg_zero := math.f64_from_bits(neg_zero_bits)
	sz_a := [0.0, neg_zero, 1.0, -1.0, 0.0, neg_zero]
	sz_b := [neg_zero, 1.0, 0.0, neg_zero, -1.0, 0.0]
	qs_sz := [0.0, 0.25, 0.5, 0.75, 1.0]
	mut out_a := []f64{len: 5, cap: 5}
	mut out_b := []f64{len: 5, cap: 5}
	defer {
		unsafe {
			sz_a.free()
			sz_b.free()
			qs_sz.free()
			out_a.free()
			out_b.free()
		}
	}
	// Sorted totalOrder: [-1.0, -0.0, -0.0, +0.0, +0.0, 1.0]
	// nearest_rank indices for n=6: q=0->0(-1.0), q=0.25->ceil(1.5)-1=1(-0.0), q=0.5->2(-0.0), q=0.75->4(+0.0), q=1->5(1.0)
	_ = quantiles_into(sz_a, qs_sz, .nearest_rank, mut out_a) or { panic(err.msg()) }
	_ = quantiles_into(sz_b, qs_sz, .nearest_rank, mut out_b) or { panic(err.msg()) }
	for i := 0; i < qs_sz.len; i++ {
		assert math.f64_bits(out_a[i]) == math.f64_bits(out_b[i])
	}
	assert math.f64_bits(out_a[1]) == neg_zero_bits
	assert math.f64_bits(out_a[2]) == neg_zero_bits
	assert math.f64_bits(out_a[3]) == u64(0)

	// linear_r7 on mixed signed zeros also permutation-invariant bit-for-bit.
	_ = quantiles_into(sz_a, qs_sz, .linear_r7, mut out_a) or { panic(err.msg()) }
	_ = quantiles_into(sz_b, qs_sz, .linear_r7, mut out_b) or { panic(err.msg()) }
	for i := 0; i < qs_sz.len; i++ {
		assert math.f64_bits(out_a[i]) == math.f64_bits(out_b[i])
	}

	// Overflow-safe linear_r7 interpolation when hi - lo overflows f64, plus signed-zero
	// consistency between quantile_sorted and quantiles_into (IEEE 754 totalOrder: -0.0 < +0.0).
	huge := [1e308, -1e308]
	q_half := [0.5]
	mut dst_huge := []f64{len: 1, cap: 1}
	sz_bad := [0.0, neg_zero]
	sz_good := [neg_zero, 0.0]
	all_neg_z := [neg_zero, neg_zero]
	mut dst_pair := []f64{len: 3, cap: 3}
	defer {
		unsafe {
			huge.free()
			q_half.free()
			dst_huge.free()
			sz_bad.free()
			sz_good.free()
			all_neg_z.free()
			dst_pair.free()
		}
	}
	_ = quantiles_into(huge, q_half, .linear_r7, mut dst_huge) or { panic(err.msg()) }
	assert math.is_finite(dst_huge[0]) && math.abs(dst_huge[0]) < 1e295

	// quantile_sorted rejects [+0.0, -0.0] under totalOrder and matches quantiles_into on [-0.0, +0.0].
	if _ := quantile_sorted(sz_bad, 0.5, .nearest_rank) {
		assert false
	} else {
		assert_err_code(err, err_invalid_config)
	}
	_ = quantiles_into(sz_bad, qs_single, .linear_r7, mut dst_pair) or { panic(err.msg()) }
	for i := 0; i < qs_single.len; i++ {
		qs_ref := quantile_sorted(sz_good, qs_single[i], .linear_r7) or { panic(err.msg()) }
		assert math.f64_bits(dst_pair[i]) == math.f64_bits(qs_ref)
	}
	// Hand-calculated signed-zero boundary: [-0.0, -0.0] median -> -0.0 under nearest_rank,
	// +0.0 under linear_r7 ((-0.0) + 0.5 * ((-0.0) - (-0.0)) == +0.0 in IEEE 754 RN).
	_ = quantiles_into(all_neg_z, q_half, .nearest_rank, mut dst_huge) or { panic(err.msg()) }
	assert math.f64_bits(dst_huge[0]) == neg_zero_bits
	_ = quantiles_into(all_neg_z, q_half, .linear_r7, mut dst_huge) or { panic(err.msg()) }
	assert math.f64_bits(dst_huge[0]) == u64(0)

	// Canonical totalOrder trimmed_mean permutation invariance on mixed signed zeros:
	// [+0.0, +0.0, -0.0] with trim_fraction = 0.4 (k = 1) retains index 1 -> +0.0 across all permutations.
	tz0 := [0.0, 0.0, neg_zero]
	tz1 := [0.0, neg_zero, 0.0]
	tz2 := [neg_zero, 0.0, 0.0]
	defer {
		unsafe {
			tz0.free()
			tz1.free()
			tz2.free()
		}
	}
	tz_cfg := SummaryConfig{
		quantile_method: .linear_r7
		outlier_policy:  .none
		trim_fraction:   0.4
	}
	s_tz0 := summarize(tz0, tz_cfg) or { panic(err.msg()) }
	s_tz1 := summarize(tz1, tz_cfg) or { panic(err.msg()) }
	s_tz2 := summarize(tz2, tz_cfg) or { panic(err.msg()) }
	assert math.f64_bits(s_tz0.trimmed_mean) == u64(0)
	assert math.f64_bits(s_tz1.trimmed_mean) == u64(0)
	assert math.f64_bits(s_tz2.trimmed_mean) == u64(0)

	// 3. Unsorted multi-rank with duplicates + non-mutating input slice verification.
	unsorted := [50.0, 10.0, 40.0, 20.0, 30.0, 100.0, 60.0, 90.0, 70.0, 80.0]
	saved := [50.0, 10.0, 40.0, 20.0, 30.0, 100.0, 60.0, 90.0, 70.0, 80.0]
	qs_unsorted := [0.9, 0.5, 0.25, 0.5, 0.0, 1.0]
	mut dst_u := []f64{len: 6, cap: 6}
	defer {
		unsafe {
			unsorted.free()
			saved.free()
			qs_unsorted.free()
			dst_u.free()
		}
	}
	_ = quantiles_into(unsorted, qs_unsorted, .linear_r7, mut dst_u) or { panic(err.msg()) }
	assert math.abs(dst_u[0] - 91.0) < 1e-12
	assert math.abs(dst_u[1] - 55.0) < 1e-12
	assert math.abs(dst_u[2] - 32.5) < 1e-12
	assert math.f64_bits(dst_u[1]) == math.f64_bits(dst_u[3])
	assert dst_u[4] == 10.0 && dst_u[5] == 100.0
	for i := 0; i < unsorted.len; i++ {
		assert math.f64_bits(unsorted[i]) == math.f64_bits(saved[i])
	}

	// 4. Overlap rejection (samples/dst and qs/dst) + fail-closed error atomicity.
	mut shared := [0.25, 0.5, 0.75, 1.0]
	mut dst_guard := [-77.0, -77.0, -77.0]
	mut dst_small := [-77.0, -77.0]
	bad_nan := [1.0, math.nan(), 3.0]
	bad_inf := [1.0, math.inf(-1), 3.0]
	bad_q_hi := [0.5, 1.01]
	bad_q_lo := [-0.01, 0.5]
	bad_q_nan := [0.5, math.nan()]
	defer {
		unsafe {
			shared.free()
			dst_guard.free()
			dst_small.free()
			bad_nan.free()
			bad_inf.free()
			bad_q_hi.free()
			bad_q_lo.free()
			bad_q_nan.free()
		}
	}
	mut overlap_samples := unsafe { shared[..3] }
	if _ := quantiles_into(shared, qs_single, .linear_r7, mut overlap_samples) {
		assert false
	} else {
		assert_err_code(err, err_invalid_config)
	}
	mut overlap_qs := unsafe { shared[1..4] }
	if _ := quantiles_into(unsorted, shared[..3], .linear_r7, mut overlap_qs) {
		assert false
	} else {
		assert_err_code(err, err_invalid_config)
	}
	// Whole-dst trailing-tail overlap: dst[0..1] is disjoint from shared[1..3],
	// but dst[1..3] aliases samples or qs -> must fail closed without writing dst[0].
	mut tail_backing := [99.0, 0.25, 0.75]
	defer {
		unsafe { tail_backing.free() }
	}
	mut tail_dst := unsafe { tail_backing[0..3] }
	if _ := quantiles_into(tail_backing[1..3], q_half, .linear_r7, mut tail_dst) {
		assert false
	} else {
		assert_err_code(err, err_invalid_config)
	}
	if _ := quantiles_into(unsorted, tail_backing[1..2], .linear_r7, mut tail_dst) {
		assert false
	} else {
		assert_err_code(err, err_invalid_config)
	}
	assert tail_backing[0] == 99.0 && tail_backing[1] == 0.25 && tail_backing[2] == 0.75
	assert shared[0] == 0.25 && shared[1] == 0.5 && shared[2] == 0.75 && shared[3] == 1.0

	if _ := quantiles_into(unsorted, qs_single, .unset, mut dst_guard) {
		assert false
	} else {
		assert_err_code(err, err_invalid_config)
	}
	if _ := quantiles_into([]f64{}, qs_single, .linear_r7, mut dst_guard) {
		assert false
	} else {
		assert_err_code(err, err_empty_samples)
	}
	if _ := quantiles_into(unsorted, []f64{}, .linear_r7, mut dst_guard) {
		assert false
	} else {
		assert_err_code(err, err_invalid_quantile)
	}
	if _ := quantiles_into(bad_nan, qs_single, .linear_r7, mut dst_guard) {
		assert false
	} else {
		assert_err_code(err, err_nan_or_inf)
	}
	if _ := quantiles_into(bad_inf, qs_single, .linear_r7, mut dst_guard) {
		assert false
	} else {
		assert_err_code(err, err_nan_or_inf)
	}
	if _ := quantiles_into(unsorted, bad_q_hi, .linear_r7, mut dst_guard) {
		assert false
	} else {
		assert_err_code(err, err_invalid_quantile)
	}
	if _ := quantiles_into(unsorted, bad_q_lo, .linear_r7, mut dst_guard) {
		assert false
	} else {
		assert_err_code(err, err_invalid_quantile)
	}
	if _ := quantiles_into(unsorted, bad_q_nan, .linear_r7, mut dst_guard) {
		assert false
	} else {
		assert_err_code(err, err_invalid_quantile)
	}
	if _ := quantiles_into(unsorted, qs_single, .linear_r7, mut dst_small) {
		assert false
	} else {
		assert_err_code(err, err_buffer_too_small)
	}
	for v in dst_guard {
		assert v == -77.0
	}
	for v in dst_small {
		assert v == -77.0
	}
}

fn test_welch_rel_change_ci_overflow_never_marks_valid_inf() {
	b := [1e-305, 1e-305]
	c := [1e-305, 1e3]
	defer {
		unsafe {
			b.free()
			c.free()
		}
	}
	res := compare_samples(b, c, CompareConfig{
		direction:        .lower_is_better
		estimator:        .mean
		decision_rule:    .welch_and_threshold
		quantile_method:  .linear_r7
		outlier_policy:   .tukey_iqr
		alpha:            0.05
		min_effect_ratio: 0.05
		min_samples:      2
	}) or { panic(err.msg()) }
	assert res.has_rel_change
	assert res.abs_diff_ci.valid
	assert !res.has_rel_change_ci
	assert !res.rel_change_ci.valid
	assert res.verdict == .inconclusive
	assert res.inconclusive_reason == .zero_baseline

	// Extreme 1-ULP-separated 1.797e308 samples have true variance ~2e584 (+Inf) and must fail closed
	// with err_overflow rather than silently fabricating variance == 0.0.
	b_abs := [1.0, 1.0]
	c_abs := [1.7976931348623153e308, 1.7976931348623155e308]
	defer {
		unsafe {
			b_abs.free()
			c_abs.free()
		}
	}
	if _ := compare_samples(b_abs, c_abs, CompareConfig{
		direction:        .lower_is_better
		estimator:        .mean
		decision_rule:    .welch_and_threshold
		quantile_method:  .linear_r7
		outlier_policy:   .tukey_iqr
		alpha:            0.05
		min_effect_ratio: 0.05
		min_samples:      2
	}) {
		assert false
	} else {
		assert_err_code(err, err_overflow)
	}
}

fn test_unrepresentable_alpha_and_confidence_level_rejected() {
	seed := check.new_seed(7, 11, .xoshiro256ss_v1) or { panic(err.msg()) }
	b := [100.0, 100.0]
	c := [120.0, 120.0]
	s3 := [10.0, 20.0, 30.0]
	defer {
		unsafe {
			b.free()
			c.free()
			s3.free()
		}
	}
	// Tiny alpha where 1.0 - alpha == 1.0 must fail closed across compare_samples rules.
	if _ := compare_samples(b, c, CompareConfig{
		direction:        .lower_is_better
		estimator:        .mean
		decision_rule:    .welch_and_threshold
		quantile_method:  .linear_r7
		outlier_policy:   .tukey_iqr
		alpha:            1e-20
		min_effect_ratio: 0.05
		min_samples:      2
	}) {
		assert false
	} else {
		assert_err_code(err, err_invalid_confidence)
	}
	if _ := compare_samples(b, c, CompareConfig{
		direction:           .lower_is_better
		estimator:           .median
		decision_rule:       .bootstrap_ci_and_threshold
		quantile_method:     .linear_r7
		outlier_policy:      .tukey_iqr
		alpha:               1e-20
		min_effect_ratio:    0.05
		min_samples:         2
		bootstrap_seed:      seed
		bootstrap_resamples: 200
	}) {
		assert false
	} else {
		assert_err_code(err, err_invalid_confidence)
	}
	// Near-1.0 confidence level where 1.0 - 0.5 * (1.0 - level) rounds to 1.0 must fail closed.
	near_one := 1.0 - math.pow(2.0, -53)
	if _ := confidence_interval(s3, near_one, .median, .bootstrap_percentile, seed, 200) {
		assert false
	} else {
		assert_err_code(err, err_invalid_confidence)
	}
	// Alpha = nextafter(0.5, 0) where 1.0 - alpha rounds down to 0.5 must fail closed.
	near_half := math.f64_from_bits(math.f64_bits(0.5) - 1)
	if _ := compare_samples(b, c, CompareConfig{
		direction:        .lower_is_better
		estimator:        .mean
		decision_rule:    .welch_and_threshold
		quantile_method:  .linear_r7
		outlier_policy:   .tukey_iqr
		alpha:            near_half
		min_effect_ratio: 0.05
		min_samples:      2
	}) {
		assert false
	} else {
		assert_err_code(err, err_invalid_confidence)
	}
	if _ := compare_paired_ratios(b, c, PairedRatioConfig{
		direction:           .lower_is_better
		estimator:           .geometric_mean_of_ratios
		interval_semantics:  .two_sided_equal_tailed
		quantile_method:     .linear_r7
		alpha:               near_half
		min_effect_ratio:    0.05
		min_samples:         2
		bootstrap_seed:      seed
		bootstrap_resamples: 200
	}) {
		assert false
	} else {
		assert_err_code(err, err_invalid_confidence)
	}
}

fn test_student_t_large_df_precision_and_normal_tail_bound() {
	// At df = 1e12, P(|T| >= 0.001) must match the normal limit (0.999202115572178), not collapse to 1.0.
	p_small_t := student_t_two_sided_p(0.001, 1e12) or { panic(err.msg()) }
	norm_small_t := math.erfc(0.001 / math.sqrt(2.0))
	assert p_small_t < 1.0
	assert math.abs(p_small_t - norm_small_t) < 1e-11

	// Student-t has strictly heavier tails than standard Normal for every finite df > 0.
	z975 := 1.959963984540054
	large_dfs := [1e6, 1e9, 1e12]!
	for df in large_dfs {
		crit := student_t_critical(0.975, df) or { panic(err.msg()) }
		expected := z975 + (z975 * z975 * z975 + z975) / (4.0 * df)
		assert crit > z975
		assert math.abs(crit - expected) < 1e-10
		p_at_z := student_t_two_sided_p(z975, df) or { panic(err.msg()) }
		assert p_at_z > 0.05
	}
}

fn test_welch_large_scale_invariance() {
	b_unit := [1.0, 2.0]
	c_unit := [2.0, 3.0]
	b_huge := [1e200, 2e200]
	c_huge := [2e200, 3e200]
	defer {
		unsafe {
			b_unit.free()
			c_unit.free()
			b_huge.free()
			c_huge.free()
		}
	}
	w_unit := welch_t_test(b_unit, c_unit) or { panic(err.msg()) }
	w_huge := welch_t_test(b_huge, c_huge) or { panic(err.msg()) }
	assert !w_huge.degenerate
	assert math.abs(w_huge.t_stat - w_unit.t_stat) < 1e-12
	assert math.abs(w_huge.df - w_unit.df) < 1e-12
	assert math.abs(w_huge.p_value - w_unit.p_value) < 1e-12

	// High-precision equal-mean cancellation (Adv HIGH #1): exact means equal x = 3 * 2^51.
	x := f64(6755399441055744)
	mut b_eq := []f64{len: 16, cap: 16}
	mut c_eq := []f64{len: 16, cap: 16, init: x}
	defer {
		unsafe {
			b_eq.free()
			c_eq.free()
		}
	}
	for i := 0; i < 8; i++ {
		b_eq[2 * i] = x - 1.0
		b_eq[2 * i + 1] = x + 1.0
	}
	w_eq := welch_t_test(b_eq, c_eq) or { panic(err.msg()) }
	assert !w_eq.degenerate
	assert math.abs(w_eq.t_stat) < 1e-12
	assert math.abs(w_eq.df - 15.0) < 1e-12
	assert math.abs(w_eq.p_value - 1.0) < 1e-12

	// Extreme-deviation Welch scale (Adv MEDIUM #4): [-1e308]*9 + [1e308] vs [-8e307]*10
	// has |1e308 - (-8e307)| = 1.8e308 > max_f64, yet finite SE = 2e307 and exact t = 0.
	mut b_ext := []f64{len: 10, cap: 10, init: -1e308}
	b_ext[9] = 1e308
	mut c_ext := []f64{len: 10, cap: 10, init: -8e307}
	defer {
		unsafe {
			b_ext.free()
			c_ext.free()
		}
	}
	w_ext := welch_t_test(b_ext, c_ext) or { panic(err.msg()) }
	assert !w_ext.degenerate
	assert math.abs(w_ext.t_stat) < 1e-12
	assert math.abs(w_ext.p_value - 1.0) < 1e-12

	// Representable Cauchy extreme quantile above 1e300 (Adv MEDIUM #3).
	cauchy_ext := student_t_critical(1e-305, 1.0) or { panic(err.msg()) }
	expected_cauchy := -1.0 / (math.pi * 1e-305)
	assert math.abs(cauchy_ext - expected_cauchy) / math.abs(expected_cauchy) < 1e-9

	// Subnormal probability 2^-1074 at df = 2 uses log-tail bisection without subnormal rounding loss.
	p_sub := math.ldexp(1.0, -1074)
	crit_sub := student_t_critical(p_sub, 2.0) or { panic(err.msg()) }
	expected_sub := -math.exp(0.5 * 1073.0 * math.ln2)
	assert math.abs(crit_sub - expected_sub) / math.abs(expected_sub) < 1e-11

	// Adv-R2 HIGH #2: compensated anchor-shifted Welch on y = 3*2^51 + 2 equal means.
	y := f64(6755399441055746)
	mut by := []f64{len: 11, cap: 11, init: y}
	by[0] = y - 1.0
	by[1] = y + 1.0
	mut cy := []f64{len: 11, cap: 11, init: y}
	defer {
		unsafe {
			by.free()
			cy.free()
		}
	}
	wy := welch_t_test(by, cy) or { panic(err.msg()) }
	assert !wy.degenerate
	assert math.abs(wy.t_stat) < 1e-12
	assert math.abs(wy.p_value - 1.0) < 1e-12

	// Adv-R2 HIGH #1: compare_samples .welch_and_threshold agrees with Welch mean/CI on grouped large floats.
	mut b_grp := []f64{len: 64, cap: 64}
	mut c_grp := []f64{len: 64, cap: 64, init: x}
	defer {
		unsafe {
			b_grp.free()
			c_grp.free()
		}
	}
	for i := 0; i < 32; i++ {
		b_grp[i] = x + 1.0
		b_grp[32 + i] = x - 3.0
	}
	cmp_grp := compare_samples(b_grp, c_grp, CompareConfig{
		direction:        .lower_is_better
		estimator:        .mean
		decision_rule:    .welch_and_threshold
		quantile_method:  .linear_r7
		outlier_policy:   .none
		alpha:            0.05
		min_effect_ratio: 0.0
		min_samples:      2
	}) or { panic(err.msg()) }
	assert cmp_grp.abs_diff > 0.0
	assert cmp_grp.welch.t_stat > 0.0
	assert cmp_grp.abs_diff_ci.lower > 0.0
	assert cmp_grp.verdict == .regressed

	// Adv-R2 MED #1: subnormal scale invariance at u = 2^-1074 ([u, 2u] vs [2u, 3u]).
	u := math.ldexp(1.0, -1074)
	b_sub := [u, 2.0 * u]
	c_sub := [2.0 * u, 3.0 * u]
	defer {
		unsafe {
			b_sub.free()
			c_sub.free()
		}
	}
	w_sub := welch_t_test(b_sub, c_sub) or { panic(err.msg()) }
	assert !w_sub.degenerate
	assert math.abs(w_sub.t_stat - w_unit.t_stat) < 1e-12
	assert math.abs(w_sub.p_value - w_unit.p_value) < 1e-12

	// Adv-R2 MED #4: unknown non-zero enum values fail closed in CompareConfig.validate().
	bad_q_val := 99
	bad_enum_cfg := CompareConfig{
		direction:        .lower_is_better
		estimator:        .mean
		decision_rule:    .welch_and_threshold
		quantile_method:  unsafe { QuantileMethod(bad_q_val) }
		outlier_policy:   .none
		alpha:            0.05
		min_effect_ratio: 0.05
		min_samples:      2
	}
	if _ := bad_enum_cfg.validate() {
		assert false
	} else {
		assert_err_code(err, err_invalid_config)
	}

	// Adv-R3 HIGH #1: Welch threshold uses CI difference (0.25/x < 0.5/x) -> .no_change, not .regressed.
	mut a_h1 := []f64{len: 64, cap: 64}
	mut b_h1 := []f64{len: 64, cap: 64}
	defer {
		unsafe {
			a_h1.free()
			b_h1.free()
		}
	}
	for i := 0; i < 64; i++ {
		a_h1[i] = if i < 40 { x } else { x + 1.0 }
		b_h1[i] = if i < 24 { x } else { x + 1.0 }
	}
	cmp_h1 := compare_samples(a_h1, b_h1, CompareConfig{
		direction:        .lower_is_better
		estimator:        .mean
		decision_rule:    .welch_and_threshold
		quantile_method:  .linear_r7
		outlier_policy:   .none
		alpha:            0.05
		min_effect_ratio: 0.5 / x
		min_samples:      2
	}) or { panic(err.msg()) }
	assert math.abs(cmp_h1.abs_diff - 0.25) < 1e-12
	assert cmp_h1.verdict == .no_change

	// Adv-R3 HIGH #2: subnormal [u, 2u]*32 vs [2u]*64 preserves relative CI -> .regressed.
	mut a_sub64 := []f64{len: 64, cap: 64}
	mut b_sub64 := []f64{len: 64, cap: 64, init: 2.0 * u}
	defer {
		unsafe {
			a_sub64.free()
			b_sub64.free()
		}
	}
	for i := 0; i < 32; i++ {
		a_sub64[2 * i] = u
		a_sub64[2 * i + 1] = 2.0 * u
	}
	cmp_sub64 := compare_samples(a_sub64, b_sub64, CompareConfig{
		direction:        .lower_is_better
		estimator:        .mean
		decision_rule:    .welch_and_threshold
		quantile_method:  .linear_r7
		outlier_policy:   .none
		alpha:            0.05
		min_effect_ratio: 0.05
		min_samples:      2
	}) or { panic(err.msg()) }
	assert cmp_sub64.has_rel_change && cmp_sub64.has_rel_change_ci
	assert math.abs(cmp_sub64.rel_change - (1.0 / 3.0)) < 1e-12
	assert cmp_sub64.verdict == .regressed

	// Adv-R3 MED #1: public welch_t_test handles [-1e308,-5e307] vs [1e308,1.5e308] cleanly.
	a_opp := [-1e308, -5e307]
	b_opp := [1e308, 1.5e308]
	defer {
		unsafe {
			a_opp.free()
			b_opp.free()
		}
	}
	w_opp := welch_t_test(a_opp, b_opp) or { panic(err.msg()) }
	assert !w_opp.degenerate
	assert math.abs(w_opp.t_stat - math.sqrt(32.0)) < 1e-12
	assert math.abs(w_opp.df - 2.0) < 1e-12

	// Adv-R3 MED #2: opposite-sign cancellation [1e16, -1e16, 1] & [1, -1e16, 1e16] -> exact 1/3;
	// grouped [x+1]*32 ++ [x-3]*32 variance == 256/63.
	s_opp1 := [1e16, -1e16, 1.0]
	s_opp2 := [1.0, -1e16, 1e16]
	defer {
		unsafe {
			s_opp1.free()
			s_opp2.free()
		}
	}
	scfg_none := SummaryConfig{
		quantile_method: .linear_r7
		outlier_policy:  .none
		trim_fraction:   0.0
	}
	sum_opp1 := summarize(s_opp1, scfg_none) or { panic(err.msg()) }
	sum_opp2 := summarize(s_opp2, scfg_none) or { panic(err.msg()) }
	assert math.abs(sum_opp1.mean - (1.0 / 3.0)) < 1e-12
	assert math.abs(sum_opp2.mean - (1.0 / 3.0)) < 1e-12
	sum_grp := summarize(b_grp, scfg_none) or { panic(err.msg()) }
	assert math.abs(sum_grp.variance - (256.0 / 63.0)) < 1e-12
	assert sum_grp.mean == sum_grp.trimmed_mean

	// Rev-R3 M1: confidence_interval(.student_t / .bootstrap_percentile) and bootstrap compare_samples
	// agree on grouped 3*2^51 samples (100*x ++ 100*(x+2)), and wider spread (+/-10) brackets strictly.
	mut big_grp := []f64{len: 200, cap: 200}
	mut big_grp_sh := []f64{len: 200, cap: 200}
	mut big_wide := []f64{len: 200, cap: 200}
	defer {
		unsafe {
			big_grp.free()
			big_grp_sh.free()
			big_wide.free()
		}
	}
	for i := 0; i < 200; i++ {
		big_grp[i] = if i < 100 { x } else { x + 2.0 }
		big_grp_sh[i] = big_grp[i] + 1.0
		big_wide[i] = if i < 100 { x } else { x + 20.0 }
	}
	ci_t_big := confidence_interval(big_grp, 0.95, .mean, .student_t, check.Seed{}, 0) or {
		panic(err.msg())
	}
	assert ci_t_big.estimate == x + 1.0
	assert ci_t_big.lower <= x + 1.0 && ci_t_big.upper >= x + 1.0
	ci_t_wide := confidence_interval(big_wide, 0.95, .mean, .student_t, check.Seed{}, 0) or {
		panic(err.msg())
	}
	assert ci_t_wide.estimate == x + 10.0
	assert ci_t_wide.lower < x + 10.0 && ci_t_wide.upper > x + 10.0
	seed_m1 := check.new_seed(101, 202, .xoshiro256ss_v1) or { panic(err.msg()) }
	ci_b_big := confidence_interval(big_grp, 0.95, .mean, .bootstrap_percentile, seed_m1,
		200) or { panic(err.msg()) }
	assert ci_b_big.estimate == x + 1.0
	assert ci_b_big.lower <= x + 1.0 && ci_b_big.upper >= x + 1.0
	cmp_boot_big := compare_samples(big_grp, big_grp_sh, CompareConfig{
		direction:           .lower_is_better
		estimator:           .mean
		decision_rule:       .bootstrap_ci_and_threshold
		quantile_method:     .linear_r7
		outlier_policy:      .none
		alpha:               0.05
		min_effect_ratio:    0.0
		min_samples:         2
		bootstrap_seed:      seed_m1
		bootstrap_resamples: 200
	}) or { panic(err.msg()) }
	assert cmp_boot_big.verdict == .regressed

	// Adv-R4 HIGH #1: mixed-scale [u, 2u]*32 vs [2^-960]*64 preserves subnormal baseline mean -> .no_change.
	mut b_mix := []f64{len: 64, cap: 64, init: math.ldexp(1.0, -960)}
	defer {
		unsafe { b_mix.free() }
	}
	cmp_mix := compare_samples(a_sub64, b_mix, CompareConfig{
		direction:        .lower_is_better
		estimator:        .mean
		decision_rule:    .welch_and_threshold
		quantile_method:  .linear_r7
		outlier_policy:   .none
		alpha:            0.05
		min_effect_ratio: 0.8 * math.ldexp(1.0, 114)
		min_samples:      2
	}) or { panic(err.msg()) }
	assert cmp_mix.verdict == .no_change

	// Adv-R4 MED #1: subnormal [u, 2u] Student-t 95% CI rounds to exact [-5u, 8u] (never [2u, 2u]).
	ci_sub := confidence_interval(b_sub, 0.95, .mean, .student_t, check.Seed{}, 0) or {
		panic(err.msg())
	}
	assert ci_sub.lower == -5.0 * u && ci_sub.upper == 8.0 * u

	// Adv-R4 MED #3: ExactSum permutation invariance across 36-order cancellation span.
	p_wide1 := [1e36, 1e16, 1.0, -1e16, -1e36]
	p_wide2 := [1e36, -1e36, 1e16, -1e16, 1.0]
	defer {
		unsafe {
			p_wide1.free()
			p_wide2.free()
		}
	}
	sw1 := summarize(p_wide1, scfg_none) or { panic(err.msg()) }
	sw2 := summarize(p_wide2, scfg_none) or { panic(err.msg()) }
	assert sw1.mean == 0.2 && sw2.mean == 0.2

	// Adv-R5 HIGH #2: [1, 1] vs [-1e36, -1] mean bootstrap (no anchor-subtraction loss on [-1, -1] draws) -> .improved.
	b_neg_base := [1.0, 1.0]
	c_neg_wide := [-1e36, -1.0]
	defer {
		unsafe {
			b_neg_base.free()
			c_neg_wide.free()
		}
	}
	cmp_neg_boot := compare_samples(b_neg_base, c_neg_wide, CompareConfig{
		direction:           .lower_is_better
		estimator:           .mean
		decision_rule:       .bootstrap_ci_and_threshold
		quantile_method:     .linear_r7
		outlier_policy:      .none
		alpha:               0.05
		min_effect_ratio:    0.05
		min_samples:         2
		bootstrap_seed:      seed_m1
		bootstrap_resamples: 200
	}) or { panic(err.msg()) }
	assert cmp_neg_boot.verdict == .improved

	// Adv-R5 LOW: [1, 2, 5, 7] and reversed [7, 5, 2, 1] produce bit-identical mean, variance, and std_dev.
	p_fwd := [1.0, 2.0, 5.0, 7.0]
	p_rev := [7.0, 5.0, 2.0, 1.0]
	defer {
		unsafe {
			p_fwd.free()
			p_rev.free()
		}
	}
	sfwd := summarize(p_fwd, scfg_none) or { panic(err.msg()) }
	srev := summarize(p_rev, scfg_none) or { panic(err.msg()) }
	assert math.f64_bits(sfwd.mean) == math.f64_bits(srev.mean)
	assert math.f64_bits(sfwd.variance) == math.f64_bits(srev.variance)
	assert math.f64_bits(sfwd.std_dev) == math.f64_bits(srev.std_dev)

	// Rev-R6 M-1: constant non-dyadic [0.1, 0.1, 0.1] must have exact 0.0 variance even under -O2 -mfma.
	c_non_dyadic := [0.1, 0.1, 0.1]
	defer {
		unsafe { c_non_dyadic.free() }
	}
	s_nd := summarize(c_non_dyadic, scfg_none) or { panic(err.msg()) }
	assert s_nd.variance == 0.0 && s_nd.std_dev == 0.0 && s_nd.std_err == 0.0

	// Adv-R6 MED #1: .conservative_all on subnormal [u, 2u]*32 vs [2u]*64 uses scaled Welch sign -> .regressed.
	cmp_cons_sub := compare_samples(a_sub64, b_sub64, CompareConfig{
		direction:           .lower_is_better
		estimator:           .mean
		decision_rule:       .conservative_all
		quantile_method:     .linear_r7
		outlier_policy:      .none
		alpha:               0.05
		min_effect_ratio:    0.05
		min_samples:         2
		bootstrap_seed:      seed_m1
		bootstrap_resamples: 200
	}) or { panic(err.msg()) }
	assert cmp_cons_sub.verdict == .regressed

	// Adv-R7 MED #3: non-constant [1e-300, 2e-300] vs constant [1e300, 1e300] fails closed with err_overflow
	// instead of fabricating a degenerate Welch result when pair scaling flushes the small group to zero.
	a_tiny300 := [1e-300, 2e-300]
	b_huge300 := [1e300, 1e300]
	defer {
		unsafe {
			a_tiny300.free()
			b_huge300.free()
		}
	}
	if _ := welch_t_test(a_tiny300, b_huge300) {
		assert false
	} else {
		assert_err_code(err, err_overflow)
	}

	// Adv-R8 MED #1: 32 reps of [2^52, 2^52 + 1] Student-t 95% CI rounds to [2^52, 2^52 + 1] (not [2^52, 2^52]).
	p52 := math.ldexp(1.0, 52)
	mut reps52 := []f64{len: 64, cap: 64}
	defer {
		unsafe { reps52.free() }
	}
	for i := 0; i < 32; i++ {
		reps52[2 * i] = p52
		reps52[2 * i + 1] = p52 + 1.0
	}
	ci_52 := confidence_interval(reps52, 0.95, .mean, .student_t, check.Seed{}, 0) or {
		panic(err.msg())
	}
	assert ci_52.lower == p52 && ci_52.upper == p52 + 1.0

	// Adv-R8 LOW: signed-zero reversal preserves bit-exact min (-0.0) and max (+0.0).
	nz := math.copysign(0.0, -1.0)
	sz_f := [0.0, nz]
	sz_r := [nz, 0.0]
	defer {
		unsafe {
			sz_f.free()
			sz_r.free()
		}
	}
	sfz := summarize(sz_f, scfg_none) or { panic(err.msg()) }
	srz := summarize(sz_r, scfg_none) or { panic(err.msg()) }
	assert math.f64_bits(sfz.min) == math.f64_bits(srz.min)
	assert math.f64_bits(sfz.max) == math.f64_bits(srz.max)
	assert math.f64_bits(sfz.min) == math.f64_bits(nz) && math.f64_bits(sfz.max) == u64(0)

	// Adv-Signoff6 MED #3: two-band bootstrap scaling preserves positive observations on [1e-300, 1e300]
	// and total-cancellation draws [1e-320, 1e300, -1e300] without flushing tiny terms to zero.
	mix_300 := [1e-300, 1e300]
	defer {
		unsafe { mix_300.free() }
	}
	ci_mix300 := confidence_interval(mix_300, 0.95, .mean, .bootstrap_percentile, seed_m1,
		200) or { panic(err.msg()) }
	assert ci_mix300.estimate == 5e299
	assert ci_mix300.lower == 1e-300
	assert ci_mix300.upper == 1e300

	mix_cancel := [1e-320, 1e300, -1e300]
	defer {
		unsafe { mix_cancel.free() }
	}
	ci_cancel := confidence_interval(mix_cancel, 0.95, .mean, .bootstrap_percentile, seed_m1,
		200) or { panic(err.msg()) }
	assert math.abs(ci_cancel.estimate - (1e-320 / 3.0)) <= math.ldexp(1.0, -1073)

	// Mixed-scale compare_samples bootstrap crossing the 2^-500 band boundary with finite ratios.
	mix_cross := [1e-300, 1e-100]
	tiny_pair := [1e-300, 1e-300]
	hi_pair := [1e-100, 1e-100]
	defer {
		unsafe {
			mix_cross.free()
			tiny_pair.free()
			hi_pair.free()
		}
	}
	cmp_mix_boot := compare_samples(mix_cross, mix_cross, CompareConfig{
		direction:           .lower_is_better
		estimator:           .mean
		decision_rule:       .bootstrap_ci_and_threshold
		quantile_method:     .linear_r7
		outlier_policy:      .none
		alpha:               0.05
		min_effect_ratio:    0.05
		min_samples:         2
		bootstrap_seed:      seed_m1
		bootstrap_resamples: 200
	}) or { panic(err.msg()) }
	assert cmp_mix_boot.abs_diff == 0.0
	assert cmp_mix_boot.has_rel_change && cmp_mix_boot.rel_change == 0.0
	assert cmp_mix_boot.has_rel_change_ci
	assert cmp_mix_boot.verdict == .inconclusive
	assert cmp_mix_boot.inconclusive_reason == .high_noise_ci_spans_threshold
	cmp_tiny_vs_hi := compare_samples(tiny_pair, hi_pair, CompareConfig{
		direction:           .lower_is_better
		estimator:           .mean
		decision_rule:       .bootstrap_ci_and_threshold
		quantile_method:     .linear_r7
		outlier_policy:      .none
		alpha:               0.05
		min_effect_ratio:    0.05
		min_samples:         2
		bootstrap_seed:      seed_m1
		bootstrap_resamples: 200
	}) or { panic(err.msg()) }
	assert cmp_tiny_vs_hi.baseline_estimate == 1e-300
	assert cmp_tiny_vs_hi.has_rel_change && cmp_tiny_vs_hi.has_rel_change_ci
	assert cmp_tiny_vs_hi.verdict == .regressed

	// Adv-Signoff7 HIGH #1: aligned two-band ExactMean subtraction across the 2^-500 band boundary
	// ([x]*64 vs [x]*48 ++ [nextafter(x, 0)]*16) preserves 106-bit difference -> .improved.
	x500 := math.ldexp(1.0, -500)
	p500 := math.f64_from_bits(math.f64_bits(x500) - 1)
	mut b500 := []f64{len: 64, cap: 64, init: x500}
	mut c500 := []f64{len: 64, cap: 64, init: x500}
	defer {
		unsafe {
			b500.free()
			c500.free()
		}
	}
	for i := 48; i < 64; i++ {
		c500[i] = p500
	}
	cmp_500 := compare_samples(b500, c500, CompareConfig{
		direction:           .lower_is_better
		estimator:           .mean
		decision_rule:       .bootstrap_ci_and_threshold
		quantile_method:     .linear_r7
		outlier_policy:      .none
		alpha:               0.05
		min_effect_ratio:    0.0
		min_samples:         2
		bootstrap_seed:      seed_m1
		bootstrap_resamples: 200
	}) or { panic(err.msg()) }
	assert cmp_500.has_rel_change_ci
	assert cmp_500.rel_change_ci.upper < 0.0
	assert cmp_500.verdict == .improved

	// Adv-Signoff7 MED #1: no synthetic sticky bit reverses [1, 2^-200, 0, 0] vs [1, 2^-600, 0, 0].
	b_r200 := [1.0, math.ldexp(1.0, -200), 0.0, 0.0]
	c_r600 := [1.0, math.ldexp(1.0, -600), 0.0, 0.0]
	defer {
		unsafe {
			b_r200.free()
			c_r600.free()
		}
	}
	cmp_res_sign := compare_samples(b_r200, c_r600, CompareConfig{
		direction:        .lower_is_better
		estimator:        .mean
		decision_rule:    .welch_and_threshold
		quantile_method:  .linear_r7
		outlier_policy:   .none
		alpha:            0.05
		min_effect_ratio: 0.0
		min_samples:      2
	}) or { panic(err.msg()) }
	assert cmp_res_sign.abs_diff == -math.ldexp(1.0, -202)

	// Adv-Signoff7 MED #2: Student-t CI uses exact_mean_auto on [2^1000, -2^1000, 2^-1000, 0] -> 2^-1002.
	cancel_1000 := [math.ldexp(1.0, 1000), -math.ldexp(1.0, 1000), math.ldexp(1.0, -1000), 0.0]
	defer {
		unsafe { cancel_1000.free() }
	}
	ci_t_1000 := confidence_interval(cancel_1000, 0.95, .mean, .student_t, check.Seed{},
		0) or { panic(err.msg()) }
	assert ci_t_1000.estimate == math.ldexp(1.0, -1002)

	// Adv-Signoff7 MED #3: Welch relative CI estimate preserves subnormal cancellation residuals
	// on [2^-500, -2^-500, 4u] vs [2^-500, -2^-500, 5u] -> exact 0.25.
	b_c4 := [x500, -x500, 4.0 * u]
	c_c5 := [x500, -x500, 5.0 * u]
	defer {
		unsafe {
			b_c4.free()
			c_c5.free()
		}
	}
	cmp_c45 := compare_samples(b_c4, c_c5, CompareConfig{
		direction:        .lower_is_better
		estimator:        .mean
		decision_rule:    .welch_and_threshold
		quantile_method:  .linear_r7
		outlier_policy:   .none
		alpha:            0.05
		min_effect_ratio: 0.0
		min_samples:      2
	}) or { panic(err.msg()) }
	assert cmp_c45.has_rel_change && cmp_c45.has_rel_change_ci
	assert math.abs(cmp_c45.rel_change - 0.25) < 1e-12
	assert math.abs(cmp_c45.rel_change_ci.estimate - 0.25) < 1e-12

	// Adv-Signoff8 MED #1: pre-division exact sum subtraction on repeating binary quotients
	// ([x, 0, 0] vs [x]*5 ++ [15] ++ [0]*9, x = 2^500 + 2^448) yields exact +1.0 (not -2^392).
	x_rep := math.ldexp(1.0, 500) + math.ldexp(1.0, 448)
	b_rep := [x_rep, 0.0, 0.0]
	c_rep := [x_rep, x_rep, x_rep, x_rep, x_rep, 15.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0,
		0.0]
	defer {
		unsafe {
			b_rep.free()
			c_rep.free()
		}
	}
	w_rep := welch_t_test(b_rep, c_rep) or { panic(err.msg()) }
	assert w_rep.has_t_stat && w_rep.t_stat > 0.0
	cmp_rep := compare_samples(b_rep, c_rep, CompareConfig{
		direction:        .lower_is_better
		estimator:        .mean
		decision_rule:    .welch_and_threshold
		quantile_method:  .linear_r7
		outlier_policy:   .none
		alpha:            0.05
		min_effect_ratio: 0.0
		min_samples:      2
	}) or { panic(err.msg()) }
	assert cmp_rep.abs_diff == 1.0

	// Adv-Signoff8 MED #2: representable Student-t CI on [-1.5e308, 1.5e308] at level 0.51 succeeds
	// even though unscaled sample std_dev exceeds max_f64.
	wide_pair := [-1.5e308, 1.5e308]
	defer {
		unsafe { wide_pair.free() }
	}
	ci_wide := confidence_interval(wide_pair, 0.51, .mean, .student_t, check.Seed{}, 0) or {
		panic(err.msg())
	}
	assert ci_wide.estimate == 0.0
	assert math.abs(ci_wide.upper - 1.5478799239207435e308) / 1.5478799239207435e308 < 1e-12
	assert ci_wide.lower == -ci_wide.upper

	// Rev-Signoff8 LOW: low-band sticky tie-breaking and exact cross-band Welch difference.
	tie_up := [4.0, math.ldexp(1.0, -51), math.ldexp(1.0, -600), 0.0]
	tie_dn := [4.0, 3.0 * math.ldexp(1.0, -51), -math.ldexp(1.0, -600), 0.0]
	tie_base := [4.0, math.ldexp(1.0, -51), 0.0, 0.0]
	defer {
		unsafe {
			tie_up.free()
			tie_dn.free()
			tie_base.free()
		}
	}
	s_tu := summarize(tie_up, scfg_none) or { panic(err.msg()) }
	s_td := summarize(tie_dn, scfg_none) or { panic(err.msg()) }
	assert math.f64_bits(s_tu.mean) == u64(0x3ff0000000000001)
	assert math.f64_bits(s_td.mean) == u64(0x3ff0000000000001)
	w_tie := welch_t_test(tie_base, tie_up) or { panic(err.msg()) }
	assert w_tie.has_t_stat && w_tie.t_stat > 0.0
}

fn test_signoff9_exact_threshold_ratio_no_1ulp_overshoot() {
	// Adv-Signoff9 #1: [1.17]*15 vs [1.2285]*2 at exact threshold 0.05 has exact relative
	// change slightly below 0.05 (no 1-ULP overshoot to 0.05000000000000001 -> .no_change).
	mut b15 := []f64{len: 15, cap: 15, init: 1.17}
	mut c2 := []f64{len: 2, cap: 2, init: 1.2285}
	defer {
		unsafe {
			b15.free()
			c2.free()
		}
	}
	cmp_w := compare_samples(b15, c2, CompareConfig{
		direction:        .lower_is_better
		estimator:        .mean
		decision_rule:    .welch_and_threshold
		quantile_method:  .linear_r7
		outlier_policy:   .none
		alpha:            0.05
		min_effect_ratio: 0.05
		min_samples:      2
	}) or { panic(err.msg()) }
	assert cmp_w.has_rel_change && cmp_w.has_rel_change_ci
	assert cmp_w.rel_change <= 0.05
	assert cmp_w.rel_change_ci.upper <= 0.05
	assert cmp_w.verdict == .no_change

	seed := check.new_seed(91, 92, .xoshiro256ss_v1) or { panic(err.msg()) }
	cmp_b := compare_samples(b15, c2, CompareConfig{
		direction:           .lower_is_better
		estimator:           .mean
		decision_rule:       .bootstrap_ci_and_threshold
		quantile_method:     .linear_r7
		outlier_policy:      .none
		alpha:               0.05
		min_effect_ratio:    0.05
		min_samples:         2
		bootstrap_seed:      seed
		bootstrap_resamples: 200
	}) or { panic(err.msg()) }
	assert cmp_b.has_rel_change_ci && cmp_b.rel_change_ci.upper <= 0.05
	assert cmp_b.verdict == .no_change

	// Repeating-quotient double-rounding edge: na=15, nb=5, exact rel <= 0.05 must stay .no_change.
	sa_v := 1.0 + 34.0 * math.ldexp(1.0, -52)
	sb_v := math.f64_from_bits(math.f64_bits(sa_v * (5.0 / 15.0) * 1.05))
	mut b_rep := []f64{len: 15, cap: 15, init: 0.0}
	mut c_rep := []f64{len: 5, cap: 5, init: 0.0}
	b_rep[0] = sa_v
	c_rep[0] = sb_v
	defer {
		unsafe {
			b_rep.free()
			c_rep.free()
		}
	}
	cmp_rep := compare_samples(b_rep, c_rep, CompareConfig{
		direction:        .lower_is_better
		estimator:        .mean
		decision_rule:    .welch_and_threshold
		quantile_method:  .linear_r7
		outlier_policy:   .none
		alpha:            0.05
		min_effect_ratio: 0.05
		min_samples:      2
	}) or { panic(err.msg()) }
	assert cmp_rep.rel_change <= 0.05
}

fn test_signoff9_extreme_alpha_symmetric_lower_tail_t_crit() {
	// Adv-Signoff9 #2: alpha = 3 * 2^-53 loses 33.3% tail accuracy via 1.0 - 0.5*alpha;
	// symmetric -student_t_critical(0.5 * alpha, df) preserves exact tail probability.
	alpha := 3.0 * math.ldexp(1.0, -53)
	level := 1.0 - alpha
	pair := [0.0, 2.0]
	defer {
		unsafe { pair.free() }
	}
	expected_t1 := -student_t_critical(0.5 * alpha, 1.0) or { panic(err.msg()) }
	ci := confidence_interval(pair, level, .mean, .student_t, check.Seed{}, 0) or {
		panic(err.msg())
	}
	half_w := ci.upper - ci.estimate
	assert math.abs(half_w - expected_t1) / expected_t1 < 1e-10

	cmp := compare_samples(pair, pair, CompareConfig{
		direction:        .lower_is_better
		estimator:        .mean
		decision_rule:    .welch_and_threshold
		quantile_method:  .linear_r7
		outlier_policy:   .none
		alpha:            alpha
		min_effect_ratio: 0.05
		min_samples:      2
	}) or { panic(err.msg()) }
	expected_t2 := -student_t_critical(0.5 * alpha, 2.0) or { panic(err.msg()) }
	expected_w := expected_t2 * math.sqrt(2.0)
	assert cmp.abs_diff_ci.valid
	assert math.abs(cmp.abs_diff_ci.upper - expected_w) / expected_w < 1e-10
}

fn test_signoff9_constant_sample_ci_no_1ulp_drift() {
	// Adv-Signoff9 #3: constant sample [0.1, 0.1, 0.1] must produce exact 0.1 endpoints
	// without 0.3 / 3.0 1-ULP drift in both Student-t and bootstrap percentile CIs.
	c01 := [0.1, 0.1, 0.1]
	defer {
		unsafe { c01.free() }
	}
	ci_t := confidence_interval(c01, 0.95, .mean, .student_t, check.Seed{}, 0) or {
		panic(err.msg())
	}
	assert ci_t.estimate == 0.1 && ci_t.lower == 0.1 && ci_t.upper == 0.1

	seed := check.new_seed(93, 94, .xoshiro256ss_v1) or { panic(err.msg()) }
	ci_b := confidence_interval(c01, 0.95, .mean, .bootstrap_percentile, seed, 200) or {
		panic(err.msg())
	}
	assert ci_b.estimate == 0.1 && ci_b.lower == 0.1 && ci_b.upper == 0.1
}

fn test_round1_review_exact_rounding_and_cross_rule_invariants() {
	scfg := SummaryConfig{
		quantile_method: .linear_r7
		outlier_policy:  .none
		trim_fraction:   0.0
	}
	u := math.ldexp(1.0, -1074)

	// Rev-R1 MED #1: wide-span half-ULP tie [2^1000, 2^947, 2^-400, 0.0] rounds up via 3-band sticky.
	wide_tie := [math.ldexp(1.0, 1000), math.ldexp(1.0, 947), math.ldexp(1.0, -400), 0.0]
	defer {
		unsafe { wide_tie.free() }
	}
	ci_wt := confidence_interval(wide_tie, 0.95, .mean, .student_t, check.Seed{}, 0) or {
		panic(err.msg())
	}
	assert math.f64_bits(ci_wt.estimate) == math.f64_bits(math.ldexp(1.0 + math.ldexp(1.0, -52),
		998))

	// Adv-R1 MED #4: cross-band cancellation residual -2^-552 must not override larger low-band +2^-501.
	xband := [4.0, math.ldexp(1.0, -51), math.ldexp(1.0, -500),
		-(math.ldexp(1.0, -500) + math.ldexp(1.0, -552)), math.ldexp(1.0, -501), 0.0, 0.0, 0.0]
	defer {
		unsafe { xband.free() }
	}
	sxb := summarize(xband, scfg) or { panic(err.msg()) }
	assert math.f64_bits(sxb.mean) == math.f64_bits(0.5 + math.ldexp(1.0, -53))

	// Adv-R1 MED #5A: subnormal mean [6755399441055746 * u, 0, 0] rounds once onto subnormal lattice (2251799813685249u).
	sub_m := [6755399441055746.0 * u, 0.0, 0.0]
	defer {
		unsafe { sub_m.free() }
	}
	ssm := summarize(sub_m, scfg) or { panic(err.msg()) }
	assert ssm.mean == 2251799813685249.0 * u

	// Adv-R1 MED #5B: subnormal relative change [4, u] vs [4, 7u] = 6u/(4+u) < 1.5u rounds to 1u.
	b_subr := [4.0, u]
	c_subr := [4.0, 7.0 * u]
	defer {
		unsafe {
			b_subr.free()
			c_subr.free()
		}
	}
	cmp_subr := compare_samples(b_subr, c_subr, CompareConfig{
		direction:        .lower_is_better
		estimator:        .mean
		decision_rule:    .welch_and_threshold
		quantile_method:  .linear_r7
		outlier_policy:   .none
		alpha:            0.05
		min_effect_ratio: 0.05
		min_samples:      2
	}) or { panic(err.msg()) }
	assert cmp_subr.has_rel_change && cmp_subr.rel_change == u

	// Adv-R1 HIGH #2: provisional quotient overflow boundary [b]*3 vs [b*max_f64]*3 resolves to finite max_f64.
	b_ovf := math.ldexp(0.9, -1000)
	c_ovf := b_ovf * math.max_f64
	b_h2 := [b_ovf, b_ovf, b_ovf]
	c_h2 := [c_ovf, c_ovf, c_ovf]
	defer {
		unsafe {
			b_h2.free()
			c_h2.free()
		}
	}
	cmp_h2 := compare_samples(b_h2, c_h2, CompareConfig{
		direction:        .lower_is_better
		estimator:        .mean
		decision_rule:    .welch_and_threshold
		quantile_method:  .linear_r7
		outlier_policy:   .none
		alpha:            0.05
		min_effect_ratio: 0.05
		min_samples:      2
	}) or { panic(err.msg()) }
	assert cmp_h2.has_rel_change && cmp_h2.rel_change == math.max_f64
	assert cmp_h2.has_rel_change_ci && cmp_h2.verdict == .regressed

	// Adv-R1 HIGH #1: cross-rule verdict consistency on [3]*10 vs [4]*10 at threshold 1.0/3.0.
	mut b3 := []f64{len: 10, cap: 10, init: 3.0}
	mut c4 := []f64{len: 10, cap: 10, init: 4.0}
	defer {
		unsafe {
			b3.free()
			c4.free()
		}
	}
	thresh := 1.0 / 3.0
	seed := check.new_seed(95, 96, .xoshiro256ss_v1) or { panic(err.msg()) }
	cmp_w34 := compare_samples(b3, c4, CompareConfig{
		direction:        .lower_is_better
		estimator:        .mean
		decision_rule:    .welch_and_threshold
		quantile_method:  .linear_r7
		outlier_policy:   .none
		alpha:            0.05
		min_effect_ratio: thresh
		min_samples:      2
	}) or { panic(err.msg()) }
	cmp_b34 := compare_samples(b3, c4, CompareConfig{
		direction:           .lower_is_better
		estimator:           .mean
		decision_rule:       .bootstrap_ci_and_threshold
		quantile_method:     .linear_r7
		outlier_policy:      .none
		alpha:               0.05
		min_effect_ratio:    thresh
		min_samples:         2
		bootstrap_seed:      seed
		bootstrap_resamples: 200
	}) or { panic(err.msg()) }
	cmp_c34 := compare_samples(b3, c4, CompareConfig{
		direction:           .lower_is_better
		estimator:           .mean
		decision_rule:       .conservative_all
		quantile_method:     .linear_r7
		outlier_policy:      .none
		alpha:               0.05
		min_effect_ratio:    thresh
		min_samples:         2
		bootstrap_seed:      seed
		bootstrap_resamples: 200
	}) or { panic(err.msg()) }
	assert cmp_w34.rel_change == thresh && cmp_b34.rel_change == thresh
		&& cmp_c34.rel_change == thresh
	assert cmp_w34.verdict == .no_change
	assert cmp_b34.verdict == .no_change
	assert cmp_c34.verdict == .no_change

	// Adv-R2 LOW #4: negative underflowed exact quotient [-u, 0.0] preserves -0.0 sign bit.
	neg_uf := [-u, 0.0]
	defer {
		unsafe { neg_uf.free() }
	}
	s_nuf := summarize(neg_uf, scfg) or { panic(err.msg()) }
	assert math.f64_bits(s_nuf.mean) == (u64(1) << 63)
}
