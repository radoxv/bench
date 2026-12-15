module main

import base.errors
import bench.analysis
import check
import drift_v
import math
import x.json2

fn when_f64(ctx &drift_v.DriftContext, case_id string, key string) !f64 {
	v := ctx.when_any(case_id, key)!
	return v.f64()
}

fn when_f64_array(ctx &drift_v.DriftContext, case_id string, key string) ![]f64 {
	arr := ctx.when_any(case_id, key)!.as_array()
	mut out := []f64{len: arr.len, cap: arr.len}
	for i in 0 .. arr.len {
		out[i] = arr[i].f64()
	}
	return out
}

fn run_analysis_case(mut ctx drift_v.DriftContext, case_id string) ! {
	op := ctx.when_str(case_id, 'operation')!
	mut ok := true
	mut err_code := ''
	mut category := ''
	mut status := ''
	mut reason := ''
	mut int_out := i64(0)
	mut int_sec := i64(0)
	mut float_out := 0.0
	mut float_sec := 0.0
	mut bool_out := false
	mut bool_sec := false
	mut observed_writes := []string{}

	match op {
		'quantile_r7_vs_nearest' {
			samples := when_f64_array(ctx, case_id, 'samples')!
			defer {
				unsafe { samples.free() }
			}
			q := when_f64(ctx, case_id, 'float_input')!
			float_out = analysis.quantile_sorted(samples, q, .linear_r7)!
			float_sec = analysis.quantile_sorted(samples, q, .nearest_rank)!
		}
		'outliers_tukey' {
			samples := when_f64_array(ctx, case_id, 'samples')!
			defer {
				unsafe { samples.free() }
			}
			mut dst := []analysis.OutlierSeverity{len: samples.len, cap: samples.len}
			defer {
				unsafe { dst.free() }
			}
			cfg := analysis.SummaryConfig{
				quantile_method: .linear_r7
				outlier_policy:  .tukey_iqr
				trim_fraction:   0.0
			}
			n := analysis.classify_outliers_into(samples, cfg, mut dst)!
			int_out = i64(n)
			status = dst[samples.len - 1].str()
			observed_writes = ['out']
		}
		'outliers_buffer_too_small' {
			samples := when_f64_array(ctx, case_id, 'samples')!
			defer {
				unsafe { samples.free() }
			}
			mut dst := []analysis.OutlierSeverity{len: samples.len - 1, cap: samples.len - 1, init: analysis.OutlierSeverity.high_severe}
			defer {
				unsafe { dst.free() }
			}
			cfg := analysis.SummaryConfig{
				quantile_method: .linear_r7
				outlier_policy:  .tukey_iqr
				trim_fraction:   0.0
			}
			if _ := analysis.classify_outliers_into(samples, cfg, mut dst) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			for v in dst {
				if v != .high_severe {
					observed_writes = ['out']
					break
				}
			}
		}
		'outliers_mad' {
			samples := when_f64_array(ctx, case_id, 'samples')!
			defer {
				unsafe { samples.free() }
			}
			mut dst := []analysis.OutlierSeverity{len: samples.len, cap: samples.len}
			defer {
				unsafe { dst.free() }
			}
			cfg := analysis.SummaryConfig{
				quantile_method: .linear_r7
				outlier_policy:  .modified_z_mad
				trim_fraction:   0.0
			}
			n := analysis.classify_outliers_into(samples, cfg, mut dst)!
			int_out = i64(n)
			status = dst[samples.len - 1].str()
			observed_writes = ['out']
		}
		'summarize_nan_rejected' {
			samples := [1.0, math.nan(), 3.0]
			defer {
				unsafe { samples.free() }
			}
			cfg := analysis.SummaryConfig{
				quantile_method: .linear_r7
				outlier_policy:  .tukey_iqr
				trim_fraction:   0.0
			}
			if _ := analysis.summarize(samples, cfg) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'student_t_exact' {
			t_val := when_f64(ctx, case_id, 'float_input')!
			df := when_f64(ctx, case_id, 'float_arg')!
			cdf := analysis.student_t_cdf(t_val, df)!
			p := analysis.student_t_two_sided_p(t_val, df)!
			float_out = math.round(cdf * 1e12) / 1e12
			float_sec = math.round(p * 1e12) / 1e12
		}
		'welch_separated' {
			samples_a := when_f64_array(ctx, case_id, 'samples')!
			defer {
				unsafe { samples_a.free() }
			}
			samples_b := when_f64_array(ctx, case_id, 'samples_b')!
			defer {
				unsafe { samples_b.free() }
			}
			res := analysis.welch_t_test(samples_a, samples_b)!
			zv_a := [10.0, 10.0, 10.0]
			defer {
				unsafe { zv_a.free() }
			}
			zv_b := [20.0, 20.0, 20.0]
			defer {
				unsafe { zv_b.free() }
			}
			zv := analysis.welch_t_test(zv_a, zv_b)!
			float_out = res.df
			bool_out = res.t_stat > 0.0 && res.p_value < 0.001 && zv.degenerate
				&& !zv.has_t_stat && zv.p_value == 0.0
		}
		'mann_whitney_ties' {
			samples_a := when_f64_array(ctx, case_id, 'samples')!
			defer {
				unsafe { samples_a.free() }
			}
			samples_b := when_f64_array(ctx, case_id, 'samples_b')!
			defer {
				unsafe { samples_b.free() }
			}
			res := analysis.mann_whitney_u(samples_a, samples_b)!
			float_out = res.u_stat
			float_sec = res.cliffs_delta
		}
		'bootstrap_nondegenerate' {
			samples := when_f64_array(ctx, case_id, 'samples')!
			defer {
				unsafe { samples.free() }
			}
			seed_val := u64(ctx.when_int(case_id, 'int_input')!)
			resamples := int(ctx.when_int(case_id, 'int_arg')!)
			seed := check.new_seed(seed_val, 1, .xoshiro256ss_v1)!
			ci1 := analysis.confidence_interval(samples, 0.95, .median, .bootstrap_percentile,
				seed, resamples)!
			ci2 := analysis.confidence_interval(samples, 0.95, .median, .bootstrap_percentile,
				seed, resamples)!
			bool_out = ci1.upper > ci1.lower
			bool_sec = math.f64_bits(ci1.lower) == math.f64_bits(ci2.lower)
				&& math.f64_bits(ci1.upper) == math.f64_bits(ci2.upper)
		}
		'compare_regressed_bootstrap' {
			samples_a := when_f64_array(ctx, case_id, 'samples')!
			defer {
				unsafe { samples_a.free() }
			}
			samples_b := when_f64_array(ctx, case_id, 'samples_b')!
			defer {
				unsafe { samples_b.free() }
			}
			seed_val := u64(ctx.when_int(case_id, 'int_input')!)
			seed := check.new_seed(seed_val, 1, .xoshiro256ss_v1)!
			res := analysis.compare_samples(samples_a, samples_b, analysis.CompareConfig{
				direction:           .lower_is_better
				estimator:           .median
				decision_rule:       .bootstrap_ci_and_threshold
				quantile_method:     .nearest_rank
				outlier_policy:      .tukey_iqr
				alpha:               0.05
				min_effect_ratio:    0.05
				min_samples:         5
				bootstrap_seed:      seed
				bootstrap_resamples: 200
			})!
			status = res.verdict.str()
			float_out = res.rel_change
		}
		'compare_insufficient_inconclusive' {
			samples_a := when_f64_array(ctx, case_id, 'samples')!
			defer {
				unsafe { samples_a.free() }
			}
			samples_b := when_f64_array(ctx, case_id, 'samples_b')!
			defer {
				unsafe { samples_b.free() }
			}
			min_s := int(ctx.when_int(case_id, 'int_input')!)
			seed := check.new_seed(11, 1, .xoshiro256ss_v1)!
			res := analysis.compare_samples(samples_a, samples_b, analysis.CompareConfig{
				direction:           .lower_is_better
				estimator:           .median
				decision_rule:       .bootstrap_ci_and_threshold
				quantile_method:     .linear_r7
				outlier_policy:      .tukey_iqr
				alpha:               0.05
				min_effect_ratio:    0.05
				min_samples:         min_s
				bootstrap_seed:      seed
				bootstrap_resamples: 200
			})!
			status = res.verdict.str()
			reason = res.inconclusive_reason.str()
		}
		'compare_welch_median_rejected' {
			samples_a := when_f64_array(ctx, case_id, 'samples')!
			defer {
				unsafe { samples_a.free() }
			}
			samples_b := when_f64_array(ctx, case_id, 'samples_b')!
			defer {
				unsafe { samples_b.free() }
			}
			if _ := analysis.compare_samples(samples_a, samples_b, analysis.CompareConfig{
				direction:           .lower_is_better
				estimator:           .median
				decision_rule:       .welch_and_threshold
				quantile_method:     .linear_r7
				outlier_policy:      .tukey_iqr
				alpha:               0.05
				min_effect_ratio:    0.05
				min_samples:         5
				bootstrap_seed:      check.Seed{}
				bootstrap_resamples: 0
			})
			{
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'paired_ratios_exact_and_reproducible' {
			samples_a := when_f64_array(ctx, case_id, 'samples')!
			defer {
				unsafe { samples_a.free() }
			}
			samples_b := when_f64_array(ctx, case_id, 'samples_b')!
			defer {
				unsafe { samples_b.free() }
			}
			seed_val := u64(ctx.when_int(case_id, 'int_input')!)
			seed := check.new_seed(seed_val, 1, .xoshiro256ss_v1)!
			cfg := analysis.PairedRatioConfig{
				direction:           .lower_is_better
				estimator:           .geometric_mean_of_ratios
				interval_semantics:  .two_sided_equal_tailed
				quantile_method:     .linear_r7
				alpha:               0.05
				min_effect_ratio:    0.10
				min_samples:         4
				bootstrap_seed:      seed
				bootstrap_resamples: 200
			}
			r1 := analysis.compare_paired_ratios(samples_a, samples_b, cfg)!
			r_med := analysis.compare_paired_ratios(samples_a, samples_b, analysis.PairedRatioConfig{
				...cfg
				estimator: .median_of_ratios
			})!
			r_rmed := analysis.compare_paired_ratios(samples_a, samples_b, analysis.PairedRatioConfig{
				...cfg
				estimator: .ratio_of_medians
			})!
			r_rmean := analysis.compare_paired_ratios(samples_a, samples_b, analysis.PairedRatioConfig{
				...cfg
				estimator: .ratio_of_means
			})!
			// Non-degenerate reproducibility & seed sensitivity check
			nd_a := [100.0, 100.0, 100.0, 100.0, 100.0, 100.0]
			nd_b := [45.0, 48.0, 50.0, 52.0, 55.0, 62.0]
			defer {
				unsafe {
					nd_a.free()
					nd_b.free()
				}
			}
			nd1 := analysis.compare_paired_ratios(nd_a, nd_b, cfg)!
			nd2 := analysis.compare_paired_ratios(nd_a, nd_b, cfg)!
			alt_seed := check.new_seed(seed_val + 555, 9, .xoshiro256ss_v1)!
			nd_alt := analysis.compare_paired_ratios(nd_a, nd_b, analysis.PairedRatioConfig{
				...cfg
				bootstrap_seed: alt_seed
			})!
			status = r1.verdict.str()
			float_out = math.round(r1.ratio_estimate * 1e12) / 1e12
			float_sec = math.round(r1.speedup * 1e12) / 1e12
			all_half := math.abs(r_med.ratio_estimate - 0.5) < 1e-12
				&& math.abs(r_rmed.ratio_estimate - 0.5) < 1e-12
				&& math.abs(r_rmean.ratio_estimate - 0.5) < 1e-12
			bool_out = all_half && nd1.has_interval && nd1.two_sided_ci.upper > nd1.two_sided_ci.lower
				&& math.f64_bits(nd1.two_sided_ci.lower) == math.f64_bits(nd2.two_sided_ci.lower)
				&& math.f64_bits(nd1.two_sided_ci.upper) == math.f64_bits(nd2.two_sided_ci.upper)
				&& (math.f64_bits(nd1.two_sided_ci.lower) != math.f64_bits(nd_alt.two_sided_ci.lower)
					|| math.f64_bits(nd1.two_sided_ci.upper) != math.f64_bits(nd_alt.two_sided_ci.upper))
			bool_sec = r1.has_interval && r1.two_sided_ci.upper < 0.90
		}
		'paired_ratios_interval_semantics' {
			samples_a := when_f64_array(ctx, case_id, 'samples')!
			defer {
				unsafe { samples_a.free() }
			}
			samples_b := when_f64_array(ctx, case_id, 'samples_b')!
			defer {
				unsafe { samples_b.free() }
			}
			seed_val := u64(ctx.when_int(case_id, 'int_input')!)
			seed := check.new_seed(seed_val, 77, .xoshiro256ss_v1)!
			two := analysis.compare_paired_ratios(samples_a, samples_b, analysis.PairedRatioConfig{
				direction:           .lower_is_better
				estimator:           .geometric_mean_of_ratios
				interval_semantics:  .two_sided_equal_tailed
				quantile_method:     .linear_r7
				alpha:               0.05
				min_effect_ratio:    0.05
				min_samples:         4
				bootstrap_seed:      seed
				bootstrap_resamples: 400
			})!
			one := analysis.compare_paired_ratios(samples_a, samples_b, analysis.PairedRatioConfig{
				direction:           .lower_is_better
				estimator:           .geometric_mean_of_ratios
				interval_semantics:  .one_sided_alpha
				quantile_method:     .linear_r7
				alpha:               0.05
				min_effect_ratio:    0.05
				min_samples:         4
				bootstrap_seed:      seed
				bootstrap_resamples: 400
			})!
			bool_out = two.two_sided_ci.lower <= two.one_sided_lower_bound
				&& two.one_sided_lower_bound <= two.one_sided_upper_bound
				&& two.one_sided_upper_bound < two.two_sided_ci.upper
			bool_sec = two.decision_upper_bound == two.two_sided_ci.upper
				&& one.decision_upper_bound == one.one_sided_upper_bound
		}
		'paired_ratios_length_mismatch' {
			samples_a := when_f64_array(ctx, case_id, 'samples')!
			defer {
				unsafe { samples_a.free() }
			}
			samples_b := when_f64_array(ctx, case_id, 'samples_b')!
			defer {
				unsafe { samples_b.free() }
			}
			seed := check.new_seed(69, 1, .xoshiro256ss_v1)!
			if _ := analysis.compare_paired_ratios(samples_a, samples_b, analysis.PairedRatioConfig{
				direction:           .lower_is_better
				estimator:           .median_of_ratios
				interval_semantics:  .two_sided_equal_tailed
				quantile_method:     .linear_r7
				alpha:               0.05
				min_effect_ratio:    0.05
				min_samples:         2
				bootstrap_seed:      seed
				bootstrap_resamples: 200
			}) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'paired_ratios_non_positive' {
			samples_a := when_f64_array(ctx, case_id, 'samples')!
			defer {
				unsafe { samples_a.free() }
			}
			samples_b := when_f64_array(ctx, case_id, 'samples_b')!
			defer {
				unsafe { samples_b.free() }
			}
			seed := check.new_seed(69, 1, .xoshiro256ss_v1)!
			if _ := analysis.compare_paired_ratios(samples_a, samples_b, analysis.PairedRatioConfig{
				direction:           .lower_is_better
				estimator:           .ratio_of_medians
				interval_semantics:  .two_sided_equal_tailed
				quantile_method:     .linear_r7
				alpha:               0.05
				min_effect_ratio:    0.05
				min_samples:         2
				bootstrap_seed:      seed
				bootstrap_resamples: 200
			}) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'paired_ratios_nan_rejected' {
			sa := [10.0, math.nan(), 30.0]
			sb := [10.0, 20.0, 30.0]
			defer {
				unsafe {
					sa.free()
					sb.free()
				}
			}
			seed := check.new_seed(69, 1, .xoshiro256ss_v1)!
			if _ := analysis.compare_paired_ratios(sa, sb, analysis.PairedRatioConfig{
				direction:           .lower_is_better
				estimator:           .ratio_of_means
				interval_semantics:  .two_sided_equal_tailed
				quantile_method:     .linear_r7
				alpha:               0.05
				min_effect_ratio:    0.05
				min_samples:         2
				bootstrap_seed:      seed
				bootstrap_resamples: 200
			}) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'holm_stepdown_ties' {
			pvals := when_f64_array(ctx, case_id, 'samples')!
			defer {
				unsafe { pvals.free() }
			}
			alpha := when_f64(ctx, case_id, 'float_input')!
			mut dst := []analysis.HolmEntry{len: pvals.len, cap: pvals.len}
			defer {
				unsafe { dst.free() }
			}
			hsum := analysis.holm_bonferroni_into(pvals, alpha, mut dst)!
			int_out = i64(hsum.statistically_rejected_count)
			float_out = math.round(dst[0].adjusted_p_value * 1e12) / 1e12
			float_sec = math.round(dst[1].adjusted_p_value * 1e12) / 1e12
			bool_out = dst[1].sorted_rank == 0 && dst[2].sorted_rank == 1
				&& math.f64_bits(dst[1].adjusted_p_value) == math.f64_bits(dst[2].adjusted_p_value)
				&& dst[3].original_index == 3
			observed_writes = ['out']
		}
		'holm_practical_effect_full_family' {
			pvals := when_f64_array(ctx, case_id, 'samples')!
			defer {
				unsafe { pvals.free() }
			}
			effs := when_f64_array(ctx, case_id, 'samples_b')!
			defer {
				unsafe { effs.free() }
			}
			alpha := when_f64(ctx, case_id, 'float_input')!
			min_eff := when_f64(ctx, case_id, 'float_arg')!
			mut dst := []analysis.HolmEntry{len: pvals.len, cap: pvals.len}
			defer {
				unsafe { dst.free() }
			}
			hsum := analysis.holm_bonferroni_with_effects_into(pvals, effs, analysis.HolmConfig{
				alpha:            alpha
				min_effect_ratio: min_eff
			}, mut dst)!
			int_out = i64(hsum.statistically_rejected_count)
			int_sec = i64(hsum.practically_significant_count)
			float_out = math.round(dst[1].adjusted_p_value * 1e12) / 1e12
			bool_out = hsum.family_size == pvals.len && dst[1].practically_relevant
				&& !dst[1].statistically_rejected
			observed_writes = ['out']
		}
		'holm_invalid_p_atomic' {
			pvals := when_f64_array(ctx, case_id, 'samples')!
			defer {
				unsafe { pvals.free() }
			}
			alpha := when_f64(ctx, case_id, 'float_input')!
			sentinel := analysis.HolmEntry{
				original_index: 777
				raw_p_value:    0.33
			}
			mut dst := []analysis.HolmEntry{len: pvals.len, cap: pvals.len, init: sentinel}
			defer {
				unsafe { dst.free() }
			}
			if _ := analysis.holm_bonferroni_into(pvals, alpha, mut dst) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			for e in dst {
				if e.original_index != 777 || e.raw_p_value != 0.33 || e.valid {
					observed_writes = ['out']
					break
				}
			}
		}
		else {
			return error('unsupported operation: ${op}')
		}
	}

	mut frame_map := map[string]json2.Any{}
	if 'out' !in observed_writes {
		frame_map['out'] = json2.Any(0)
	}
	if frame_map.len > 0 {
		frame_json := json2.Any(frame_map).json_str()
		defer {
			unsafe { frame_json.free() }
		}
		ctx.check_frame(case_id, frame_json)!
	}

	mut obs_map := map[string]json2.Any{}
	obs_map['ok'] = json2.Any(ok)
	obs_map['error_code'] = json2.Any(err_code)
	obs_map['category'] = json2.Any(category)
	obs_map['status'] = json2.Any(status)
	obs_map['reason'] = json2.Any(reason)
	obs_map['int_output'] = json2.Any(int_out)
	obs_map['int_secondary'] = json2.Any(int_sec)
	obs_map['float_output'] = json2.Any(float_out)
	obs_map['float_secondary'] = json2.Any(float_sec)
	obs_map['bool_output'] = json2.Any(bool_out)
	obs_map['bool_secondary'] = json2.Any(bool_sec)
	obs := json2.Any(obs_map).json_str()
	defer {
		unsafe {
			obs.free()
			if err_code != '' {
				err_code.free()
			}
		}
	}
	ctx.check_projection(case_id, obs)!
	if !ctx.in_mutation {
		payload := json2.decode[json2.Any](obs)!
		ctx.record_observation_with_writes(case_id, payload, observed_writes)
	}
}

fn test_bench_analysis_contract() ! {
	cases := [
		'quantile-linear-r7-distinguishes-from-nearest-rank',
		'classify-outliers-tukey-severe',
		'classify-outliers-undersized-buffer-fails-atomic',
		'classify-outliers-modified-z-mad',
		'summarize-nan-input-fails-closed',
		'student-t-cdf-and-two-sided-p-cauchy-exact',
		'welch-t-test-separated-and-zero-variance',
		'mann-whitney-u-and-cliffs-delta-ties',
		'bootstrap-ci-with-replacement-nondegenerate-and-reproducible',
		'compare-samples-regressed-under-bootstrap',
		'compare-samples-insufficient-samples-inconclusive',
		'compare-samples-contradictory-welch-median-fails-closed',
		'compare-paired-ratios-exact-estimand-and-reproducible',
		'compare-paired-ratios-interval-semantics-distinguished',
		'compare-paired-ratios-length-mismatch-fails-closed',
		'compare-paired-ratios-non-positive-fails-closed',
		'compare-paired-ratios-nan-fails-closed',
		'holm-bonferroni-step-down-ties-and-index-restore',
		'holm-bonferroni-practical-effect-preserves-family-size',
		'holm-bonferroni-invalid-p-value-fails-atomic',
	]
	outcome := drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'bench-analysis'
		test:     'tools.drift.tests.bench_analysis_drift_test#test_bench_analysis_contract'
		cases:    cases
	}, fn (mut ctx drift_v.DriftContext) ! {
		for cid in ctx.cases {
			run_analysis_case(mut ctx, cid)!
		}
	})!
	assert outcome == 'passed'
}
