module bench

import base.clock
import base.errors
import bench.analysis
import check
import check.numerics
import kernels.cpu
import math
import time

struct LawWorkState {
mut:
	clk     clock.ManualClock
	step_ns i64
	digest  u64
	score   f64
}

fn law_work(mut b Bencher, ud voidptr) ! {
	mut st := unsafe { &LawWorkState(ud) }
	mut acc := u64(0)
	for i := u64(0); i < b.iters(); i++ {
		acc += black_box_u64(i + 1)
		st.clk.advance(time.Duration(st.step_ns))!
	}
	b.keep_u64(acc)
	b.set_output_digest(st.digest)
	b.set_quality_score(st.score)!
	b.set_quality_passed(true)
}

fn test_law_black_box_bit_identity() {
	mut u_vals := [u64(0), 1, 42, u64(0xdead_beef_cafe_babe), max_u64]
	defer {
		unsafe { u_vals.free() }
	}
	for u in u_vals {
		assert black_box_u64(u) == u
	}
	mut i_vals := [min_i64, -1, 0, 1, max_i64]
	defer {
		unsafe { i_vals.free() }
	}
	for i in i_vals {
		assert black_box_i64(i) == i
	}

	neg_zero := math.copysign(0.0, -1.0)
	nan_payload := math.f64_from_bits(u64(0x7ff8_1234_5678_9abc))
	mut f_vals := [0.0, neg_zero, 1.5, -1e100, math.inf(1), math.inf(-1), nan_payload]
	defer {
		unsafe { f_vals.free() }
	}
	for f in f_vals {
		out := black_box_f64(f)
		assert math.f64_bits(out) == math.f64_bits(f)
	}

	mut x := u64(7)
	p := voidptr(&x)
	assert black_box_ptr(p) == p
	mut bb_bytes := [u8(1), u8(2), u8(3)]
	defer {
		unsafe { bb_bytes.free() }
	}
	black_box_bytes(bb_bytes)
	black_box_bytes([]u8{})
	clobber_memory()
}

fn test_law_linear_timing_scaling() {
	wall := clock.parse('2026-01-01T00:00:00Z') or { panic(err) }
	mut mclk := clock.new_manual_clock(wall, 1000) or { panic(err) }
	clk_src := mclk.monotonic_source() or { panic(err) }
	env := capture_environment(EnvironmentConfig{
		os_label:        'linux'
		toolchain_label: 'v-gcc'
		memory_mode:     compiled_memory_mode()
		build_profile:   .release_prod
		clock_kind:      .manual_virtual
		machine_tag:     'law-host'
	}) or { panic(err) }

	mut ops_list := [u64(1), 4, 8]
	defer {
		unsafe { ops_list.free() }
	}
	mut iters_list := [u64(2), 5]
	defer {
		unsafe { iters_list.free() }
	}
	t_ns := i64(250)

	for k in ops_list {
		unit := new_byte_functional_unit(k, k * 16, 'op') or { panic(err) }
		for m in iters_list {
			mut st := &LawWorkState{
				clk:     mclk
				step_ns: i64(k) * t_ns
				digest:  0xabcd
				score:   1.0
			}
			defer {
				unsafe { free(st) }
			}
			c := new_case(CaseConfig{
				name:       'law.linear'
				unit:       unit
				env:        env
				func:       law_work
				hook_scope: .none
				user_data:  voidptr(st)
			}) or { panic(err) }
			mut rep := run(c, RunConfig{
				clock:                 clk_src
				warmup_policy:         .disabled
				batch_policy:          .fixed_iters
				iters_per_sample:      m
				sample_count:          3
				max_total_duration_ns: 1_000_000_000
				overhead_policy:       .measure_only
				overhead_samples:      3
				summary_config:        analysis.SummaryConfig{
					quantile_method: .linear_r7
					outlier_policy:  .tukey_iqr
					trim_fraction:   0.0
				}
				quality_policy:        .require_pass
				counter_policy:        .disabled
				alloc_policy:          .disabled
			}) or { panic(err) }
			s := rep.sample_at(0) or { panic(err) }
			assert s.raw_elapsed_ns == m * k * u64(t_ns)
			assert (s.ns_per_op() or { panic(err) }) == f64(t_ns)
			assert (s.ns_per_iter() or { panic(err) }) == f64(k * u64(t_ns))
			assert (s.ops_per_sec() or { panic(err) }) == 1e9 / f64(t_ns)
			assert (s.bytes_per_sec() or { panic(err) }) == (1e9 / f64(t_ns)) * 16.0
			rep.destroy()
		}
	}
	mclk.destroy()
}

fn base_spec() EnvironmentSpec {
	return EnvironmentSpec{
		arch:             .amd64
		cpu_feature_bits: cpu.feature_bit(.avx2)
		logical_cores:    8
		physical_cores:   4
		physical_known:   true
		is_uniform:       true
		uniform_known:    true
		cache_line_bytes: 64
		cache_line_known: true
		l1d_bytes:        32768
		l1d_known:        true
		l2_bytes:         262144
		l2_known:         true
		l3_bytes:         8388608
		l3_known:         true
		pointer_bits:     64
		is_little_endian: true
		os_label:         'linux'
		toolchain_label:  'v-gcc'
		memory_mode:      .gc_none
		build_profile:    .release_prod
		clock_kind:       .manual_virtual
		machine_tag:      'node-0'
	}
}

fn test_law_environment_equivalence_relation() {
	s0 := base_spec()
	e0 := synthetic_environment(s0) or { panic(err) }
	// Reflexive
	assert (check_environment_compatibility(e0, e0, .strict_identical) or { panic(err) }).compatible

	mut perturbed := []EnvironmentSpec{cap: 11}
	defer {
		unsafe { perturbed.free() }
	}
	perturbed << EnvironmentSpec{
		...s0
		arch: .arm64
	}
	perturbed << EnvironmentSpec{
		...s0
		cpu_feature_bits: cpu.feature_bit(.sse42)
	}
	perturbed << EnvironmentSpec{
		...s0
		logical_cores: 16
	}
	perturbed << EnvironmentSpec{
		...s0
		cache_line_bytes: 128
	}
	perturbed << EnvironmentSpec{
		...s0
		os_label: 'darwin'
	}
	perturbed << EnvironmentSpec{
		...s0
		toolchain_label: 'v-clang'
	}
	perturbed << EnvironmentSpec{
		...s0
		memory_mode: .gc_default
	}
	perturbed << EnvironmentSpec{
		...s0
		build_profile: .debug
	}
	perturbed << EnvironmentSpec{
		...s0
		clock_kind: .os_monotonic
	}
	perturbed << EnvironmentSpec{
		...s0
		machine_tag: 'node-1'
	}
	perturbed << EnvironmentSpec{
		...s0
		l1d_known: false
		l1d_bytes: 0
	}

	for ps in perturbed {
		ep := synthetic_environment(ps) or { panic(err) }
		r1 := check_environment_compatibility(e0, ep, .strict_identical) or { panic(err) }
		r2 := check_environment_compatibility(ep, e0, .strict_identical) or { panic(err) }
		assert !r1.compatible
		assert !r2.compatible
	}
}

fn test_law_quality_equivalence_gating() {
	wall := clock.parse('2026-01-01T00:00:00Z') or { panic(err) }
	mut mclk := clock.new_manual_clock(wall, 1000) or { panic(err) }
	clk_src := mclk.monotonic_source() or { panic(err) }
	env := capture_environment(EnvironmentConfig{
		os_label:        'linux'
		toolchain_label: 'v-gcc'
		memory_mode:     compiled_memory_mode()
		build_profile:   .release_prod
		clock_kind:      .manual_virtual
		machine_tag:     'law-host'
	}) or { panic(err) }
	unit := new_functional_unit(1, 'op') or { panic(err) }

	mut st_b := &LawWorkState{
		clk:     mclk
		step_ns: 200
		digest:  0x1111
		score:   1.00
	}
	defer {
		unsafe { free(st_b) }
	}
	mut st_c := &LawWorkState{
		clk:     mclk
		step_ns: 100
		digest:  0x2222
		score:   1.05
	}
	defer {
		unsafe { free(st_c) }
	}
	cb := new_case(CaseConfig{
		name:       'q.base'
		unit:       unit
		env:        env
		func:       law_work
		hook_scope: .none
		user_data:  voidptr(st_b)
	}) or { panic(err) }
	cc := new_case(CaseConfig{
		name:       'q.cand'
		unit:       unit
		env:        env
		func:       law_work
		hook_scope: .none
		user_data:  voidptr(st_c)
	}) or { panic(err) }
	rcfg := RunConfig{
		clock:                 clk_src
		warmup_policy:         .disabled
		batch_policy:          .fixed_iters
		iters_per_sample:      2
		sample_count:          6
		max_total_duration_ns: 1_000_000_000
		overhead_policy:       .disabled
		summary_config:        analysis.SummaryConfig{
			quantile_method: .linear_r7
			outlier_policy:  .tukey_iqr
			trim_fraction:   0.0
		}
		quality_policy:        .require_pass
		counter_policy:        .disabled
		alloc_policy:          .disabled
	}
	mut rb := run(cb, rcfg) or { panic(err) }
	mut rc := run(cc, rcfg) or { panic(err) }

	seed := check.new_seed(99, 1, .xoshiro256ss_v1) or { panic(err) }
	acfg := analysis.CompareConfig{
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

	// Differing digest -> inconclusive or error
	r_dig := compare(&rb, &rc, BenchCompareConfig{
		metric:          .ns_per_op
		analysis:        acfg
		env_policy:      .strict_identical
		quality_policy:  .require_digest_match
		mismatch_policy: .mark_inconclusive
	}) or { panic(err) }
	assert r_dig.verdict == .inconclusive
	assert r_dig.gate_reason == .quality_mismatch

	// Score tol 0.01 -> fails (.fail_error)
	tol_tight := numerics.tol_abs(0.01) or { panic(err) }
	if _ := compare(&rb, &rc, BenchCompareConfig{
		metric:          .ns_per_op
		analysis:        acfg
		env_policy:      .strict_identical
		quality_policy:  .require_score_within_tol
		quality_tol:     tol_tight
		quality_mode:    numerics.strict_ieee_mode()
		mismatch_policy: .fail_error
	}) {
		assert false
	} else {
		assert err.code() == err_quality_mismatch
		errors.destroy_error(err)
	}

	// Score tol 0.1 -> passes and reports .improved
	tol_loose := numerics.tol_abs(0.1) or { panic(err) }
	r_ok := compare(&rb, &rc, BenchCompareConfig{
		metric:          .ns_per_op
		analysis:        acfg
		env_policy:      .strict_identical
		quality_policy:  .require_score_within_tol
		quality_tol:     tol_loose
		quality_mode:    numerics.strict_ieee_mode()
		mismatch_policy: .fail_error
	}) or { panic(err) }
	assert r_ok.verdict == .improved
	assert r_ok.gate_reason == .none
	rb.destroy()
	rc.destroy()
	mclk.destroy()
}
