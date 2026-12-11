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
