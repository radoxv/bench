module main

import base.clock
import base.context
import base.errors
import bench
import bench.analysis
import check
import drift_v
import math
import strconv
import time
import x.json2

struct CoreRunState {
mut:
	clk            clock.ManualClock
	step_ns        i64
	teardown_calls int
	fail_work      bool
	double_stop    bool
	digest         u64
}

fn core_work_basic(mut b bench.Bencher, ud voidptr) ! {
	mut st := unsafe { &CoreRunState(ud) }
	if st.double_stop {
		b.stop_timer()!
		b.stop_timer()!
		return
	}
	if st.fail_work {
		return errors.new_literal(99001, .conflict, 'synthetic workload failure')
	}
	mut acc := u64(0)
	for i := u64(0); i < b.iters(); i++ {
		acc += bench.black_box_u64(i + 1)
		st.clk.advance(time.Duration(st.step_ns))!
	}
	b.keep_u64(acc)
	b.set_output_digest(st.digest)
	b.set_quality_passed(true)
}

fn core_setup_noop(_ voidptr) ! {}

fn core_teardown_count(ud voidptr) {
	mut st := unsafe { &CoreRunState(ud) }
	st.teardown_calls++
}

struct CoreOverheadClock {
mut:
	now_ns  u64
	step_ns u64
	work_ns u64
}

fn core_overhead_now_cb(ud voidptr) u64 {
	mut st := unsafe { &CoreOverheadClock(ud) }
	cur := st.now_ns
	st.now_ns += st.step_ns
	return cur
}

fn core_overhead_work(mut b bench.Bencher, ud voidptr) ! {
	mut st := unsafe { &CoreOverheadClock(ud) }
	if st.work_ns > st.step_ns {
		st.now_ns += st.work_ns - st.step_ns
	}
	b.keep_u64(bench.black_box_u64(b.iters()))
}

fn make_core_env(clk_kind bench.ClockKind, machine_tag string) !bench.Environment {
	return bench.capture_environment(bench.EnvironmentConfig{
		os_label:        'linux'
		toolchain_label: 'v-gcc'
		memory_mode:     bench.compiled_memory_mode()
		build_profile:   .release_prod
		clock_kind:      clk_kind
		machine_tag:     machine_tag
	})
}

fn default_core_summary_cfg() analysis.SummaryConfig {
	return analysis.SummaryConfig{
		quantile_method: .linear_r7
		outlier_policy:  .tukey_iqr
		trim_fraction:   0.0
	}
}

fn default_core_compare_cfg(qpol bench.QualityEquivalencePolicy, epol bench.EnvCompatibilityPolicy, mpol bench.MismatchPolicy) !bench.BenchCompareConfig {
	seed := check.new_seed(17, 1, .xoshiro256ss_v1)!
	return bench.BenchCompareConfig{
		metric:          .ns_per_op
		analysis:        analysis.CompareConfig{
			direction:           .lower_is_better
			estimator:           .median
			decision_rule:       .bootstrap_ci_and_threshold
			quantile_method:     .linear_r7
			outlier_policy:      .tukey_iqr
			alpha:               0.05
			min_effect_ratio:    0.05
			min_samples:         5
			bootstrap_seed:      seed
			bootstrap_resamples: 200
		}
		env_policy:      epol
		quality_policy:  qpol
		mismatch_policy: mpol
	}
}

fn run_core_case(mut ctx drift_v.DriftContext, case_id string) ! {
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
	mut text_out := ''
	mut hex_out := ''
	mut observed_writes := []string{}

	match op {
		'blackbox_identity' {
			raw := ctx.when_str(case_id, 'text_arg')!
			val := strconv.parse_uint(raw, 16, 64)!
			res_u64 := bench.black_box_u64(val)
			text_out = '${res_u64:016x}'
			neg_zero := math.f64_from_bits(u64(0x8000000000000000))
			res_f64 := bench.black_box_f64(neg_zero)
			bits := math.f64_bits(res_f64)
			hex_out = '${bits:016x}'
		}
		'run_linear_scaling' {
			warmup_iters := u64(ctx.when_int(case_id, 'int_input')!)
			iters_per_sample := u64(ctx.when_int(case_id, 'int_arg')!)
			step_ns := ctx.when_int(case_id, 'int_limit')!
			wall := clock.parse('2026-01-01T00:00:00Z')!
			mut st := &CoreRunState{
				clk:     clock.new_manual_clock(wall, 1000)!
				step_ns: step_ns
				digest:  0x1234
			}
			defer {
				st.clk.destroy()
				unsafe { free(st) }
			}
			clk_src := st.clk.monotonic_source()!
			env := make_core_env(.manual_virtual, 'drift-core')!
			unit := bench.new_functional_unit(1, 'op')!
			c := bench.new_case(bench.CaseConfig{
				name:       'core.linear'
				unit:       unit
				env:        env
				func:       core_work_basic
				hook_scope: .none
				user_data:  voidptr(st)
			})!
			rcfg := bench.RunConfig{
				clock:                 clk_src
				warmup_policy:         .fixed_iters
				warmup_iters:          warmup_iters
				batch_policy:          .fixed_iters
				iters_per_sample:      iters_per_sample
				sample_count:          6
				max_total_duration_ns: 1_000_000_000
				overhead_policy:       .disabled
				summary_config:        default_core_summary_cfg()
				quality_policy:        .disabled
				counter_policy:        .disabled
				alloc_policy:          .disabled
			}
			mut rep := bench.run(c, rcfg)!
			defer {
				rep.destroy()
			}
			int_out = i64(rep.warmup_iters_executed)
			int_sec = i64(rep.sample_count())
			float_out = rep.ns_per_op_summary.p50
			s0 := rep.sample_at(0)!
			float_sec = s0.ops_per_sec()!
			observed_writes = ['state']
		}
		'run_target_sample_calibration' {
			target_ns := u64(ctx.when_int(case_id, 'int_input')!)
			step_ns := ctx.when_int(case_id, 'int_arg')!
			max_iters := u64(ctx.when_int(case_id, 'int_limit')!)
			wall := clock.parse('2026-01-01T00:00:00Z')!
			mut st := &CoreRunState{
				clk:     clock.new_manual_clock(wall, 1000)!
				step_ns: step_ns
				digest:  0x1234
			}
			defer {
				st.clk.destroy()
				unsafe { free(st) }
			}
			clk_src := st.clk.monotonic_source()!
			env := make_core_env(.manual_virtual, 'drift-core')!
			unit := bench.new_functional_unit(1, 'op')!
			c := bench.new_case(bench.CaseConfig{
				name:       'core.calibrate'
				unit:       unit
				env:        env
				func:       core_work_basic
				hook_scope: .none
				user_data:  voidptr(st)
			})!
			rcfg := bench.RunConfig{
				clock:                 clk_src
				warmup_policy:         .disabled
				batch_policy:          .target_sample_ns
				target_sample_ns:      target_ns
				min_iters_per_sample:  1
				max_iters_per_sample:  max_iters
				sample_count:          4
				max_total_duration_ns: 1_000_000_000
				overhead_policy:       .disabled
				summary_config:        default_core_summary_cfg()
				quality_policy:        .disabled
				counter_policy:        .disabled
				alloc_policy:          .disabled
			}
			mut rep := bench.run(c, rcfg)!
			defer {
				rep.destroy()
			}
			int_out = i64(rep.calibrated_iters_per_sample)
			float_out = rep.ns_per_op_summary.p50
			observed_writes = ['state']
		}
		'run_overhead_subtract' {
			ov_step := u64(ctx.when_int(case_id, 'int_input')!)
			work_ns := u64(ctx.when_int(case_id, 'int_arg')!)
			mut st := &CoreOverheadClock{
				now_ns:  1000
				step_ns: ov_step
				work_ns: work_ns
			}
			defer {
				unsafe { free(st) }
			}
			clk_src := context.new_monotonic_source(core_overhead_now_cb, voidptr(st),
				9001)!
			env := make_core_env(.manual_virtual, 'drift-core')!
			unit := bench.new_functional_unit(1, 'op')!
			c := bench.new_case(bench.CaseConfig{
				name:       'core.overhead'
				unit:       unit
				env:        env
				func:       core_overhead_work
				hook_scope: .none
				user_data:  voidptr(st)
			})!
			rcfg := bench.RunConfig{
				clock:                 clk_src
				warmup_policy:         .disabled
				batch_policy:          .fixed_iters
				iters_per_sample:      1
				sample_count:          3
				max_total_duration_ns: 1_000_000_000
				overhead_policy:       .subtract_clamped
				overhead_samples:      5
				summary_config:        default_core_summary_cfg()
				quality_policy:        .disabled
				counter_policy:        .disabled
				alloc_policy:          .disabled
			}
			mut rep := bench.run(c, rcfg)!
			defer {
				rep.destroy()
			}
			int_out = i64(rep.overhead_per_sample_ns)
			s0 := rep.sample_at(0)!
			int_sec = i64(s0.effective_elapsed_ns)
			bool_out = rep.has_overhead
			observed_writes = ['state']
		}
		'run_zero_clock_rejected' {
			wall := clock.parse('2026-01-01T00:00:00Z')!
			mut st := &CoreRunState{
				clk:     clock.new_manual_clock(wall, 1000)!
				step_ns: 10
			}
			defer {
				st.clk.destroy()
				unsafe { free(st) }
			}
			env := make_core_env(.manual_virtual, 'drift-core')!
			unit := bench.new_functional_unit(1, 'op')!
			c := bench.new_case(bench.CaseConfig{
				name:       'core.zeroclock'
				unit:       unit
				env:        env
				func:       core_work_basic
				hook_scope: .none
				user_data:  voidptr(st)
			})!
			rcfg := bench.RunConfig{
				clock:                 context.MonotonicClockRef{}
				warmup_policy:         .disabled
				batch_policy:          .fixed_iters
				iters_per_sample:      1
				sample_count:          2
				max_total_duration_ns: 1_000_000
				overhead_policy:       .disabled
				summary_config:        default_core_summary_cfg()
				quality_policy:        .disabled
				counter_policy:        .disabled
				alloc_policy:          .disabled
			}
			if mut rep := bench.run(c, rcfg) {
				rep.destroy()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'run_double_stop_timer' {
			wall := clock.parse('2026-01-01T00:00:00Z')!
			mut st := &CoreRunState{
				clk:         clock.new_manual_clock(wall, 1000)!
				double_stop: true
			}
			defer {
				st.clk.destroy()
				unsafe { free(st) }
			}
			clk_src := st.clk.monotonic_source()!
			env := make_core_env(.manual_virtual, 'drift-core')!
			unit := bench.new_functional_unit(1, 'op')!
			c := bench.new_case(bench.CaseConfig{
				name:       'core.doublestop'
				unit:       unit
				env:        env
				func:       core_work_basic
				hook_scope: .none
				user_data:  voidptr(st)
			})!
			rcfg := bench.RunConfig{
				clock:                 clk_src
				warmup_policy:         .disabled
				batch_policy:          .fixed_iters
				iters_per_sample:      1
				sample_count:          2
				max_total_duration_ns: 1_000_000
				overhead_policy:       .disabled
				summary_config:        default_core_summary_cfg()
				quality_policy:        .disabled
				counter_policy:        .disabled
				alloc_policy:          .disabled
			}
			if mut rep := bench.run(c, rcfg) {
				rep.destroy()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			observed_writes = ['state']
		}
		'run_teardown_on_error' {
			wall := clock.parse('2026-01-01T00:00:00Z')!
			mut st := &CoreRunState{
				clk:       clock.new_manual_clock(wall, 1000)!
				fail_work: true
			}
			defer {
				st.clk.destroy()
				unsafe { free(st) }
			}
			clk_src := st.clk.monotonic_source()!
			env := make_core_env(.manual_virtual, 'drift-core')!
			unit := bench.new_functional_unit(1, 'op')!
			c := bench.new_case(bench.CaseConfig{
				name:       'core.teardown'
				unit:       unit
				env:        env
				func:       core_work_basic
				setup:      core_setup_noop
				teardown:   core_teardown_count
				hook_scope: .once_per_run
				user_data:  voidptr(st)
			})!
			rcfg := bench.RunConfig{
				clock:                 clk_src
				warmup_policy:         .disabled
				batch_policy:          .fixed_iters
				iters_per_sample:      1
				sample_count:          2
				max_total_duration_ns: 1_000_000
				overhead_policy:       .disabled
				summary_config:        default_core_summary_cfg()
				quality_policy:        .disabled
				counter_policy:        .disabled
				alloc_policy:          .disabled
			}
			if mut rep := bench.run(c, rcfg) {
				rep.destroy()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			int_out = i64(st.teardown_calls)
			observed_writes = ['state']
		}
		'run_budget_exceeded' {
			max_ns := u64(ctx.when_int(case_id, 'int_input')!)
			step_ns := ctx.when_int(case_id, 'int_arg')!
			wall := clock.parse('2026-01-01T00:00:00Z')!
			mut st := &CoreRunState{
				clk:     clock.new_manual_clock(wall, 1000)!
				step_ns: step_ns
			}
			defer {
				st.clk.destroy()
				unsafe { free(st) }
			}
			clk_src := st.clk.monotonic_source()!
			env := make_core_env(.manual_virtual, 'drift-core')!
			unit := bench.new_functional_unit(1, 'op')!
			c := bench.new_case(bench.CaseConfig{
				name:       'core.budget'
				unit:       unit
				env:        env
				func:       core_work_basic
				hook_scope: .none
				user_data:  voidptr(st)
			})!
			rcfg := bench.RunConfig{
				clock:                 clk_src
				warmup_policy:         .disabled
				batch_policy:          .fixed_iters
				iters_per_sample:      1
				sample_count:          4
				max_total_duration_ns: max_ns
				overhead_policy:       .disabled
				summary_config:        default_core_summary_cfg()
				quality_policy:        .disabled
				counter_policy:        .disabled
				alloc_policy:          .disabled
			}
			if mut rep := bench.run(c, rcfg) {
				rep.destroy()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			observed_writes = ['state']
		}
		'sample_missing_bytes' {
			s := bench.Sample{
				sample_index:         0
				iters:                10
				raw_elapsed_ns:       100
				effective_elapsed_ns: 100
				ops_per_iter:         1
				bytes_per_iter:       0
				has_bytes:            false
				valid:                true
			}
			if _ := s.bytes_per_op() {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'compare_improved' {
			base_ns := ctx.when_int(case_id, 'int_input')!
			cand_ns := ctx.when_int(case_id, 'int_arg')!
			wall := clock.parse('2026-01-01T00:00:00Z')!
			mut st_base := &CoreRunState{
				clk:     clock.new_manual_clock(wall, 1000)!
				step_ns: base_ns
				digest:  0xabc123
			}
			defer {
				st_base.clk.destroy()
				unsafe { free(st_base) }
			}
			mut st_cand := &CoreRunState{
				clk:     clock.new_manual_clock(wall, 1000)!
				step_ns: cand_ns
				digest:  0xabc123
			}
			defer {
				st_cand.clk.destroy()
				unsafe { free(st_cand) }
			}
			env := make_core_env(.manual_virtual, 'drift-core')!
			unit := bench.new_functional_unit(1, 'op')!
			c_base := bench.new_case(bench.CaseConfig{
				name:       'core.base'
				unit:       unit
				env:        env
				func:       core_work_basic
				hook_scope: .none
				user_data:  voidptr(st_base)
			})!
			c_cand := bench.new_case(bench.CaseConfig{
				name:       'core.cand'
				unit:       unit
				env:        env
				func:       core_work_basic
				hook_scope: .none
				user_data:  voidptr(st_cand)
			})!
			mut rep_base := bench.run(c_base, bench.RunConfig{
				clock:                 st_base.clk.monotonic_source()!
				warmup_policy:         .disabled
				batch_policy:          .fixed_iters
				iters_per_sample:      1
				sample_count:          8
				max_total_duration_ns: 1_000_000_000
				overhead_policy:       .disabled
				summary_config:        default_core_summary_cfg()
				quality_policy:        .require_pass
				counter_policy:        .disabled
				alloc_policy:          .disabled
			})!
			defer {
				rep_base.destroy()
			}
			mut rep_cand := bench.run(c_cand, bench.RunConfig{
				clock:                 st_cand.clk.monotonic_source()!
				warmup_policy:         .disabled
				batch_policy:          .fixed_iters
				iters_per_sample:      1
				sample_count:          8
				max_total_duration_ns: 1_000_000_000
				overhead_policy:       .disabled
				summary_config:        default_core_summary_cfg()
				quality_policy:        .require_pass
				counter_policy:        .disabled
				alloc_policy:          .disabled
			})!
			defer {
				rep_cand.destroy()
			}
			cmp_cfg := default_core_compare_cfg(.require_digest_match, .strict_identical,
				.fail_error)!
			cmp := bench.compare(&rep_base, &rep_cand, cmp_cfg)!
			status = cmp.verdict.str()
			float_out = cmp.stats.rel_change
			observed_writes = ['state']
		}
		'compare_quality_mismatch_fail' {
			d_base := u64(ctx.when_int(case_id, 'int_input')!)
			d_cand := u64(ctx.when_int(case_id, 'int_arg')!)
			env := make_core_env(.manual_virtual, 'drift-core')!
			unit := bench.new_functional_unit(1, 'op')!
			proto := bench.RunProtocol{
				warmup_policy:   .disabled
				batch_policy:    .fixed_iters
				overhead_policy: .disabled
				quality_policy:  .require_pass
				counter_policy:  .disabled
				alloc_policy:    .disabled
			}
			vals := [100.0, 100.0, 100.0, 100.0, 100.0]
			defer {
				unsafe { vals.free() }
			}
			s_base := bench.CompareSeries{
				name:      bench.new_label('base')!
				env:       env
				unit:      unit
				protocol:  proto
				quality:   bench.QualityObservation{
					checked:       true
					passed:        true
					output_digest: d_base
					has_digest:    true
				}
				values:    vals
				available: true
				valid:     true
			}
			s_cand := bench.CompareSeries{
				name:      bench.new_label('cand')!
				env:       env
				unit:      unit
				protocol:  proto
				quality:   bench.QualityObservation{
					checked:       true
					passed:        true
					output_digest: d_cand
					has_digest:    true
				}
				values:    vals
				available: true
				valid:     true
			}
			cmp_cfg := default_core_compare_cfg(.require_digest_match, .strict_identical,
				.fail_error)!
			if _ := bench.compare_series(s_base, s_cand, cmp_cfg) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'compare_env_mismatch_inconclusive' {
			env_base := make_core_env(.manual_virtual, 'host-a')!
			env_cand := make_core_env(.manual_virtual, 'host-b')!
			unit := bench.new_functional_unit(1, 'op')!
			proto := bench.RunProtocol{
				warmup_policy:   .disabled
				batch_policy:    .fixed_iters
				overhead_policy: .disabled
				quality_policy:  .require_pass
				counter_policy:  .disabled
				alloc_policy:    .disabled
			}
			vals := [100.0, 100.0, 100.0, 100.0, 100.0]
			defer {
				unsafe { vals.free() }
			}
			s_base := bench.CompareSeries{
				name:      bench.new_label('base')!
				env:       env_base
				unit:      unit
				protocol:  proto
				quality:   bench.QualityObservation{
					checked: true
					passed:  true
				}
				values:    vals
				available: true
				valid:     true
			}
			s_cand := bench.CompareSeries{
				name:      bench.new_label('cand')!
				env:       env_cand
				unit:      unit
				protocol:  proto
				quality:   bench.QualityObservation{
					checked: true
					passed:  true
				}
				values:    vals
				available: true
				valid:     true
			}
			cmp_cfg := default_core_compare_cfg(.require_both_passed, .strict_identical,
				.mark_inconclusive)!
			cmp := bench.compare_series(s_base, s_cand, cmp_cfg)!
			status = cmp.verdict.str()
			reason = cmp.gate_reason.str()
			bool_out = cmp.env_compat.compatible
		}
		else {
			return error('unsupported operation: ${op}')
		}
	}

	mut frame_map := map[string]json2.Any{}
	if 'state' !in observed_writes {
		frame_map['state'] = json2.Any(0)
	}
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
	obs_map['text_output'] = json2.Any(text_out)
	obs_map['hex_output'] = json2.Any(hex_out)
	obs := json2.Any(obs_map).json_str()
	defer {
		unsafe {
			obs.free()
			if err_code != '' {
				err_code.free()
			}
			if text_out != '' {
				text_out.free()
			}
			if hex_out != '' {
				hex_out.free()
			}
		}
	}
	ctx.check_projection(case_id, obs)!
	if !ctx.in_mutation {
		payload := json2.decode[json2.Any](obs)!
		ctx.record_observation_with_writes(case_id, payload, observed_writes)
	}
}

fn test_bench_core_contract() ! {
	cases := [
		'blackbox-value-and-ieee-bit-identity',
		'run-manual-clock-linear-scaling-and-warmup',
		'run-target-sample-ns-calibration',
		'run-overhead-subtract-clamped',
		'run-zero-clock-fails-closed',
		'run-timer-misuse-propagates',
		'run-teardown-executes-on-workload-failure',
		'run-budget-exceeded-fails-closed',
		'sample-missing-bytes-never-zero',
		'compare-detects-improvement-with-matching-quality',
		'compare-quality-digest-mismatch-fails-closed',
		'compare-env-mismatch-marks-inconclusive-under-policy',
	]
	outcome := drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'bench-core'
		test:     'tools.drift.tests.bench_core_drift_test#test_bench_core_contract'
		cases:    cases
	}, fn (mut ctx drift_v.DriftContext) ! {
		for cid in ctx.cases {
			run_core_case(mut ctx, cid)!
		}
	})!
	assert outcome == 'passed'
}
