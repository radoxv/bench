module analysis

import check
import check.numerics
import math

fn approx_tol(abs_tol f64, rel_tol f64) numerics.Tolerance {
	return numerics.tol_abs_or_rel(abs_tol, rel_tol, .max_abs) or { panic(err.msg()) }
}

fn check_close(a f64, b f64, abs_tol f64, rel_tol f64) bool {
	res := numerics.compare(a, b, approx_tol(abs_tol, rel_tol), numerics.reject_non_finite_mode()) or {
		return false
	}
	return res.passed
}

fn test_law_order_statistic_monotonicity_and_bounds() {
	seed := check.new_seed(101, 202, .xoshiro256ss_v1) or { panic(err.msg()) }
	mut rng := seed.rng() or { panic(err.msg()) }

	for trial := 0; trial < 25; trial++ {
		n := 1 + int(rng.next_u64_bounded(40) or { panic(err.msg()) })
		mut data := []f64{len: n, cap: n}
		for i := 0; i < n; i++ {
			data[i] = rng.uniform_f64(-50.0, 500.0) or { panic(err.msg()) }
		}
		methods := [QuantileMethod.nearest_rank, QuantileMethod.linear_r7]!
		for m_idx := 0; m_idx < methods.len; m_idx++ {
			method := methods[m_idx]
			s := summarize(data, SummaryConfig{
				quantile_method: method
				outlier_policy:  .tukey_iqr
				trim_fraction:   0.1
			}) or { panic(err.msg()) }
			assert s.min <= s.p05
			assert s.p05 <= s.p25
			assert s.p25 <= s.p50
			assert s.p50 <= s.p75
			assert s.p75 <= s.p90
			assert s.p90 <= s.p95
			assert s.p95 <= s.p99
			assert s.p99 <= s.p999
			assert s.p999 <= s.max
		}
		unsafe { data.free() }
	}
}

fn test_law_permutation_invariance_and_affine_equivariance() {
	seed := check.new_seed(303, 404, .xoshiro256ss_v1) or { panic(err.msg()) }
	mut rng := seed.rng() or { panic(err.msg()) }

	base := [12.5, 4.0, 9.25, 100.0, 15.0, 12.5, 7.75, 22.0, 18.5, 6.0]
	defer {
		unsafe { base.free() }
	}
	mut perm := []f64{len: base.len, cap: base.len}
	defer {
		unsafe { perm.free() }
	}
	for i := 0; i < base.len; i++ {
		perm[i] = base[i]
	}
	// Fisher-Yates shuffle
	for i := perm.len - 1; i > 0; i-- {
		j := int(rng.next_u64_bounded(u64(i + 1)) or { panic(err.msg()) })
		tmp := perm[i]
		perm[i] = perm[j]
		perm[j] = tmp
	}

	cfg := SummaryConfig{
		quantile_method: .linear_r7
		outlier_policy:  .modified_z_mad
		trim_fraction:   0.1
	}
	s1 := summarize(base, cfg) or { panic(err.msg()) }
	s2 := summarize(perm, cfg) or { panic(err.msg()) }
	assert s1.min == s2.min && s1.max == s2.max
	assert s1.p25 == s2.p25 && s1.p50 == s2.p50 && s1.p75 == s2.p75
	assert s1.iqr == s2.iqr && s1.mad == s2.mad
	assert s1.total_outliers == s2.total_outliers
	assert check_close(s1.mean, s2.mean, 1e-12, 1e-12)
	assert check_close(s1.variance, s2.variance, 1e-11, 1e-11)

	// Affine equivariance: y = 2.5 * x + 10.0
	a := 2.5
	b := 10.0
	mut aff := []f64{len: base.len, cap: base.len}
	defer {
		unsafe { aff.free() }
	}
	for i := 0; i < base.len; i++ {
		aff[i] = a * base[i] + b
	}
	s_aff := summarize(aff, cfg) or { panic(err.msg()) }
	assert check_close(s_aff.mean, a * s1.mean + b, 1e-11, 1e-11)
	assert check_close(s_aff.p50, a * s1.p50 + b, 1e-11, 1e-11)
	assert check_close(s_aff.std_dev, a * s1.std_dev, 1e-11, 1e-11)
	assert check_close(s_aff.iqr, a * s1.iqr, 1e-11, 1e-11)
	assert check_close(s_aff.mad, a * s1.mad, 1e-11, 1e-11)
}

fn test_law_student_t_closed_forms_and_tabulated() {
	// df = 1 (Cauchy): 0.5 + atan(t)/pi
	// df = 2: 0.5 + t / (2 * sqrt(2 + t^2))
	t_vals := [-5.0, -1.5, -0.25, 0.0, 0.25, 1.5, 5.0]!
	for ti := 0; ti < t_vals.len; ti++ {
		t := t_vals[ti]
		c1 := student_t_cdf(t, 1.0) or { panic(err.msg()) }
		oracle1 := 0.5 + math.atan(t) / math.pi
		assert check_close(c1, oracle1, 1e-12, 1e-12)

		c2 := student_t_cdf(t, 2.0) or { panic(err.msg()) }
		oracle2 := 0.5 + t / (2.0 * math.sqrt(2.0 + t * t))
		assert check_close(c2, oracle2, 1e-12, 1e-12)
	}

	// Symmetry & inverse round-trip across df = 5, 10, 30, 1000
	dfs := [5.0, 10.0, 30.0, 1000.0]!
	probs := [0.025, 0.9, 0.975, 0.995]!
	for di := 0; di < dfs.len; di++ {
		df := dfs[di]
		c_pos := student_t_cdf(1.75, df) or { panic(err.msg()) }
		c_neg := student_t_cdf(-1.75, df) or { panic(err.msg()) }
		assert check_close(c_pos + c_neg, 1.0, 1e-13, 1e-13)

		for pi := 0; pi < probs.len; pi++ {
			p := probs[pi]
			crit := student_t_critical(p, df) or { panic(err.msg()) }
			round_trip := student_t_cdf(crit, df) or { panic(err.msg()) }
			assert check_close(round_trip, p, 1e-10, 1e-10)
		}
	}

	// Tabulated two-sided 95% critical values (p = 0.975)
	assert check_close(student_t_critical(0.975, 5.0) or { panic(err.msg()) }, 2.5705818366,
		1e-7, 1e-7)
	assert check_close(student_t_critical(0.975, 10.0) or { panic(err.msg()) }, 2.2281388519,
		1e-7, 1e-7)
	assert check_close(student_t_critical(0.975, 30.0) or { panic(err.msg()) }, 2.0422724563,
		1e-7, 1e-7)
	assert check_close(student_t_critical(0.975, 1000.0) or { panic(err.msg()) }, 1.9623390808,
		1e-7, 1e-7)
}

fn test_law_welch_symmetry_and_null() {
	a := [10.0, 12.0, 11.5, 13.0, 9.5]
	b := [14.0, 15.0, 13.5, 16.0, 14.5, 15.5]
	defer {
		unsafe { a.free() }
		unsafe { b.free() }
	}
	w_ab := welch_t_test(a, b) or { panic(err.msg()) }
	w_ba := welch_t_test(b, a) or { panic(err.msg()) }
	assert check_close(w_ab.t_stat, -w_ba.t_stat, 1e-12, 1e-12)
	assert check_close(w_ab.df, w_ba.df, 1e-12, 1e-12)
	assert check_close(w_ab.p_value, w_ba.p_value, 1e-12, 1e-12)

	w_same := welch_t_test(a, a) or { panic(err.msg()) }
	assert w_same.t_stat == 0.0 && w_same.p_value == 1.0
}

fn brute_force_mann_whitney_u(base []f64, cand []f64) (f64, f64) {
	mut u := 0.0
	for c in cand {
		for b in base {
			if c > b {
				u += 1.0
			} else if c == b {
				u += 0.5
			}
		}
	}
	delta := 2.0 * u / (f64(base.len) * f64(cand.len)) - 1.0
	return u, delta
}

fn test_law_mann_whitney_brute_force_oracle() {
	seed := check.new_seed(777, 888, .pcg32_v1) or { panic(err.msg()) }
	mut rng := seed.rng() or { panic(err.msg()) }

	for trial := 0; trial < 25; trial++ {
		n1 := 2 + int(rng.next_u64_bounded(18) or { panic(err.msg()) })
		n2 := 2 + int(rng.next_u64_bounded(18) or { panic(err.msg()) })
		mut base := []f64{len: n1, cap: n1}
		mut cand := []f64{len: n2, cap: n2}
		// Small integer domain forces ties on half the trials.
		domain := if trial % 2 == 0 { u64(5) } else { u64(1000) }
		for i := 0; i < n1; i++ {
			base[i] = f64(rng.next_u64_bounded(domain) or { panic(err.msg()) })
		}
		for j := 0; j < n2; j++ {
			cand[j] = f64(rng.next_u64_bounded(domain) or { panic(err.msg()) })
		}

		res := mann_whitney_u(base, cand) or { panic(err.msg()) }
		u_oracle, d_oracle := brute_force_mann_whitney_u(base, cand)
		assert check_close(res.u_stat, u_oracle, 1e-12, 1e-12)
		assert check_close(res.cliffs_delta, d_oracle, 1e-12, 1e-12)

		swapped := mann_whitney_u(cand, base) or { panic(err.msg()) }
		assert check_close(swapped.u_stat, f64(n1 * n2) - res.u_stat, 1e-12, 1e-12)
		assert check_close(swapped.cliffs_delta, -res.cliffs_delta, 1e-12, 1e-12)
		assert check_close(swapped.p_value, res.p_value, 1e-12, 1e-12)

		unsafe { base.free() }
		unsafe { cand.free() }
	}
}

fn test_law_bootstrap_reproducibility_with_replacement_and_direction_flip() {
	seed := check.new_seed(555, 666, .xoshiro256ss_v1) or { panic(err.msg()) }
	data := [10.0, 12.0, 15.0, 20.0, 25.0, 30.0]
	base := [100.0, 102.0, 98.0, 101.0, 99.0]
	cand := [80.0, 82.0, 78.0, 81.0, 79.0]
	defer {
		unsafe { data.free() }
		unsafe { base.free() }
		unsafe { cand.free() }
	}

	// With-replacement mean & median CI must have strictly positive width on non-constant samples.
	ci_mean1 := confidence_interval(data, 0.95, .mean, .bootstrap_percentile, seed, 300) or {
		panic(err.msg())
	}
	ci_mean2 := confidence_interval(data, 0.95, .mean, .bootstrap_percentile, seed, 300) or {
		panic(err.msg())
	}
	assert ci_mean1.lower == ci_mean2.lower && ci_mean1.upper == ci_mean2.upper
	assert ci_mean1.lower < ci_mean1.upper

	ci_med := confidence_interval(data, 0.95, .median, .bootstrap_percentile, seed, 300) or {
		panic(err.msg())
	}
	assert ci_med.lower <= ci_med.upper && ci_med.lower < ci_med.upper

	// Student-t CI bracket & symmetry invariant
	ci_t := confidence_interval(data, 0.95, .mean, .student_t, check.Seed{}, 0) or {
		panic(err.msg())
	}
	assert ci_t.lower <= ci_t.estimate && ci_t.estimate <= ci_t.upper
	assert check_close(0.5 * (ci_t.lower + ci_t.upper), ci_t.estimate, 1e-12, 1e-12)

	// Direction-flip antisymmetry
	cfg_lo := CompareConfig{
		direction:           .lower_is_better
		estimator:           .mean
		decision_rule:       .bootstrap_ci_and_threshold
		quantile_method:     .linear_r7
		outlier_policy:      .tukey_iqr
		alpha:               0.05
		min_effect_ratio:    0.05
		min_samples:         5
		bootstrap_seed:      seed
		bootstrap_resamples: 200
	}
	cfg_hi := CompareConfig{
		...cfg_lo
		direction: .higher_is_better
	}
	c_lo := compare_samples(base, cand, cfg_lo) or { panic(err.msg()) }
	c_hi := compare_samples(base, cand, cfg_hi) or { panic(err.msg()) }
	assert c_lo.verdict == .improved && c_hi.verdict == .regressed
	assert check_close(c_lo.speedup * c_hi.speedup, 1.0, 1e-12, 1e-12)
}

fn test_law_welch_scale_invariance_and_student_t_tails() {
	base := [1.0, 2.0]
	cand := [2.0, 3.0]
	base_s := [1e-200, 2e-200]
	cand_s := [2e-200, 3e-200]
	defer {
		unsafe { base.free() }
		unsafe { cand.free() }
		unsafe { base_s.free() }
		unsafe { cand_s.free() }
	}
	w0 := welch_t_test(base, cand) or { panic(err.msg()) }
	ws := welch_t_test(base_s, cand_s) or { panic(err.msg()) }
	assert check_close(ws.t_stat, w0.t_stat, 1e-12, 1e-12)
	assert check_close(ws.df, w0.df, 1e-12, 1e-12)
	assert check_close(ws.p_value, w0.p_value, 1e-12, 1e-12)

	p_ext := student_t_two_sided_p(1e151, 0.001) or { panic(err.msg()) }
	assert p_ext > 0.70 && p_ext < 0.71

	crit_cauchy := student_t_critical(1e-20, 1.0) or { panic(err.msg()) }
	oracle_cauchy := -1.0 / math.tan(math.pi * 1e-20)
	assert check_close(crit_cauchy, oracle_cauchy, 1e-9, 1e-9)
}

fn test_law_compare_paired_ratios_reciprocity_drift_and_mc_coverage() {
	seed := check.new_seed(777, 888, .xoshiro256ss_v1) or { panic(err.msg()) }

	// 1. Exact swap reciprocity for geometric_mean_of_ratios, ratio_of_medians, and ratio_of_means:
	// est(A, B) * est(B, A) == 1.0, and deterministic reproducibility across repeated calls.
	pa := [12.0, 25.0, 41.0, 88.0, 15.0, 63.0, 34.0, 91.0]
	pb := [9.0, 21.0, 30.0, 72.0, 13.0, 50.0, 26.0, 77.0]
	defer {
		unsafe {
			pa.free()
			pb.free()
		}
	}
	recip_ests := [
		PairedRatioEstimator.geometric_mean_of_ratios,
		PairedRatioEstimator.ratio_of_medians,
		PairedRatioEstimator.ratio_of_means,
	]!
	for idx := 0; idx < recip_ests.len; idx++ {
		cfg := PairedRatioConfig{
			direction:           .lower_is_better
			estimator:           recip_ests[idx]
			interval_semantics:  .two_sided_equal_tailed
			quantile_method:     .linear_r7
			alpha:               0.05
			min_effect_ratio:    0.05
			min_samples:         5
			bootstrap_seed:      seed
			bootstrap_resamples: 300
		}
		ab := compare_paired_ratios(pa, pb, cfg) or { panic(err.msg()) }
		ab_rep := compare_paired_ratios(pa, pb, cfg) or { panic(err.msg()) }
		ba := compare_paired_ratios(pb, pa, cfg) or { panic(err.msg()) }
		assert math.f64_bits(ab.two_sided_ci.lower) == math.f64_bits(ab_rep.two_sided_ci.lower)
		assert math.f64_bits(ab.two_sided_ci.upper) == math.f64_bits(ab_rep.two_sided_ci.upper)
		assert check_close(ab.ratio_estimate * ba.ratio_estimate, 1.0, 1e-12, 1e-12)
		assert ab.two_sided_ci.lower <= ab.one_sided_lower_bound
		assert ab.one_sided_lower_bound <= ab.one_sided_upper_bound
		assert ab.one_sided_upper_bound <= ab.two_sided_ci.upper
	}

	// 2. Paired bootstrap cancels shared block drift that blinds unpaired compare_samples.
	n_drift := 16
	mut drift_a := []f64{len: n_drift, cap: n_drift}
	mut drift_b := []f64{len: n_drift, cap: n_drift}
	defer {
		unsafe {
			drift_a.free()
			drift_b.free()
		}
	}
	for i := 0; i < n_drift; i++ {
		drift_a[i] = 100.0 + 150.0 * f64(i)
		drift_b[i] = 0.85 * drift_a[i]
	}
	unpaired := compare_samples(drift_a, drift_b, CompareConfig{
		direction:           .lower_is_better
		estimator:           .median
		decision_rule:       .bootstrap_ci_and_threshold
		quantile_method:     .linear_r7
		outlier_policy:      .tukey_iqr
		alpha:               0.05
		min_effect_ratio:    0.05
		min_samples:         6
		bootstrap_seed:      seed
		bootstrap_resamples: 300
	}) or { panic(err.msg()) }
	paired := compare_paired_ratios(drift_a, drift_b, PairedRatioConfig{
		direction:           .lower_is_better
		estimator:           .geometric_mean_of_ratios
		interval_semantics:  .two_sided_equal_tailed
		quantile_method:     .linear_r7
		alpha:               0.05
		min_effect_ratio:    0.05
		min_samples:         6
		bootstrap_seed:      seed
		bootstrap_resamples: 300
	}) or { panic(err.msg()) }
	assert unpaired.verdict == .inconclusive
	assert paired.verdict == .improved
	assert check_close(paired.ratio_estimate, 0.85, 1e-12, 1e-12)
	assert paired.two_sided_ci.upper < 0.90

	// 3. Monte Carlo empirical 95% two-sided CI coverage oracle on log-normal paired blocks:
	// True ratio theta = 0.80, common block scale ~ exp(N(0, 0.5^2)), paired log-ratio ~ N(ln(0.80), 0.12^2).
	mc_trials := 200
	mc_n := 30
	true_ratio := 0.80
	log_true := math.log(true_ratio)
	mut mc_rng := seed.rng() or { panic(err.msg()) }
	mut mc_a := []f64{len: mc_n, cap: mc_n}
	mut mc_b := []f64{len: mc_n, cap: mc_n}
	defer {
		unsafe {
			mc_a.free()
			mc_b.free()
		}
	}
	mut covered := 0
	for t := 0; t < mc_trials; t++ {
		for i := 0; i < mc_n; i++ {
			blk_scale := 100.0 * math.exp(mc_rng.normal(0.0, 0.5) or { panic(err.msg()) })
			eps := mc_rng.normal(log_true, 0.12) or { panic(err.msg()) }
			mc_a[i] = blk_scale
			mc_b[i] = blk_scale * math.exp(eps)
		}
		trial_seed := seed.derive(u64(t + 1)) or { panic(err.msg()) }
		res := compare_paired_ratios(mc_a, mc_b, PairedRatioConfig{
			direction:           .lower_is_better
			estimator:           .geometric_mean_of_ratios
			interval_semantics:  .two_sided_equal_tailed
			quantile_method:     .linear_r7
			alpha:               0.05
			min_effect_ratio:    0.05
			min_samples:         10
			bootstrap_seed:      trial_seed
			bootstrap_resamples: 250
		}) or { panic(err.msg()) }
		if res.two_sided_ci.lower <= true_ratio && true_ratio <= res.two_sided_ci.upper {
			covered++
		}
	}
	coverage := f64(covered) / f64(mc_trials)
	assert coverage >= 0.88 && coverage <= 0.99
}

// Independent sequential step-down Holm (1979) threshold oracle:
// sorts (p_i, i) via naive O(m^2) selection sort and rejects strictly while p_(k) < alpha / (m - k).
fn holm_stepdown_threshold_oracle(p_values []f64, alpha f64, mut out_rejected []bool) int {
	m := p_values.len
	mut used := []bool{len: m, cap: m}
	defer {
		unsafe { used.free() }
	}
	for i := 0; i < m; i++ {
		out_rejected[i] = false
	}
	mut stopped := false
	mut rej_count := 0
	for k := 0; k < m; k++ {
		mut best := -1
		for i := 0; i < m; i++ {
			if used[i] {
				continue
			}
			if best == -1 || p_values[i] < p_values[best] {
				best = i
			}
		}
		used[best] = true
		if !stopped {
			thresh := alpha / f64(m - k)
			if p_values[best] < thresh {
				out_rejected[best] = true
				rej_count++
			} else {
				stopped = true
			}
		}
	}
	return rej_count
}

fn test_law_holm_bonferroni_independent_oracle_and_fwer() {
	seed := check.new_seed(71, 2026, .xoshiro256ss_v1) or { panic(err.msg()) }
	mut rng := seed.rng() or { panic(err.msg()) }

	// 1. Compare holm_bonferroni_into against independent O(m^2) threshold step-down oracle
	// across m = 1..64 including ties, 0.0, 1.0, and shuffled inputs.
	sizes := [1, 2, 3, 5, 8, 16, 32, 64]!
	max_m := 64
	mut p_buf := []f64{len: max_m, cap: max_m}
	mut perm_buf := []f64{len: max_m, cap: max_m}
	mut perm_idx := []int{len: max_m, cap: max_m}
	mut dst := []HolmEntry{len: max_m, cap: max_m}
	mut dst_perm := []HolmEntry{len: max_m, cap: max_m}
	mut oracle_rej := []bool{len: max_m, cap: max_m}
	mut rank_adj := []f64{len: max_m, cap: max_m}
	defer {
		unsafe {
			p_buf.free()
			perm_buf.free()
			perm_idx.free()
			dst.free()
			dst_perm.free()
			oracle_rej.free()
			rank_adj.free()
		}
	}

	alpha := 0.05
	for s_idx := 0; s_idx < sizes.len; s_idx++ {
		m := sizes[s_idx]
		for trial := 0; trial < 5; trial++ {
			for i := 0; i < m; i++ {
				kind := int(rng.next_u64_bounded(u64(6)) or { panic(err.msg()) })
				if kind == 0 {
					p_buf[i] = 0.0
				} else if kind == 1 {
					p_buf[i] = 1.0
				} else if kind == 2 {
					p_buf[i] = 0.0073 // induces exact ties
				} else if kind == 3 {
					p_buf[i] = rng.uniform_f64(0.0, 0.04) or { panic(err.msg()) }
				} else {
					p_buf[i] = rng.uniform_f64(0.05, 0.99) or { panic(err.msg()) }
				}
			}

			mut p_slice := unsafe { p_buf[..m] }
			mut dst_slice := unsafe { dst[..m] }
			mut or_slice := unsafe { oracle_rej[..m] }
			summary := holm_bonferroni_into(p_slice, alpha, mut dst_slice) or { panic(err.msg()) }
			oracle_cnt := holm_stepdown_threshold_oracle(p_slice, alpha, mut or_slice)

			assert summary.family_size == m
			mut near_boundary := false
			for i := 0; i < m; i++ {
				e := dst_slice[i]
				assert e.valid && e.original_index == i
				assert e.adjusted_p_value >= e.raw_p_value - 1e-15
				assert e.adjusted_p_value >= 0.0 && e.adjusted_p_value <= 1.0
				if math.abs(f64(m - e.sorted_rank) * e.raw_p_value - alpha) < 1e-14 {
					near_boundary = true
				}
				rank_adj[e.sorted_rank] = e.adjusted_p_value
			}
			if !near_boundary {
				assert summary.statistically_rejected_count == oracle_cnt
				for i := 0; i < m; i++ {
					assert dst_slice[i].statistically_rejected == or_slice[i]
				}
			}
			// Monotonicity along sorted_rank 0..m-1
			for k := 1; k < m; k++ {
				assert rank_adj[k] >= rank_adj[k - 1]
			}

			// Permutation equivariance: shuffling input permutes adjusted_p_value identically.
			for i := 0; i < m; i++ {
				perm_idx[i] = i
			}
			for i := m - 1; i > 0; i-- {
				j := int(rng.next_u64_bounded(u64(i + 1)) or { panic(err.msg()) })
				tmp := perm_idx[i]
				perm_idx[i] = perm_idx[j]
				perm_idx[j] = tmp
			}
			for i := 0; i < m; i++ {
				perm_buf[i] = p_slice[perm_idx[i]]
			}
			mut perm_slice := unsafe { perm_buf[..m] }
			mut dst_perm_slice := unsafe { dst_perm[..m] }
			_ = holm_bonferroni_into(perm_slice, alpha, mut dst_perm_slice) or { panic(err.msg()) }
			for i := 0; i < m; i++ {
				orig := perm_idx[i]
				assert math.f64_bits(dst_perm_slice[i].adjusted_p_value) == math.f64_bits(dst_slice[orig].adjusted_p_value)
			}
		}
	}

	// 2. Monte Carlo FWER control on uniform global-null p-value suites (m = 10, 1000 suites, alpha = 0.05).
	fwer_trials := 1000
	fwer_m := 10
	mut fwer_p := []f64{len: fwer_m, cap: fwer_m}
	mut fwer_dst := []HolmEntry{len: fwer_m, cap: fwer_m}
	defer {
		unsafe {
			fwer_p.free()
			fwer_dst.free()
		}
	}
	mut holm_false_alarms := 0
	mut uncorr_false_alarms := 0
	for _ in 0 .. fwer_trials {
		mut any_uncorr := false
		for i := 0; i < fwer_m; i++ {
			u := rng.uniform_f64(0.0, 1.0) or { panic(err.msg()) }
			fwer_p[i] = u
			if u < alpha {
				any_uncorr = true
			}
		}
		if any_uncorr {
			uncorr_false_alarms++
		}
		hsum := holm_bonferroni_into(fwer_p, alpha, mut fwer_dst) or { panic(err.msg()) }
		if hsum.statistically_rejected_count > 0 {
			holm_false_alarms++
		}
	}
	holm_fwer := fwer_rate(holm_false_alarms, fwer_trials)
	uncorr_fwer := fwer_rate(uncorr_false_alarms, fwer_trials)
	assert holm_fwer <= 0.065
	assert uncorr_fwer >= 0.35
}

fn fwer_rate(hits int, trials int) f64 {
	return f64(hits) / f64(trials)
}

// Independent bottom-up merge sort oracle using IEEE 754 totalOrder (-0.0 < +0.0).
// Shares zero partitioning or heapsort logic with production analysis.v.
fn oracle_total_key(x f64) u64 {
	bits := math.f64_bits(x)
	if (bits >> 63) != 0 {
		return ~bits
	}
	return bits ^ (u64(1) << 63)
}

fn oracle_sort_total_order(mut a []f64) {
	n := a.len
	if n <= 1 {
		return
	}
	mut aux := []f64{len: n, cap: n}
	defer {
		unsafe { aux.free() }
	}
	mut width := 1
	for width < n {
		mut left := 0
		for left < n {
			mut mid := left + width
			if mid > n {
				mid = n
			}
			mut right := left + 2 * width
			if right > n {
				right = n
			}
			mut i := left
			mut j := mid
			mut k := left
			for i < mid && j < right {
				if oracle_total_key(a[i]) <= oracle_total_key(a[j]) {
					aux[k] = a[i]
					i++
				} else {
					aux[k] = a[j]
					j++
				}
				k++
			}
			for i < mid {
				aux[k] = a[i]
				i++
				k++
			}
			for j < right {
				aux[k] = a[j]
				j++
				k++
			}
			for t := left; t < right; t++ {
				a[t] = aux[t]
			}
			left += 2 * width
		}
		width *= 2
	}
}

// Independent textbook quantile oracle on an already totalOrder-sorted slice.
fn oracle_quantile_from_sorted(sorted []f64, q f64, method QuantileMethod) f64 {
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

fn fill_adversarial_series(kind int, mut dst []f64, seed u64) {
	n := dst.len
	s := check.new_seed(seed, u64(kind + 1), .xoshiro256ss_v1) or { panic(err.msg()) }
	mut rng := s.rng() or { panic(err.msg()) }
	neg_zero := math.f64_from_bits(u64(0x8000_0000_0000_0000))
	match kind {
		0 {
			// Random uniform
			for i := 0; i < n; i++ {
				dst[i] = rng.uniform_f64(-1000.0, 1000.0) or { panic(err.msg()) }
			}
		}
		1 {
			// Nearly sorted (2% swaps)
			for i := 0; i < n; i++ {
				dst[i] = f64(i) * 0.75 - 50.0
			}
			swaps := if n / 50 > 1 { n / 50 } else { 1 }
			for _ in 0 .. swaps {
				i := int(rng.next_u64_bounded(u64(n)) or { panic(err.msg()) })
				j := int(rng.next_u64_bounded(u64(n)) or { panic(err.msg()) })
				tmp := dst[i]
				dst[i] = dst[j]
				dst[j] = tmp
			}
		}
		2 {
			// Duplicate-heavy (8 discrete values)
			for i := 0; i < n; i++ {
				dst[i] = f64(rng.next_u64_bounded(u64(8)) or { panic(err.msg()) }) * 12.5
			}
		}
		3 {
			// Adversarial organ-pipe
			half := n / 2
			for i := 0; i < n; i++ {
				dst[i] = if i < half { f64(i) } else { f64(n - 1 - i) }
			}
		}
		4 {
			// Inverted organ-pipe
			half := n / 2
			for i := 0; i < n; i++ {
				dst[i] = if i < half { f64(half - i) } else { f64(i - half) }
			}
		}
		5 {
			// Reverse sorted
			for i := 0; i < n; i++ {
				dst[i] = f64(n - i)
			}
		}
		6 {
			// All equal
			for i := 0; i < n; i++ {
				dst[i] = 42.0
			}
		}
		7 {
			// Sawtooth
			for i := 0; i < n; i++ {
				dst[i] = f64(i % 17) - 8.0
			}
		}
		8 {
			// Mixed signed zeros + extremes + subnormals
			for i := 0; i < n; i++ {
				r := int(rng.next_u64_bounded(u64(8)) or { panic(err.msg()) })
				dst[i] = match r {
					0 { -1e308 }
					1 { -5e-324 }
					2 { neg_zero }
					3 { 0.0 }
					4 { 5e-324 }
					5 { 1e308 }
					6 { -1.5 }
					else { 1.5 }
				}
			}
		}
		else {}
	}
}

fn test_law_multi_quantile_introselect_bit_exact_oracle() {
	sizes := [1, 2, 3, 7, 8, 15, 16, 17, 23, 24, 25, 31, 32, 33, 63, 64, 65, 100, 257, 1024]!
	qs_std := [0.10, 0.25, 0.50, 0.75, 0.90, 0.95, 0.99, 0.999]
	qs_unsorted := [1.0, 0.0, 0.50, 0.50, 0.999, 0.001, 0.25, 0.75, 0.125, 0.875]
	qs_single := [0.50]
	// 40 unsorted quantiles to exercise the heapsort_int rank-sort branch (count > 32) and dense K >= N/4 branch.
	mut qs_many := []f64{len: 40, cap: 40}
	for i := 0; i < 40; i++ {
		qs_many[i] = f64((i * 13 + 7) % 40) / 39.0
	}
	mut dst_std := []f64{len: qs_std.len, cap: qs_std.len}
	mut dst_uns := []f64{len: qs_unsorted.len, cap: qs_unsorted.len}
	mut dst_one := []f64{len: 1, cap: 1}
	mut dst_many := []f64{len: qs_many.len, cap: qs_many.len}
	defer {
		unsafe {
			qs_std.free()
			qs_unsorted.free()
			qs_single.free()
			qs_many.free()
			dst_std.free()
			dst_uns.free()
			dst_one.free()
			dst_many.free()
		}
	}
	methods := [QuantileMethod.nearest_rank, QuantileMethod.linear_r7]!

	for s_idx := 0; s_idx < sizes.len; s_idx++ {
		n := sizes[s_idx]
		mut samples := []f64{len: n, cap: n}
		mut saved_bits := []u64{len: n, cap: n}
		mut oracle_sorted := []f64{len: n, cap: n}
		mut introsort_work := []f64{len: n, cap: n}
		for kind := 0; kind < 9; kind++ {
			fill_adversarial_series(kind, mut samples, u64(7000 + n * 17 + kind))
			for i := 0; i < n; i++ {
				saved_bits[i] = math.f64_bits(samples[i])
				oracle_sorted[i] = samples[i]
				introsort_work[i] = samples[i]
			}
			oracle_sort_total_order(mut oracle_sorted)
			introsort_f64(mut introsort_work)
			// Verify introsort_f64 produces bit-for-bit identical totalOrder array as independent merge sort oracle.
			for i := 0; i < n; i++ {
				assert math.f64_bits(introsort_work[i]) == math.f64_bits(oracle_sorted[i])
			}

			for m_idx := 0; m_idx < methods.len; m_idx++ {
				method := methods[m_idx]

				_ = quantiles_into(samples, qs_std, method, mut dst_std) or { panic(err.msg()) }
				for i := 0; i < qs_std.len; i++ {
					expected := oracle_quantile_from_sorted(oracle_sorted, qs_std[i],
						method)
					assert math.f64_bits(dst_std[i]) == math.f64_bits(expected)
				}

				_ = quantiles_into(samples, qs_unsorted, method, mut dst_uns) or {
					panic(err.msg())
				}
				for i := 0; i < qs_unsorted.len; i++ {
					expected := oracle_quantile_from_sorted(oracle_sorted, qs_unsorted[i],
						method)
					assert math.f64_bits(dst_uns[i]) == math.f64_bits(expected)
				}

				_ = quantiles_into(samples, qs_single, method, mut dst_one) or { panic(err.msg()) }
				expected_med := oracle_quantile_from_sorted(oracle_sorted, 0.50, method)
				assert math.f64_bits(dst_one[0]) == math.f64_bits(expected_med)

				if n >= 16 && kind < 3 {
					_ = quantiles_into(samples, qs_many, method, mut dst_many) or {
						panic(err.msg())
					}
					for i := 0; i < qs_many.len; i++ {
						expected := oracle_quantile_from_sorted(oracle_sorted, qs_many[i],
							method)
						assert math.f64_bits(dst_many[i]) == math.f64_bits(expected)
					}
				}
			}

			// Verify input slice and qs were never mutated bit-for-bit.
			for i := 0; i < n; i++ {
				assert math.f64_bits(samples[i]) == saved_bits[i]
			}
			assert math.f64_bits(qs_unsorted[0]) == math.f64_bits(1.0)
			assert math.f64_bits(qs_unsorted[1]) == math.f64_bits(0.0)
			assert math.f64_bits(qs_unsorted[2]) == math.f64_bits(0.50)
		}
		unsafe {
			samples.free()
			saved_bits.free()
			oracle_sorted.free()
			introsort_work.free()
		}
	}

	// Verify heapsort depth-limit fallback paths (depth 0, 1, 2) AND non-zero base offset
	// heapsort_range_f64(a, 17, 93) directly on mixed signed zeros + organ-pipe.
	mut fb := []f64{len: 128, cap: 128}
	mut fb_iso := []f64{len: 128, cap: 128}
	mut fb_rng := []f64{len: 128, cap: 128}
	mut fb_saved := []u64{len: 128, cap: 128}
	mut fb_oracle := []f64{len: 128, cap: 128}
	mut fb_sub_oracle := []f64{len: 77, cap: 77}
	mut fb_ranks := [0, 31, 63, 64, 95, 127]
	defer {
		unsafe {
			fb.free()
			fb_iso.free()
			fb_rng.free()
			fb_saved.free()
			fb_oracle.free()
			fb_sub_oracle.free()
			fb_ranks.free()
		}
	}
	fill_adversarial_series(8, mut fb, 9999)
	for i := 0; i < fb.len; i++ {
		fb_oracle[i] = fb[i]
		fb_iso[i] = fb[i]
		fb_rng[i] = fb[i]
		fb_saved[i] = math.f64_bits(fb[i])
	}
	oracle_sort_total_order(mut fb_oracle)
	// Depth limit 1 & 2 force subrange heapsort fallback with non-zero lo > 0.
	multi_select_f64_rec(mut fb, 0, fb.len - 1, fb_ranks, 0, fb_ranks.len - 1, 1)
	for r in fb_ranks {
		assert math.f64_bits(fb[r]) == math.f64_bits(fb_oracle[r])
	}
	introsort_f64_rec(mut fb_iso, 0, fb_iso.len - 1, 1)
	for i := 0; i < fb_iso.len; i++ {
		assert math.f64_bits(fb_iso[i]) == math.f64_bits(fb_oracle[i])
	}
	// Direct non-zero base heapsort_range_f64 check on [17..93]: prefix & suffix stay untouched.
	for i := 0; i < 77; i++ {
		fb_sub_oracle[i] = fb_rng[17 + i]
	}
	oracle_sort_total_order(mut fb_sub_oracle)
	heapsort_range_f64(mut fb_rng, 17, 93)
	for i := 0; i < 17; i++ {
		assert math.f64_bits(fb_rng[i]) == fb_saved[i]
	}
	for i := 0; i < 77; i++ {
		assert math.f64_bits(fb_rng[17 + i]) == math.f64_bits(fb_sub_oracle[i])
	}
	for i := 94; i < 128; i++ {
		assert math.f64_bits(fb_rng[i]) == fb_saved[i]
	}

	// Verify summarize & classify_outliers_into agree bit-for-bit on quantiles, trimmed_mean,
	// MAD, and outlier counts against the independent totalOrder merge-sort oracle.
	mut sum_data := []f64{len: 150, cap: 150}
	mut sum_oracle := []f64{len: 150, cap: 150}
	mut sum_devs := []f64{len: 150, cap: 150}
	mut out_sev := []OutlierSeverity{len: 150, cap: 150}
	defer {
		unsafe {
			sum_data.free()
			sum_oracle.free()
			sum_devs.free()
			out_sev.free()
		}
	}
	fill_adversarial_series(0, mut sum_data, 12345)
	for i := 0; i < sum_data.len; i++ {
		sum_oracle[i] = sum_data[i]
	}
	oracle_sort_total_order(mut sum_oracle)
	cfg_s := SummaryConfig{
		quantile_method: .linear_r7
		outlier_policy:  .modified_z_mad
		trim_fraction:   0.1
	}
	s_rep := summarize(sum_data, cfg_s) or { panic(err.msg()) }
	oracle_p50 := oracle_quantile_from_sorted(sum_oracle, 0.50, .linear_r7)
	assert math.f64_bits(s_rep.p05) == math.f64_bits(oracle_quantile_from_sorted(sum_oracle,
		0.05, .linear_r7))
	assert math.f64_bits(s_rep.p25) == math.f64_bits(oracle_quantile_from_sorted(sum_oracle,
		0.25, .linear_r7))
	assert math.f64_bits(s_rep.p50) == math.f64_bits(oracle_p50)
	assert math.f64_bits(s_rep.p75) == math.f64_bits(oracle_quantile_from_sorted(sum_oracle,
		0.75, .linear_r7))
	assert math.f64_bits(s_rep.p90) == math.f64_bits(oracle_quantile_from_sorted(sum_oracle,
		0.90, .linear_r7))
	assert math.f64_bits(s_rep.p95) == math.f64_bits(oracle_quantile_from_sorted(sum_oracle,
		0.95, .linear_r7))
	assert math.f64_bits(s_rep.p99) == math.f64_bits(oracle_quantile_from_sorted(sum_oracle,
		0.99, .linear_r7))
	assert math.f64_bits(s_rep.p999) == math.f64_bits(oracle_quantile_from_sorted(sum_oracle,
		0.999, .linear_r7))
	// Independent compensated-sum trimmed_mean oracle over sorted totalOrder range [k .. n - k].
	trim_k := int(math.floor(cfg_s.trim_fraction * f64(sum_oracle.len)))
	mut trim_sum := 0.0
	mut trim_comp := 0.0
	for i := trim_k; i < sum_oracle.len - trim_k; i++ {
		v := sum_oracle[i]
		t := trim_sum + v
		if math.abs(trim_sum) >= math.abs(v) {
			trim_comp += (trim_sum - t) + v
		} else {
			trim_comp += (v - t) + trim_sum
		}
		trim_sum = t
	}
	oracle_trimmed := (trim_sum + trim_comp) / f64(sum_oracle.len - 2 * trim_k)
	assert math.f64_bits(s_rep.trimmed_mean) == math.f64_bits(oracle_trimmed)
	// Bit-exact MAD verification against independent full-sorted deviations.
	for i := 0; i < sum_oracle.len; i++ {
		sum_devs[i] = math.abs(sum_oracle[i] - oracle_p50)
	}
	oracle_sort_total_order(mut sum_devs)
	oracle_mad := oracle_quantile_from_sorted(sum_devs, 0.50, .linear_r7)
	assert math.f64_bits(s_rep.mad) == math.f64_bits(oracle_mad)
	cnt_out := classify_outliers_into(sum_data, cfg_s, mut out_sev) or { panic(err.msg()) }
	assert cnt_out == s_rep.total_outliers
}
