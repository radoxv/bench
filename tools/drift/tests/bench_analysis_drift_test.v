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
