module bench

import base.clock
import base.context
import base.errors
import base.realtime
import bench.analysis
import bench.counters
import check
import kernels.cpu
import kernels.units
import time

struct TestWorkState {
mut:
	clk            clock.ManualClock
	has_clk        bool
	step_ns        i64
	alloc_tracker  &counters.AllocTracker = unsafe { nil }
	alloc_bytes    u64
	setup_calls    int
	teardown_calls int
	quality_calls  int
	fail_on_call   int
	call_count     int
	digest_base    u64
	vary_digest    bool
	score_val      f64
	pass_quality   bool = true
}

fn make_manual_env(clk_kind ClockKind) Environment {
	return capture_environment(EnvironmentConfig{
		os_label:        'linux'
		toolchain_label: 'v-gcc'
		memory_mode:     compiled_memory_mode()
		build_profile:   .release_prod
		clock_kind:      clk_kind
		machine_tag:     'test-host'
	}) or { panic(err) }
}

fn default_summary_cfg() analysis.SummaryConfig {
	return analysis.SummaryConfig{
		quantile_method: .linear_r7
		outlier_policy:  .tukey_iqr
		trim_fraction:   0.0
	}
}

fn default_compare_analysis_cfg(dir analysis.OptimizationDirection) analysis.CompareConfig {
	seed := check.new_seed(17, 1, .xoshiro256ss_v1) or { panic(err) }
	return analysis.CompareConfig{
		direction:           dir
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
}

fn bench_work_basic(mut b Bencher, ud voidptr) ! {
	mut st := unsafe { &TestWorkState(ud) }
	st.call_count++
	if st.fail_on_call > 0 && st.call_count == st.fail_on_call {
		return errors.new_literal(99999, .conflict, 'synthetic workload failure')
	}
	mut acc := u64(0)
	for i := u64(0); i < b.iters(); i++ {
		acc += black_box_u64(i + 1)
		if st.has_clk && st.step_ns != 0 {
			st.clk.advance(time.Duration(st.step_ns))!
		}
		if st.alloc_tracker != unsafe { nil } && st.alloc_bytes > 0 {
			st.alloc_tracker.record_alloc(st.alloc_bytes)!
			st.alloc_tracker.record_free(st.alloc_bytes)!
		}
	}
	b.keep_u64(acc)
	b.keep_i64(i64(acc))
	b.keep_f64(f64(acc))
	b.keep_ptr(ud)
	mut kbytes := [u8(1), u8(2)]
	defer {
		unsafe { kbytes.free() }
	}
	b.keep_bytes(kbytes)
	d := if st.vary_digest { st.digest_base + u64(st.call_count) } else { st.digest_base }
	b.set_output_digest(d)
	b.set_quality_score(st.score_val)!
	b.set_quality_passed(st.pass_quality)
}

fn hook_setup_ok(ud voidptr) ! {
	mut st := unsafe { &TestWorkState(ud) }
	st.setup_calls++
}

fn hook_setup_fail(ud voidptr) ! {
	mut st := unsafe { &TestWorkState(ud) }
	st.setup_calls++
	return errors.new_literal(99998, .conflict, 'setup failed')
}

fn hook_teardown_ok(ud voidptr) {
	mut st := unsafe { &TestWorkState(ud) }
	st.teardown_calls++
}

fn quality_override_ok(ud voidptr) !QualityObservation {
	mut st := unsafe { &TestWorkState(ud) }
	st.quality_calls++
	return QualityObservation{
		checked:       true
		passed:        true
		output_digest: 0xdeadbeef
		has_digest:    true
		score:         1.0
		has_score:     true
	}
}

fn quality_override_fail(_ voidptr) !QualityObservation {
	return errors.new_literal(99997, .conflict, 'quality fn failed')
}

fn timer_double_start(mut b Bencher, _ voidptr) ! {
	b.start_timer()!
}

fn timer_double_stop(mut b Bencher, _ voidptr) ! {
	b.stop_timer()!
	b.stop_timer()!
}

fn timer_reset_work(mut b Bencher, ud voidptr) ! {
	mut st := unsafe { &TestWorkState(ud) }
	st.clk.advance(time.Duration(500))!
	b.reset_timer()!
	st.clk.advance(time.Duration(100))!
}

fn clock_regress_cb(_ voidptr) u64 {
	return 0
}

struct RegressClockState {
mut:
	t u64 = 1000
}

fn regress_now_cb(ud voidptr) u64 {
	mut st := unsafe { &RegressClockState(ud) }
	v := st.t
	if st.t >= 100 {
		st.t -= 100
	}
	return v
}

struct CustomCounterState {
mut:
	val u64
}

fn custom_open_ok(_ counters.CounterKind, _ voidptr) counters.CounterAvailability {
	return .available
}

fn custom_read_ok(_ counters.CounterKind, ud voidptr) counters.CounterReadRaw {
	mut st := unsafe { &CustomCounterState(ud) }
	st.val += 10
	return counters.CounterReadRaw{
		raw_value:       st.val
		time_enabled_ns: st.val * 10
		time_running_ns: st.val * 10
		availability:    .available
	}
}

fn custom_open_unavail(_ counters.CounterKind, _ voidptr) counters.CounterAvailability {
	return .unavailable
}

fn custom_read_unavail(_ counters.CounterKind, _ voidptr) counters.CounterReadRaw {
	return counters.CounterReadRaw{
		availability: .unavailable
	}
}

fn custom_close_noop(_ counters.CounterKind, _ voidptr) {}

fn test_compiled_memory_mode() {
	$if gcboehm ? {
		assert compiled_memory_mode() == .gc_default
	} $else {
		assert compiled_memory_mode() == .gc_none
	}
}

fn test_label_validation_and_formatting() {
	lbl := new_label('bench.case_1') or { panic(err) }
	assert !lbl.is_empty()
	assert lbl.len() == 12
	assert lbl.byte_at(0) or { panic(err) } == u8(`b`)
	assert lbl.equals_str('bench.case_1')
	assert !lbl.equals_str('other')

	mut out := []u8{len: 12}
	n := lbl.format_into(mut out) or { panic(err) }
	assert n == 12
	assert out[0] == u8(`b`) && out[11] == u8(`1`)
	unsafe { out.free() }

	mut small := []u8{len: 4}
	if _ := lbl.format_into(mut small) {
		unsafe { small.free() }
		assert false
	} else {
		assert err.code() == err_buffer_too_small
		errors.destroy_error(err)
	}
	unsafe { small.free() }

	opt := new_optional_label('') or { panic(err) }
	assert opt.is_empty()

	if _ := new_label('') {
		assert false
	} else {
		assert err.code() == err_invalid_config
		errors.destroy_error(err)
	}
	if _ := new_label('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa') {
		assert false
	} else {
		assert err.code() == err_invalid_config
		errors.destroy_error(err)
	}
	if _ := new_label('bad\nlabel') {
		assert false
	} else {
		assert err.code() == err_invalid_config
		errors.destroy_error(err)
	}
	if _ := lbl.byte_at(12) {
		assert false
	} else {
		assert err.code() == err_invalid_config
		errors.destroy_error(err)
	}
}

fn test_environment_capture_synthetic_and_compatibility() {
	wrong_mode := if compiled_memory_mode() == .gc_default {
		realtime.MemoryMode.gc_none
	} else {
		realtime.MemoryMode.gc_default
	}
	if _ := capture_environment(EnvironmentConfig{
		os_label:        'linux'
		toolchain_label: 'v-gcc'
		memory_mode:     wrong_mode
		build_profile:   .debug
		clock_kind:      .manual_virtual
	}) {
		assert false
	} else {
		assert err.code() == err_invalid_environment
		errors.destroy_error(err)
	}

	if _ := synthetic_environment(EnvironmentSpec{
		arch:             .amd64
		logical_cores:    4
		physical_cores:   5
		physical_known:   true
		pointer_bits:     64
		is_little_endian: true
		os_label:         'linux'
		toolchain_label:  'v-gcc'
		memory_mode:      .gc_none
		build_profile:    .release_prod
		clock_kind:       .manual_virtual
	}) {
		assert false
	} else {
		assert err.code() == err_invalid_environment
		errors.destroy_error(err)
	}

	if _ := synthetic_environment(EnvironmentSpec{
		arch:             .amd64
		logical_cores:    4
		cache_line_bytes: 24
		cache_line_known: true
		pointer_bits:     64
		is_little_endian: true
		os_label:         'linux'
		toolchain_label:  'v-gcc'
		memory_mode:      .gc_none
		build_profile:    .release_prod
		clock_kind:       .manual_virtual
	}) {
		assert false
	} else {
		assert err.code() == err_invalid_environment
		errors.destroy_error(err)
	}

	e1 := synthetic_environment(EnvironmentSpec{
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
		pointer_bits:     64
		is_little_endian: true
		os_label:         'linux'
		toolchain_label:  'v-gcc'
		memory_mode:      .gc_none
		build_profile:    .release_prod
		clock_kind:       .manual_virtual
		machine_tag:      'node-a'
	}) or { panic(err) }

	e2 := synthetic_environment(EnvironmentSpec{
		arch:             .amd64
		cpu_feature_bits: cpu.feature_bit(.avx2)
		logical_cores:    16
		physical_cores:   0
		physical_known:   false
		is_uniform:       false
		uniform_known:    false
		cache_line_bytes: 0
		cache_line_known: false
		pointer_bits:     64
		is_little_endian: true
		os_label:         'linux'
		toolchain_label:  'v-gcc'
		memory_mode:      .gc_none
		build_profile:    .release_prod
		clock_kind:       .manual_virtual
		machine_tag:      'node-b'
	}) or { panic(err) }

	rep_strict := check_environment_compatibility(e1, e2, .strict_identical) or { panic(err) }
	assert !rep_strict.compatible
	assert !rep_strict.topology_match
	assert !rep_strict.cache_match
	assert !rep_strict.machine_tag_match

	rep_same := check_environment_compatibility(e1, e2, .same_arch_and_config) or { panic(err) }
	assert rep_same.compatible
	assert !rep_same.topology_match
	assert !rep_same.cache_match

	rep_cross := check_environment_compatibility(e1, e2, .allow_cross_machine) or { panic(err) }
	assert rep_cross.compatible
	assert !rep_cross.machine_tag_match
}

fn test_functional_unit_and_sample_metrics() {
	if _ := new_dimensional_unit(1, 0, false, units.unit_celsius(), 'deg') {
		assert false
	} else {
		assert err.code() == err_invalid_unit
		errors.destroy_error(err)
	}
	if _ := new_byte_functional_unit(1, 0, 'pkt') {
		assert false
	} else {
		assert err.code() == err_invalid_unit
		errors.destroy_error(err)
	}

	u1 := new_byte_functional_unit(2, 64, 'pkt') or { panic(err) }
	u2 := new_byte_functional_unit(4, 128, 'pkt') or { panic(err) }
	u3 := new_functional_unit(2, 'pkt') or { panic(err) }
	assert u1.compatible_with(u2)
	assert !u1.compatible_with(u3)

	s_zero := Sample{
		sample_index:         0
		iters:                10
		raw_elapsed_ns:       0
		effective_elapsed_ns: 0
		ops_per_iter:         2
		bytes_per_iter:       64
		has_bytes:            true
		valid:                true
	}
	assert (s_zero.total_ops() or { panic(err) }) == 20
	assert (s_zero.total_bytes() or { panic(err) }) == 640
	assert (s_zero.ns_per_op() or { panic(err) }) == 0.0
	if _ := s_zero.ops_per_sec() {
		assert false
	} else {
		assert err.code() == err_metric_unavailable
		errors.destroy_error(err)
	}
	if _ := s_zero.throughput_rate() {
		assert false
	} else {
		assert err.code() == err_metric_unavailable
		errors.destroy_error(err)
	}
	if _ := s_zero.allocs_per_op() {
		assert false
	} else {
		assert err.code() == err_metric_unavailable
		errors.destroy_error(err)
	}

	s_ov := Sample{
		sample_index:         0
		iters:                max_u64
		ops_per_iter:         2
		effective_elapsed_ns: 100
		valid:                true
	}
	if _ := s_ov.total_ops() {
		assert false
	} else {
		assert err.code() == err_overflow
		errors.destroy_error(err)
	}

	s_big_ns := Sample{
		sample_index:         0
		iters:                1
		ops_per_iter:         1
		effective_elapsed_ns: u64(max_i64) + 1
		valid:                true
	}
	if _ := s_big_ns.throughput_rate() {
		assert false
	} else {
		assert err.code() == err_overflow
		errors.destroy_error(err)
	}
}

fn test_runner_timer_hooks_overhead_and_calibration() {
	wall := clock.parse('2026-01-01T00:00:00Z') or { panic(err) }
	mut mclk := clock.new_manual_clock(wall, 1000) or { panic(err) }
	clk_src := mclk.monotonic_source() or { panic(err) }
	env := make_manual_env(.manual_virtual)
	unit := new_functional_unit(1, 'op') or { panic(err) }

	// Timer misuse: double start & double stop
	mut st := &TestWorkState{
		clk:     mclk
		has_clk: true
		step_ns: 100
	}
	defer {
		unsafe { free(st) }
	}
	c_start := new_case(CaseConfig{
		name:       'timer.start'
		unit:       unit
		env:        env
		func:       timer_double_start
		hook_scope: .none
	}) or { panic(err) }
	rcfg_base := RunConfig{
		clock:                 clk_src
		warmup_policy:         .disabled
		batch_policy:          .fixed_iters
		iters_per_sample:      1
		sample_count:          2
		max_total_duration_ns: 1_000_000
		overhead_policy:       .disabled
		summary_config:        default_summary_cfg()
		quality_policy:        .disabled
		counter_policy:        .disabled
		alloc_policy:          .disabled
	}
	if mut r := run(c_start, rcfg_base) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_timer_misuse
		errors.destroy_error(err)
	}

	c_stop := new_case(CaseConfig{
		name:       'timer.stop'
		unit:       unit
		env:        env
		func:       timer_double_stop
		hook_scope: .none
	}) or { panic(err) }
	if mut r := run(c_stop, rcfg_base) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_timer_misuse
		errors.destroy_error(err)
	}

	// Timer reset
	c_reset := new_case(CaseConfig{
		name:       'timer.reset'
		unit:       unit
		env:        env
		func:       timer_reset_work
		hook_scope: .none
		user_data:  voidptr(st)
	}) or { panic(err) }
	mut rep_reset := run(c_reset, rcfg_base) or { panic(err) }
	assert (rep_reset.sample_at(0) or { panic(err) }).effective_elapsed_ns == 100
	rep_reset.destroy()

	// Stalled clock target_sample_ns termination
	mut st_stalled := &TestWorkState{
		clk:     mclk
		has_clk: true
		step_ns: 0
	}
	defer {
		unsafe { free(st_stalled) }
	}
	c_stalled := new_case(CaseConfig{
		name:       'cal.stalled'
		unit:       unit
		env:        env
		func:       bench_work_basic
		hook_scope: .none
		user_data:  voidptr(st_stalled)
	}) or { panic(err) }
	mut rep_stalled := run(c_stalled, RunConfig{
		clock:                 clk_src
		warmup_policy:         .disabled
		batch_policy:          .target_sample_ns
		target_sample_ns:      10_000
		min_iters_per_sample:  1
		max_iters_per_sample:  8
		sample_count:          3
		max_total_duration_ns: 1_000_000
		overhead_policy:       .subtract_clamped
		overhead_samples:      3
		summary_config:        default_summary_cfg()
		quality_policy:        .disabled
		counter_policy:        .disabled
		alloc_policy:          .disabled
	}) or { panic(err) }
	assert rep_stalled.calibrated_iters_per_sample == 8
	assert (rep_stalled.sample_at(0) or { panic(err) }).effective_elapsed_ns == 0
	rep_stalled.destroy()

	// HookScope .per_sample + teardown on workload error
	mut st_hooks := &TestWorkState{
		clk:          mclk
		has_clk:      true
		step_ns:      50
		fail_on_call: 2
	}
	defer {
		unsafe { free(st_hooks) }
	}
	c_hooks := new_case(CaseConfig{
		name:       'hooks.per_sample'
		unit:       unit
		env:        env
		func:       bench_work_basic
		setup:      hook_setup_ok
		teardown:   hook_teardown_ok
		hook_scope: .per_sample
		user_data:  voidptr(st_hooks)
	}) or { panic(err) }
	if mut r := run(c_hooks, rcfg_base) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_workload_failed
		errors.destroy_error(err)
	}
	assert st_hooks.setup_calls == 2
	assert st_hooks.teardown_calls == 2

	// Budget exceeded
	mut st_budget := &TestWorkState{
		clk:     mclk
		has_clk: true
		step_ns: 600
	}
	defer {
		unsafe { free(st_budget) }
	}
	c_budget := new_case(CaseConfig{
		name:       'budget.exceeded'
		unit:       unit
		env:        env
		func:       bench_work_basic
		hook_scope: .none
		user_data:  voidptr(st_budget)
	}) or { panic(err) }
	if mut r := run(c_budget, RunConfig{
		clock:                 clk_src
		warmup_policy:         .disabled
		batch_policy:          .fixed_iters
		iters_per_sample:      1
		sample_count:          3
		max_total_duration_ns: 1000
		overhead_policy:       .disabled
		summary_config:        default_summary_cfg()
		quality_policy:        .disabled
		counter_policy:        .disabled
		alloc_policy:          .disabled
	}) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_budget_exceeded
		errors.destroy_error(err)
	}

	// Clock regression
	mut reg_st := &RegressClockState{}
	defer {
		unsafe { free(reg_st) }
	}
	reg_clk := context.new_monotonic_source(regress_now_cb, voidptr(reg_st), 99) or { panic(err) }
	c_reg := new_case(CaseConfig{
		name:       'clock.regress'
		unit:       unit
		env:        env
		func:       bench_work_basic
		hook_scope: .none
		user_data:  voidptr(st_stalled)
	}) or { panic(err) }
	if mut r := run(c_reg, RunConfig{
		clock:                 reg_clk
		warmup_policy:         .disabled
		batch_policy:          .fixed_iters
		iters_per_sample:      1
		sample_count:          2
		max_total_duration_ns: 10_000
		overhead_policy:       .disabled
		summary_config:        default_summary_cfg()
		quality_policy:        .disabled
		counter_policy:        .disabled
		alloc_policy:          .disabled
	}) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_clock_regression
		errors.destroy_error(err)
	}
	mclk.destroy()
}

fn test_counters_alloc_quality_and_compare_gates() {
	wall := clock.parse('2026-01-01T00:00:00Z') or { panic(err) }
	mut mclk := clock.new_manual_clock(wall, 1000) or { panic(err) }
	clk_src := mclk.monotonic_source() or { panic(err) }
	env := make_manual_env(.manual_virtual)
	unit := new_byte_functional_unit(1, 32, 'pkt') or { panic(err) }

	mut cs_st := &CustomCounterState{}
	defer {
		unsafe { free(cs_st) }
	}
	mut specs_ok := []counters.CounterSpec{len: 1, cap: 1, init: counters.CounterSpec{
		kind:        .cpu_cycles
		bit_width:   64
		wrap_policy: .reject_backward
	}}
	mut cs := counters.open(counters.CounterSetConfig{
		backend:      .custom_provider
		open_policy:  .require_all
		specs:        specs_ok
		custom_open:  custom_open_ok
		custom_read:  custom_read_ok
		custom_close: custom_close_noop
		user_data:    voidptr(cs_st)
	}) or { panic(err) }
	unsafe { specs_ok.free() }

	mut tr := counters.new_alloc_tracker() or { panic(err) }
	mut st_base := &TestWorkState{
		clk:           mclk
		has_clk:       true
		step_ns:       200
		alloc_tracker: &tr
		alloc_bytes:   64
		digest_base:   0x1234
		score_val:     1.0
		pass_quality:  true
	}
	defer {
		unsafe { free(st_base) }
	}
	c_base := new_case(CaseConfig{
		name:          'cmp.base'
		unit:          unit
		env:           env
		func:          bench_work_basic
		quality_check: quality_override_ok
		hook_scope:    .none
		user_data:     voidptr(st_base)
	}) or { panic(err) }

	mut rep_base := run(c_base, RunConfig{
		clock:                 clk_src
		warmup_policy:         .fixed_iters
		warmup_iters:          1
		batch_policy:          .fixed_iters
		iters_per_sample:      4
		sample_count:          6
		max_total_duration_ns: 1_000_000_000
		overhead_policy:       .measure_only
		overhead_samples:      3
		summary_config:        default_summary_cfg()
		quality_policy:        .require_pass
		counter_policy:        .attach_required
		counter_set:           &cs
		alloc_policy:          .attach_tracker
		alloc_tracker:         &tr
	}) or { panic(err) }

	assert rep_base.has_counters
	assert (rep_base.counter_delta_at(0) or { panic(err) }).at(0) or { panic(err) }.raw_delta == 10
	assert rep_base.alloc_bytes_per_op_summary.p50 == 64.0
	assert rep_base.quality.output_digest == 0xdeadbeef

	// copy_metric_into error atomicity
	mut dst_small := [1.0, 2.0]
	defer {
		unsafe { dst_small.free() }
	}
	if _ := rep_base.copy_metric_into(.ns_per_op, mut dst_small) {
		assert false
	} else {
		assert err.code() == err_buffer_too_small
		errors.destroy_error(err)
	}
	assert dst_small[0] == 1.0 && dst_small[1] == 2.0

	mut dst_alloc := []f64{len: rep_base.sample_count()}
	defer {
		unsafe { dst_alloc.free() }
	}
	n_copied := rep_base.copy_metric_into(.alloc_bytes_per_op, mut dst_alloc) or { panic(err) }
	assert n_copied == 6
	assert dst_alloc[0] == 64.0

	// attach_required fails when counter is unavailable
	mut specs_unavail := []counters.CounterSpec{len: 1, cap: 1, init: counters.CounterSpec{
		kind:        .cpu_cycles
		bit_width:   64
		wrap_policy: .reject_backward
	}}
	mut cs_unavail := counters.open(counters.CounterSetConfig{
		backend:      .custom_provider
		open_policy:  .best_effort_explicit
		specs:        specs_unavail
		custom_open:  custom_open_unavail
		custom_read:  custom_read_unavail
		custom_close: custom_close_noop
	}) or { panic(err) }
	unsafe { specs_unavail.free() }
	if mut r := run(c_base, RunConfig{
		clock:                 clk_src
		warmup_policy:         .disabled
		batch_policy:          .fixed_iters
		iters_per_sample:      1
		sample_count:          2
		max_total_duration_ns: 1_000_000
		overhead_policy:       .disabled
		summary_config:        default_summary_cfg()
		quality_policy:        .require_pass
		counter_policy:        .attach_required
		counter_set:           &cs_unavail
		alloc_policy:          .disabled
	}) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_metric_unavailable
		errors.destroy_error(err)
	}
	cs_unavail.destroy()

	// Candidate with different overhead policy -> protocol mismatch
	mut st_cand := &TestWorkState{
		clk:          mclk
		has_clk:      true
		step_ns:      100
		digest_base:  0x1234
		score_val:    1.0
		pass_quality: true
	}
	defer {
		unsafe { free(st_cand) }
	}
	c_cand := new_case(CaseConfig{
		name:       'cmp.cand'
		unit:       unit
		env:        env
		func:       bench_work_basic
		hook_scope: .none
		user_data:  voidptr(st_cand)
	}) or { panic(err) }
	mut rep_cand := run(c_cand, RunConfig{
		clock:                 clk_src
		warmup_policy:         .disabled
		batch_policy:          .fixed_iters
		iters_per_sample:      4
		sample_count:          6
		max_total_duration_ns: 1_000_000_000
		overhead_policy:       .disabled
		summary_config:        default_summary_cfg()
		quality_policy:        .require_pass
		counter_policy:        .disabled
		alloc_policy:          .disabled
	}) or { panic(err) }

	cmp_proto_cfg := BenchCompareConfig{
		metric:          .ns_per_op
		analysis:        default_compare_analysis_cfg(.lower_is_better)
		env_policy:      .strict_identical
		quality_policy:  .require_both_passed
		mismatch_policy: .fail_error
	}
	if _ := compare(&rep_base, &rep_cand, cmp_proto_cfg) {
		assert false
	} else {
		assert err.code() == err_protocol_mismatch
		errors.destroy_error(err)
	}

	cmp_inc := compare(&rep_base, &rep_cand, BenchCompareConfig{
		metric:          .ns_per_op
		analysis:        default_compare_analysis_cfg(.lower_is_better)
		env_policy:      .strict_identical
		quality_policy:  .require_both_passed
		mismatch_policy: .mark_inconclusive
	}) or { panic(err) }
	assert cmp_inc.verdict == .inconclusive
	assert cmp_inc.gate_reason == .protocol_mismatch

	// Direction mismatch rejected
	if _ := compare(&rep_base, &rep_cand, BenchCompareConfig{
		metric:          .ops_per_sec
		analysis:        default_compare_analysis_cfg(.lower_is_better)
		env_policy:      .allow_cross_machine
		quality_policy:  .require_both_passed
		mismatch_policy: .fail_error
	}) {
		assert false
	} else {
		assert err.code() == err_invalid_config
		errors.destroy_error(err)
	}

	// Cross-machine allows differing overhead policy and compares bytes_per_sec
	cmp_bps := compare(&rep_base, &rep_cand, BenchCompareConfig{
		metric:          .bytes_per_sec
		analysis:        default_compare_analysis_cfg(.higher_is_better)
		env_policy:      .allow_cross_machine
		quality_policy:  .require_both_passed
		mismatch_policy: .fail_error
	}) or { panic(err) }
	assert cmp_bps.verdict == .improved
	assert cmp_bps.gate_reason == .none

	// Destroyed RunReport fails with err_uninitialized
	mut rep_dead := &RunReport{}
	rep_dead.destroy()
	if _ := rep_dead.sample_at(0) {
		assert false
	} else {
		assert err.code() == err_uninitialized
		errors.destroy_error(err)
	}
	unsafe { free(rep_dead) }
	rep_cand.destroy()
	rep_base.destroy()
	cs.destroy()
	mclk.destroy()
}

struct RegressionMidRunState {
mut:
	calls int
	now   u64 = 100
}

fn mid_run_regress_now(ud voidptr) u64 {
	mut st := unsafe { &RegressionMidRunState(ud) }
	return st.now
}

fn work_digest_only(mut b Bencher, ud voidptr) ! {
	mut st := unsafe { &TestWorkState(ud) }
	st.call_count++
	if st.has_clk && st.step_ns != 0 {
		st.clk.advance(time.Duration(st.step_ns))!
	}
	b.set_output_digest(st.digest_base)
}

fn work_mixed_quality_fail_first(mut b Bencher, ud voidptr) ! {
	mut st := unsafe { &TestWorkState(ud) }
	st.call_count++
	if st.has_clk && st.step_ns != 0 {
		st.clk.advance(time.Duration(st.step_ns))!
	}
	b.set_output_digest(st.digest_base)
	if st.call_count == 1 {
		b.set_quality_passed(false)
	}
}

fn work_reset_timer_regress(mut b Bencher, ud voidptr) ! {
	mut st := unsafe { &RegressionMidRunState(ud) }
	st.calls++
	st.now = 500
	b.stop_timer()!
	b.start_timer()!
	// Jump backward to 300, which is still above run_start_ns (100), during reset_timer().
	st.now = 300
	b.reset_timer()!
}

fn work_between_samples_regress(mut b Bencher, ud voidptr) ! {
	mut st := unsafe { &RegressionMidRunState(ud) }
	st.calls++
	if st.calls == 1 {
		st.now = 500
	} else if st.calls == 2 {
		// Jump backward to 300 (> run_start_ns = 100) before next sample batch.
		st.now = 300
	}
	b.keep_u64(u64(st.calls))
}

fn test_compare_series_rejects_invalid_protocol_and_empty_samples() {
	protocol := RunProtocol{
		warmup_policy:   .disabled
		batch_policy:    .fixed_iters
		overhead_policy: .disabled
		quality_policy:  .disabled
		counter_policy:  .disabled
		alloc_policy:    .disabled
	}
	values := [100.0, 100.0, 100.0, 100.0, 100.0]
	defer {
		unsafe { values.free() }
	}
	series := CompareSeries{
		name:      new_label('direct') or { panic(err) }
		env:       make_manual_env(.manual_virtual)
		unit:      new_functional_unit(1, 'op') or { panic(err) }
		protocol:  protocol
		values:    values
		available: true
		valid:     true
	}
	cfg := BenchCompareConfig{
		metric:          .ns_per_op
		analysis:        default_compare_analysis_cfg(.lower_is_better)
		env_policy:      .strict_identical
		quality_policy:  .unchecked_acknowledged
		mismatch_policy: .mark_inconclusive
	}
	invalid_overhead := CompareSeries{
		...series
		protocol: RunProtocol{
			...protocol
			overhead_policy: .unset
		}
	}
	if _ := compare_series(invalid_overhead, invalid_overhead, cfg) {
		assert false
	} else {
		assert err.code() == err_invalid_config
		assert errors.category_of(err) == .invalid_input
		errors.destroy_error(err)
	}
	mut invalid_warmup := int(257)
	empty := CompareSeries{
		...series
		values: []f64{}
	}
	bad_warmup := CompareSeries{
		...series
		protocol: RunProtocol{
			...protocol
			warmup_policy: unsafe { WarmupPolicy(invalid_warmup) }
		}
	}
	for candidate in [bad_warmup, empty]! {
		if _ := compare_series(series, candidate, cfg) {
			assert false
		} else {
			assert err.code() == err_invalid_config
			assert errors.category_of(err) == .invalid_input
			errors.destroy_error(err)
		}
	}
}

fn test_compare_series_rejects_invalid_analysis_config_even_on_gate_mismatch() {
	protocol := RunProtocol{
		warmup_policy:   .disabled
		batch_policy:    .fixed_iters
		overhead_policy: .disabled
		quality_policy:  .disabled
		counter_policy:  .disabled
		alloc_policy:    .disabled
	}
	values := [100.0, 100.0, 100.0, 100.0, 100.0]
	defer {
		unsafe { values.free() }
	}
	env_a := make_manual_env(.manual_virtual)
	env_b := capture_environment(EnvironmentConfig{
		os_label:        'linux'
		toolchain_label: 'v-gcc'
		memory_mode:     compiled_memory_mode()
		build_profile:   .release_prod
		clock_kind:      .manual_virtual
		machine_tag:     'other-host'
	}) or { panic(err) }
	unit := new_functional_unit(1, 'op') or { panic(err) }
	s_a := CompareSeries{
		name:      new_label('a') or { panic(err) }
		env:       env_a
		unit:      unit
		protocol:  protocol
		values:    values
		available: true
		valid:     true
	}
	s_b := CompareSeries{
		name:      new_label('b') or { panic(err) }
		env:       env_b
		unit:      unit
		protocol:  protocol
		values:    values
		available: true
		valid:     true
	}

	// Unset analysis fields must fail closed even when env_compat fails under .mark_inconclusive.
	bad_unset := BenchCompareConfig{
		metric:          .ns_per_op
		analysis:        analysis.CompareConfig{
			direction: .lower_is_better
		}
		env_policy:      .strict_identical
		quality_policy:  .unchecked_acknowledged
		mismatch_policy: .mark_inconclusive
	}
	if _ := compare_series(s_a, s_b, bad_unset) {
		assert false
	} else {
		assert err.code() == analysis.err_invalid_config
		errors.destroy_error(err)
	}

	// Invalid alpha must fail closed with analysis.err_invalid_confidence even on gate mismatch.
	bad_alpha := BenchCompareConfig{
		metric:          .ns_per_op
		analysis:        analysis.CompareConfig{
			...default_compare_analysis_cfg(.lower_is_better)
			alpha: 0.9
		}
		env_policy:      .strict_identical
		quality_policy:  .unchecked_acknowledged
		mismatch_policy: .mark_inconclusive
	}
	if _ := compare_series(s_a, s_b, bad_alpha) {
		assert false
	} else {
		assert err.code() == analysis.err_invalid_confidence
		errors.destroy_error(err)
	}

	// Same fail-closed enforcement through bench.compare() on live RunReports.
	wall := clock.parse('2026-01-01T00:00:00Z') or { panic(err) }
	mut mclk := clock.new_manual_clock(wall, 1000) or { panic(err) }
	defer {
		mclk.destroy()
	}
	clk_src := mclk.monotonic_source() or { panic(err) }
	mut st_a := &TestWorkState{
		clk:     mclk
		has_clk: true
		step_ns: 100
	}
	defer {
		unsafe { free(st_a) }
	}
	ca := new_case(CaseConfig{
		name:       'cmp.live.a'
		unit:       unit
		env:        env_a
		func:       bench_work_basic
		hook_scope: .none
		user_data:  voidptr(st_a)
	}) or { panic(err) }
	cb := new_case(CaseConfig{
		name:       'cmp.live.b'
		unit:       unit
		env:        env_b
		func:       bench_work_basic
		hook_scope: .none
		user_data:  voidptr(st_a)
	}) or { panic(err) }
	rcfg := RunConfig{
		clock:                 clk_src
		warmup_policy:         .disabled
		batch_policy:          .fixed_iters
		iters_per_sample:      1
		sample_count:          5
		max_total_duration_ns: 1_000_000
		overhead_policy:       .disabled
		summary_config:        default_summary_cfg()
		quality_policy:        .disabled
		counter_policy:        .disabled
		alloc_policy:          .disabled
	}
	mut ra := run(ca, rcfg) or { panic(err) }
	defer {
		ra.destroy()
	}
	mut rb := run(cb, rcfg) or { panic(err) }
	defer {
		rb.destroy()
	}
	if _ := compare(&ra, &rb, bad_unset) {
		assert false
	} else {
		assert err.code() == analysis.err_invalid_config
		errors.destroy_error(err)
	}
	if _ := compare(&ra, &rb, bad_alpha) {
		assert false
	} else {
		assert err.code() == analysis.err_invalid_confidence
		errors.destroy_error(err)
	}
}

fn test_digest_only_and_mixed_quality_gates() {
	wall := clock.parse('2026-01-01T00:00:00Z') or { panic(err) }
	mut mclk := clock.new_manual_clock(wall, 1000) or { panic(err) }
	clk_src := mclk.monotonic_source() or { panic(err) }
	env := make_manual_env(.manual_virtual)
	unit := new_functional_unit(1, 'op') or { panic(err) }

	mut st_a := &TestWorkState{
		clk:         mclk
		has_clk:     true
		step_ns:     100
		digest_base: 0xfeedface
	}
	mut st_b := &TestWorkState{
		clk:         mclk
		has_clk:     true
		step_ns:     80
		digest_base: 0xfeedface
	}
	defer {
		unsafe { free(st_a) }
		unsafe { free(st_b) }
	}
	c_a := new_case(CaseConfig{
		name:       'digest.only.a'
		unit:       unit
		env:        env
		func:       work_digest_only
		hook_scope: .none
		user_data:  voidptr(st_a)
	}) or { panic(err) }
	c_b := new_case(CaseConfig{
		name:       'digest.only.b'
		unit:       unit
		env:        env
		func:       work_digest_only
		hook_scope: .none
		user_data:  voidptr(st_b)
	}) or { panic(err) }

	rcfg := RunConfig{
		clock:                 clk_src
		warmup_policy:         .disabled
		batch_policy:          .fixed_iters
		iters_per_sample:      1
		sample_count:          5
		max_total_duration_ns: 1_000_000
		overhead_policy:       .disabled
		summary_config:        default_summary_cfg()
		quality_policy:        .record_only
		counter_policy:        .disabled
		alloc_policy:          .disabled
	}

	mut rep_a := run(c_a, rcfg) or { panic(err) }
	mut rep_b := run(c_b, rcfg) or { panic(err) }
	assert !rep_a.quality.checked
	assert !rep_a.quality.passed
	assert rep_a.quality.has_digest
	assert rep_a.quality.output_digest == 0xfeedface

	cmp_ok := compare(&rep_a, &rep_b, BenchCompareConfig{
		metric:          .ns_per_op
		analysis:        default_compare_analysis_cfg(.lower_is_better)
		env_policy:      .strict_identical
		quality_policy:  .require_digest_match
		mismatch_policy: .fail_error
	}) or { panic(err) }
	assert cmp_ok.quality_equivalent
	assert cmp_ok.gate_reason == .none

	// Mixed quality: sample 0 explicitly fails quality, sample 1 leaves quality unchecked.
	mut st_mix := &TestWorkState{
		clk:         mclk
		has_clk:     true
		step_ns:     80
		digest_base: 0xfeedface
	}
	defer {
		unsafe { free(st_mix) }
	}
	c_mix := new_case(CaseConfig{
		name:       'digest.mixed.fail'
		unit:       unit
		env:        env
		func:       work_mixed_quality_fail_first
		hook_scope: .none
		user_data:  voidptr(st_mix)
	}) or { panic(err) }
	mut rep_mix := run(c_mix, rcfg) or { panic(err) }
	assert rep_mix.quality.checked
	assert !rep_mix.quality.passed
	assert rep_mix.quality.has_digest

	if _ := compare(&rep_a, &rep_mix, BenchCompareConfig{
		metric:          .ns_per_op
		analysis:        default_compare_analysis_cfg(.lower_is_better)
		env_policy:      .strict_identical
		quality_policy:  .require_digest_match
		mismatch_policy: .fail_error
	}) {
		assert false
	} else {
		assert err.code() == err_quality_mismatch
		errors.destroy_error(err)
	}

	rep_mix.destroy()
	rep_b.destroy()
	rep_a.destroy()
	mclk.destroy()
}

fn test_clock_regression_above_run_start_fails_closed() {
	env := make_manual_env(.manual_virtual)
	unit := new_functional_unit(1, 'op') or { panic(err) }

	// Backward jump inside reset_timer() that stays above run_start_ns (100).
	mut st1 := &RegressionMidRunState{}
	defer {
		unsafe { free(st1) }
	}
	clk1 := context.new_monotonic_source(mid_run_regress_now, voidptr(st1), 98) or { panic(err) }
	c1 := new_case(CaseConfig{
		name:       'clock.regress.reset'
		unit:       unit
		env:        env
		func:       work_reset_timer_regress
		hook_scope: .none
		user_data:  voidptr(st1)
	}) or { panic(err) }
	if mut r := run(c1, RunConfig{
		clock:                 clk1
		warmup_policy:         .disabled
		batch_policy:          .fixed_iters
		iters_per_sample:      1
		sample_count:          2
		max_total_duration_ns: 10_000
		overhead_policy:       .disabled
		summary_config:        default_summary_cfg()
		quality_policy:        .disabled
		counter_policy:        .disabled
		alloc_policy:          .disabled
	}) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_clock_regression
		errors.destroy_error(err)
	}

	// Backward jump between samples that stays above run_start_ns (100).
	mut st2 := &RegressionMidRunState{}
	defer {
		unsafe { free(st2) }
	}
	clk2 := context.new_monotonic_source(mid_run_regress_now, voidptr(st2), 97) or { panic(err) }
	c2 := new_case(CaseConfig{
		name:       'clock.regress.between'
		unit:       unit
		env:        env
		func:       work_between_samples_regress
		hook_scope: .none
		user_data:  voidptr(st2)
	}) or { panic(err) }
	if mut r := run(c2, RunConfig{
		clock:                 clk2
		warmup_policy:         .disabled
		batch_policy:          .fixed_iters
		iters_per_sample:      1
		sample_count:          3
		max_total_duration_ns: 10_000
		overhead_policy:       .disabled
		summary_config:        default_summary_cfg()
		quality_policy:        .disabled
		counter_policy:        .disabled
		alloc_policy:          .disabled
	}) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_clock_regression
		errors.destroy_error(err)
	}
}

struct OverheadClampClock {
mut:
	now  u64 = 1000
	step u64 = 100
}

fn overhead_clamp_now(ud voidptr) u64 {
	mut st := unsafe { &OverheadClampClock(ud) }
	v := st.now
	st.now += st.step
	return v
}

fn work_zero_advance(mut b Bencher, _ voidptr) ! {
	b.keep_u64(b.iters())
}

fn test_fixed_duration_warmup_and_overhead_clamp_to_zero() {
	wall := clock.parse('2026-01-01T00:00:00Z') or { panic(err) }
	mut mclk := clock.new_manual_clock(wall, 1000) or { panic(err) }
	clk_src := mclk.monotonic_source() or { panic(err) }
	env := make_manual_env(.manual_virtual)
	unit := new_functional_unit(1, 'op') or { panic(err) }

	// 1. WarmupPolicy.fixed_duration_ns stops once duration reached (< warmup_max_iters).
	mut st_dur := &TestWorkState{
		clk:     mclk
		has_clk: true
		step_ns: 100
	}
	defer {
		unsafe { free(st_dur) }
	}
	c_dur := new_case(CaseConfig{
		name:       'warmup.fixed.dur'
		unit:       unit
		env:        env
		func:       bench_work_basic
		hook_scope: .none
		user_data:  voidptr(st_dur)
	}) or { panic(err) }
	mut rep_dur := run(c_dur, RunConfig{
		clock:                 clk_src
		warmup_policy:         .fixed_duration_ns
		warmup_duration_ns:    300
		warmup_max_iters:      50
		batch_policy:          .fixed_iters
		iters_per_sample:      2
		sample_count:          2
		max_total_duration_ns: 1_000_000
		overhead_policy:       .disabled
		summary_config:        default_summary_cfg()
		quality_policy:        .disabled
		counter_policy:        .disabled
		alloc_policy:          .disabled
	}) or { panic(err) }
	assert rep_dur.warmup_iters_executed >= 3 && rep_dur.warmup_iters_executed < 50
	rep_dur.destroy()

	// 2. WarmupPolicy.fixed_duration_ns terminates at warmup_max_iters on stalled clock.
	mut st_stall := &TestWorkState{
		clk:     mclk
		has_clk: false
	}
	defer {
		unsafe { free(st_stall) }
	}
	c_stall := new_case(CaseConfig{
		name:       'warmup.stall.cap'
		unit:       unit
		env:        env
		func:       work_zero_advance
		hook_scope: .none
		user_data:  voidptr(st_stall)
	}) or { panic(err) }
	mut rep_stall := run(c_stall, RunConfig{
		clock:                 clk_src
		warmup_policy:         .fixed_duration_ns
		warmup_duration_ns:    10_000
		warmup_max_iters:      7
		batch_policy:          .fixed_iters
		iters_per_sample:      1
		sample_count:          2
		max_total_duration_ns: 1_000_000
		overhead_policy:       .disabled
		summary_config:        default_summary_cfg()
		quality_policy:        .disabled
		counter_policy:        .disabled
		alloc_policy:          .disabled
	}) or { panic(err) }
	assert rep_stall.warmup_iters_executed == 7
	rep_stall.destroy()

	// 3. OverheadPolicy.subtract_clamped clamps effective_elapsed_ns to 0 when overhead >= raw.
	mut oc := &OverheadClampClock{
		now:  1000
		step: 100
	}
	defer {
		unsafe { free(oc) }
	}
	clk_oc := context.new_monotonic_source(overhead_clamp_now, voidptr(oc), 96) or { panic(err) }
	mut rep_oc := run(c_stall, RunConfig{
		clock:                 clk_oc
		warmup_policy:         .disabled
		batch_policy:          .fixed_iters
		iters_per_sample:      2
		sample_count:          3
		max_total_duration_ns: 1_000_000
		overhead_policy:       .subtract_clamped
		overhead_samples:      3
		summary_config:        default_summary_cfg()
		quality_policy:        .disabled
		counter_policy:        .disabled
		alloc_policy:          .disabled
	}) or { panic(err) }
	assert rep_oc.has_overhead && rep_oc.overhead_per_sample_ns == 100
	s0 := rep_oc.sample_at(0) or { panic(err) }
	assert s0.raw_elapsed_ns == 100
	assert s0.effective_elapsed_ns == 0
	assert (s0.ns_per_op() or { panic(err) }) == 0.0
	if _ := s0.ops_per_sec() {
		assert false
	} else {
		assert err.code() == err_metric_unavailable
		errors.destroy_error(err)
	}
	rep_oc.destroy()
	mclk.destroy()
}

struct PairedOrderLog {
mut:
	clk           clock.ManualClock
	alloc_tracker &counters.AllocTracker = unsafe { nil }
	counter_state &CustomCounterState    = unsafe { nil }
	base_step_ns  i64
	cand_step_ns  i64
	base_alloc    u64
	cand_alloc    u64
	base_ticks    u64
	cand_ticks    u64
	events        []int
	base_calls    int
	cand_calls    int
	base_setups   int
	base_teardown int
	cand_setups   int
	cand_teardown int
	fail_cand_set bool
	fail_cand_at  int
	pass_cand_q   bool = true
}

fn paired_work_base(mut b Bencher, ud voidptr) ! {
	mut st := unsafe { &PairedOrderLog(ud) }
	st.base_calls++
	if st.events.len < st.events.cap {
		st.events << 0
	}
	mut acc := u64(0)
	for i := u64(0); i < b.iters(); i++ {
		acc += black_box_u64(i + 1)
		st.clk.advance(time.Duration(st.base_step_ns))!
		if st.counter_state != unsafe { nil } && st.base_ticks > 0 {
			st.counter_state.val += st.base_ticks
		}
		if st.alloc_tracker != unsafe { nil } && st.base_alloc > 0 {
			st.alloc_tracker.record_alloc(st.base_alloc)!
			st.alloc_tracker.record_free(st.base_alloc)!
		}
	}
	b.keep_u64(acc)
	b.set_output_digest(0x1111)
	b.set_quality_score(1.0)!
	b.set_quality_passed(true)
}

fn paired_work_cand(mut b Bencher, ud voidptr) ! {
	mut st := unsafe { &PairedOrderLog(ud) }
	st.cand_calls++
	if st.fail_cand_at > 0 && st.cand_calls == st.fail_cand_at {
		return errors.new_literal(99010, .conflict, 'synthetic candidate failure')
	}
	if st.events.len < st.events.cap {
		st.events << 1
	}
	mut acc := u64(0)
	for i := u64(0); i < b.iters(); i++ {
		acc += black_box_u64(i + 2)
		st.clk.advance(time.Duration(st.cand_step_ns))!
		if st.counter_state != unsafe { nil } && st.cand_ticks > 0 {
			st.counter_state.val += st.cand_ticks
		}
		if st.alloc_tracker != unsafe { nil } && st.cand_alloc > 0 {
			st.alloc_tracker.record_alloc(st.cand_alloc)!
			st.alloc_tracker.record_free(st.cand_alloc)!
		}
	}
	b.keep_u64(acc)
	b.set_output_digest(0x1111)
	b.set_quality_score(1.0)!
	b.set_quality_passed(st.pass_cand_q)
}

fn custom_read_passive(_ counters.CounterKind, ud voidptr) counters.CounterReadRaw {
	mut st := unsafe { &CustomCounterState(ud) }
	t := st.val * 10 + 1000
	return counters.CounterReadRaw{
		raw_value:       st.val
		time_enabled_ns: t
		time_running_ns: t
		availability:    .available
	}
}

fn paired_setup_base(ud voidptr) ! {
	mut st := unsafe { &PairedOrderLog(ud) }
	st.base_setups++
}

fn paired_teardown_base(ud voidptr) {
	mut st := unsafe { &PairedOrderLog(ud) }
	st.base_teardown++
}

fn paired_setup_cand(ud voidptr) ! {
	mut st := unsafe { &PairedOrderLog(ud) }
	st.cand_setups++
	if st.fail_cand_set {
		return errors.new_literal(99011, .conflict, 'candidate setup failure')
	}
}

fn paired_teardown_cand(ud voidptr) {
	mut st := unsafe { &PairedOrderLog(ud) }
	st.cand_teardown++
}

fn test_run_paired_balanced_warmup_counters_alloc_and_destroy() {
	wall := clock.parse('2026-01-01T00:00:00Z') or { panic(err) }
	mut mclk := clock.new_manual_clock(wall, 1000) or { panic(err) }
	defer {
		mclk.destroy()
	}
	clk_src := mclk.monotonic_source() or { panic(err) }
	env := make_manual_env(.manual_virtual)
	unit := new_byte_functional_unit(1, 32, 'op') or { panic(err) }

	mut cs_st := &CustomCounterState{}
	defer {
		unsafe { free(cs_st) }
	}
	mut specs := []counters.CounterSpec{len: 1, cap: 1, init: counters.CounterSpec{
		kind:        .cpu_cycles
		bit_width:   64
		wrap_policy: .reject_backward
	}}
	mut cs := counters.open(counters.CounterSetConfig{
		backend:      .custom_provider
		open_policy:  .require_all
		specs:        specs
		custom_open:  custom_open_ok
		custom_read:  custom_read_passive
		custom_close: custom_close_noop
		user_data:    voidptr(cs_st)
	}) or { panic(err) }
	unsafe { specs.free() }
	defer {
		cs.destroy()
	}

	mut tr := counters.new_alloc_tracker() or { panic(err) }
	mut st := &PairedOrderLog{
		clk:           mclk
		alloc_tracker: &tr
		counter_state: cs_st
		base_step_ns:  200
		cand_step_ns:  100
		base_alloc:    64
		cand_alloc:    32
		base_ticks:    7
		cand_ticks:    3
		events:        []int{cap: 128}
	}
	defer {
		unsafe {
			st.events.free()
			free(st)
		}
	}

	c_base := new_case(CaseConfig{
		name:       'variant.baseline'
		unit:       unit
		env:        env
		func:       paired_work_base
		hook_scope: .none
		user_data:  voidptr(st)
	}) or { panic(err) }
	c_cand := new_case(CaseConfig{
		name:       'variant.candidate'
		unit:       unit
		env:        env
		func:       paired_work_cand
		hook_scope: .none
		user_data:  voidptr(st)
	}) or { panic(err) }

	seed := check.new_seed(42, 7, .xoshiro256ss_v1) or { panic(err) }
	pcfg := PairedRunConfig{
		corpus_id:    'corpus.small-64k'
		seed:         seed
		order_policy: .balanced_randomized
		warmup_scope: .per_block
		env_policy:   .strict_identical
		run_config:   RunConfig{
			clock:                 clk_src
			warmup_policy:         .fixed_iters
			warmup_iters:          2
			batch_policy:          .target_sample_ns
			target_sample_ns:      800
			min_iters_per_sample:  1
			max_iters_per_sample:  16
			sample_count:          8
			max_total_duration_ns: 1_000_000_000
			overhead_policy:       .measure_only
			overhead_samples:      3
			summary_config:        default_summary_cfg()
			quality_policy:        .require_pass
			counter_policy:        .attach_required
			counter_set:           &cs
			alloc_policy:          .attach_tracker
			alloc_tracker:         &tr
		}
	}

	mut rep1 := run_paired(c_base, c_cand, pcfg) or { panic(err) }
	assert rep1.is_valid()
	assert rep1.block_count() == 8
	assert rep1.ab_block_count == 4
	assert rep1.ba_block_count == 4
	assert rep1.corpus_id.equals_str('corpus.small-64k')
	assert rep1.baseline_name.equals_str('variant.baseline')
	assert rep1.candidate_name.equals_str('variant.candidate')
	assert rep1.baseline_warmup_iters_executed == 16
	assert rep1.candidate_warmup_iters_executed == 16
	assert rep1.baseline_calibrated_iters == 4
	assert rep1.candidate_calibrated_iters == 8
	assert rep1.baseline_ns_per_op_summary.p50 == 200.0
	assert rep1.candidate_ns_per_op_summary.p50 == 100.0
	assert rep1.baseline_alloc_bytes_summary.p50 == 64.0
	assert rep1.candidate_alloc_bytes_summary.p50 == 32.0
	assert rep1.baseline_quality.passed && rep1.candidate_quality.passed
	assert rep1.has_counters
	assert rep1.blocks_view().len == 8

	for i := 0; i < 8; i++ {
		blk := rep1.block_at(i) or { panic(err) }
		assert blk.valid && blk.block_index == i
		assert blk.corpus_id.equals_str('corpus.small-64k')
		assert blk.baseline_variant.equals_str('variant.baseline')
		assert blk.candidate_variant.equals_str('variant.candidate')
		if blk.order == .ab {
			assert blk.baseline_exec_position == 0 && blk.candidate_exec_position == 1
			assert blk.first_variant.equals_str('variant.baseline')
			assert blk.second_variant.equals_str('variant.candidate')
		} else {
			assert blk.order == .ba
			assert blk.baseline_exec_position == 1 && blk.candidate_exec_position == 0
			assert blk.first_variant.equals_str('variant.candidate')
			assert blk.second_variant.equals_str('variant.baseline')
		}
		sb := rep1.baseline_sample_at(i) or { panic(err) }
		sc := rep1.candidate_sample_at(i) or { panic(err) }
		assert (sb.ns_per_op() or { panic(err) }) == 200.0
		assert (sc.ns_per_op() or { panic(err) }) == 100.0
		// Counter deltas reflect ONLY measured iterations (4*7=28 base, 8*3=24 cand),
		// proving warmup counter ticks are strictly excluded from measurement.
		db := rep1.baseline_counter_delta_at(i) or { panic(err) }
		dc := rep1.candidate_counter_delta_at(i) or { panic(err) }
		assert (db.at(0) or { panic(err) }).raw_delta == 28
		assert (dc.at(0) or { panic(err) }).raw_delta == 24
	}

	// Verify randomization is genuinely non-trivial (not unshuffled AB..BA) AND actual
	// execution trace matches recorded block order!
	mut is_unshuffled := true
	for i := 0; i < 8; i++ {
		blk := rep1.block_at(i) or { panic(err) }
		expected_unshuf := if i < 4 { PairedBlockOrder.ab } else { PairedBlockOrder.ba }
		if blk.order != expected_unshuf {
			is_unshuffled = false
		}
	}
	assert !is_unshuffled

	// Trace check with fixed_iters + disabled warmup: events must match [first, second] per block.
	st.events.clear()
	mut rep_trace := run_paired(c_base, c_cand, PairedRunConfig{
		...pcfg
		warmup_scope: .disabled
		run_config:   RunConfig{
			...pcfg.run_config
			warmup_policy:        .disabled
			warmup_iters:         0
			batch_policy:         .fixed_iters
			iters_per_sample:     2
			target_sample_ns:     0
			min_iters_per_sample: 0
			max_iters_per_sample: 0
			overhead_policy:      .disabled
			overhead_samples:     0
		}
	}) or { panic(err) }
	assert st.events.len == 16
	for i := 0; i < 8; i++ {
		blk := rep_trace.block_at(i) or { panic(err) }
		if blk.order == .ab {
			assert st.events[2 * i] == 0 && st.events[2 * i + 1] == 1
		} else {
			assert st.events[2 * i] == 1 && st.events[2 * i + 1] == 0
		}
	}
	rep_trace.destroy()

	// Reproducibility: identical seed yields identical AB/BA block sequence; distinct seed differs.
	mut rep2 := run_paired(c_base, c_cand, pcfg) or { panic(err) }
	seed_alt := check.new_seed(999, 13, .xoshiro256ss_v1) or { panic(err) }
	mut rep_alt := run_paired(c_base, c_cand, PairedRunConfig{
		...pcfg
		seed: seed_alt
	}) or { panic(err) }
	mut any_diff := false
	for i := 0; i < 8; i++ {
		b1 := rep1.block_at(i) or { panic(err) }
		b2 := rep2.block_at(i) or { panic(err) }
		ba := rep_alt.block_at(i) or { panic(err) }
		assert b1.order == b2.order
		if b1.order != ba.order {
			any_diff = true
		}
	}
	assert any_diff
	rep2.destroy()
	rep_alt.destroy()

	// copy_paired_metric_into rejects aliased destination buffers and preserves error atomicity.
	mut alias_buf := []f64{len: 8, cap: 8, init: 3.0}
	defer {
		unsafe { alias_buf.free() }
	}
	mut alias_view := unsafe { alias_buf[..8] }
	if _ := rep1.copy_paired_metric_into(.ns_per_op, mut alias_buf, mut alias_view) {
		assert false
	} else {
		assert err.code() == err_invalid_config
		errors.destroy_error(err)
	}
	assert alias_buf[0] == 3.0

	// copy_paired_metric_into error atomicity and exact copy.
	mut small_b := [7.0, 8.0]
	mut ok_c := []f64{len: 8, cap: 8, init: 9.0}
	defer {
		unsafe {
			small_b.free()
			ok_c.free()
		}
	}
	if _ := rep1.copy_paired_metric_into(.ns_per_op, mut small_b, mut ok_c) {
		assert false
	} else {
		assert err.code() == err_buffer_too_small
		errors.destroy_error(err)
	}
	assert small_b[0] == 7.0 && ok_c[0] == 9.0

	mut out_b := []f64{len: 8, cap: 8}
	mut out_c := []f64{len: 8, cap: 8}
	defer {
		unsafe {
			out_b.free()
			out_c.free()
		}
	}
	copied := rep1.copy_paired_metric_into(.ns_per_op, mut out_b, mut out_c) or { panic(err) }
	assert copied == 8
	assert out_b[0] == 200.0 && out_c[0] == 100.0

	// Idempotent destroy() and fail-closed post-destroy accessors.
	rep1.destroy()
	rep1.destroy()
	assert !rep1.is_valid()
	assert rep1.block_count() == 0
	assert rep1.blocks_view().len == 0
	if _ := rep1.block_at(0) {
		assert false
	} else {
		assert err.code() == err_uninitialized
		errors.destroy_error(err)
	}
}

fn test_run_paired_fail_closed_and_teardown_on_error() {
	wall := clock.parse('2026-01-01T00:00:00Z') or { panic(err) }
	mut mclk := clock.new_manual_clock(wall, 1000) or { panic(err) }
	defer {
		mclk.destroy()
	}
	clk_src := mclk.monotonic_source() or { panic(err) }
	env_a := make_manual_env(.manual_virtual)
	env_b := capture_environment(EnvironmentConfig{
		os_label:        'linux'
		toolchain_label: 'v-gcc'
		memory_mode:     compiled_memory_mode()
		build_profile:   .release_prod
		clock_kind:      .manual_virtual
		machine_tag:     'other-host'
	}) or { panic(err) }
	unit_a := new_functional_unit(1, 'op') or { panic(err) }
	unit_b := new_byte_functional_unit(1, 64, 'pkt') or { panic(err) }

	mut st := &PairedOrderLog{
		clk:          mclk
		base_step_ns: 100
		cand_step_ns: 100
		events:       []int{cap: 32}
	}
	defer {
		unsafe {
			st.events.free()
			free(st)
		}
	}
	c_a := new_case(CaseConfig{
		name:       'a'
		unit:       unit_a
		env:        env_a
		func:       paired_work_base
		setup:      paired_setup_base
		teardown:   paired_teardown_base
		hook_scope: .once_per_run
		user_data:  voidptr(st)
	}) or { panic(err) }
	c_b := new_case(CaseConfig{
		name:       'b'
		unit:       unit_a
		env:        env_a
		func:       paired_work_cand
		setup:      paired_setup_cand
		teardown:   paired_teardown_cand
		hook_scope: .once_per_run
		user_data:  voidptr(st)
	}) or { panic(err) }
	c_env_mismatch := new_case(CaseConfig{
		name:       'b.env'
		unit:       unit_a
		env:        env_b
		func:       paired_work_cand
		hook_scope: .none
		user_data:  voidptr(st)
	}) or { panic(err) }
	c_unit_mismatch := new_case(CaseConfig{
		name:       'b.unit'
		unit:       unit_b
		env:        env_a
		func:       paired_work_cand
		hook_scope: .none
		user_data:  voidptr(st)
	}) or { panic(err) }

	seed := check.new_seed(9, 10, .xoshiro256ss_v1) or { panic(err) }
	base_rcfg := RunConfig{
		clock:                 clk_src
		warmup_policy:         .disabled
		batch_policy:          .fixed_iters
		iters_per_sample:      1
		sample_count:          4
		max_total_duration_ns: 1_000_000
		overhead_policy:       .disabled
		summary_config:        default_summary_cfg()
		quality_policy:        .disabled
		counter_policy:        .disabled
		alloc_policy:          .disabled
	}
	good_pcfg := PairedRunConfig{
		corpus_id:    'corpus.v1'
		seed:         seed
		order_policy: .balanced_randomized
		warmup_scope: .disabled
		env_policy:   .strict_identical
		run_config:   base_rcfg
	}

	// Empty corpus_id
	if mut r := run_paired(c_a, c_b, PairedRunConfig{
		...good_pcfg
		corpus_id: ''
	}) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_invalid_config
		errors.destroy_error(err)
	}

	// Invalid seed
	if mut r := run_paired(c_a, c_b, PairedRunConfig{
		...good_pcfg
		seed: check.Seed{}
	}) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_invalid_config
		errors.destroy_error(err)
	}

	// Unset order_policy / warmup_scope / env_policy, warmup mismatch, and allow_cross_machine rejected
	if mut r := run_paired(c_a, c_b, PairedRunConfig{
		...good_pcfg
		order_policy: .unset
	}) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_invalid_config
		errors.destroy_error(err)
	}
	if mut r := run_paired(c_a, c_b, PairedRunConfig{
		...good_pcfg
		warmup_scope: .unset
	}) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_invalid_config
		errors.destroy_error(err)
	}
	if mut r := run_paired(c_a, c_b, PairedRunConfig{
		...good_pcfg
		env_policy: .unset
	}) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_invalid_config
		errors.destroy_error(err)
	}
	if mut r := run_paired(c_a, c_b, PairedRunConfig{
		...good_pcfg
		env_policy: .allow_cross_machine
	}) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_invalid_config
		errors.destroy_error(err)
	}
	if mut r := run_paired(c_a, c_b, PairedRunConfig{
		...good_pcfg
		warmup_scope: .per_block
	}) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_invalid_config
		errors.destroy_error(err)
	}

	// Odd sample_count rejected for .balanced_randomized, accepted for .independent_coin
	odd_rcfg := RunConfig{
		...base_rcfg
		sample_count: 5
	}
	if mut r := run_paired(c_a, c_b, PairedRunConfig{
		...good_pcfg
		run_config: odd_rcfg
	}) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_invalid_config
		errors.destroy_error(err)
	}
	mut rep_coin := run_paired(c_a, c_b, PairedRunConfig{
		...good_pcfg
		order_policy: .independent_coin
		run_config:   odd_rcfg
	}) or { panic(err) }
	assert rep_coin.block_count() == 5
	assert rep_coin.ab_block_count + rep_coin.ba_block_count == 5
	rep_coin.destroy()

	// Env and unit mismatches fail closed
	if mut r := run_paired(c_a, c_env_mismatch, good_pcfg) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_environment_mismatch
		errors.destroy_error(err)
	}
	if mut r := run_paired(c_a, c_unit_mismatch, good_pcfg) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_unit_mismatch
		errors.destroy_error(err)
	}

	// Candidate setup failure still runs baseline teardown once.
	st.base_setups = 0
	st.base_teardown = 0
	st.cand_setups = 0
	st.cand_teardown = 0
	st.fail_cand_set = true
	if mut r := run_paired(c_a, c_b, good_pcfg) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_workload_failed
		errors.destroy_error(err)
	}
	assert st.base_setups == 1 && st.base_teardown == 1
	assert st.cand_setups == 1 && st.cand_teardown == 0

	// Mid-run workload failure runs both teardowns cleanly.
	st.fail_cand_set = false
	st.base_setups = 0
	st.base_teardown = 0
	st.cand_setups = 0
	st.cand_teardown = 0
	st.cand_calls = 0
	st.fail_cand_at = 2
	if mut r := run_paired(c_a, c_b, good_pcfg) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_workload_failed
		errors.destroy_error(err)
	}
	assert st.base_setups == 1 && st.base_teardown == 1
	assert st.cand_setups == 1 && st.cand_teardown == 1

	// Budget check between slots inside block 0: slot 0 advances 200 ns > max 150 ns,
	// so slot 1 MUST NOT execute (even if slot 1 would fail), for both AB and BA seeds.
	st.fail_cand_at = 0
	st.base_step_ns = 200
	st.cand_step_ns = 200
	budget_seeds := [
		check.new_seed(1, 1, .xoshiro256ss_v1) or { panic(err) },
		check.new_seed(2, 2, .xoshiro256ss_v1) or { panic(err) },
		check.new_seed(3, 3, .xoshiro256ss_v1) or { panic(err) },
		check.new_seed(4, 4, .xoshiro256ss_v1) or { panic(err) },
	]!
	mut saw_ab_budget := false
	mut saw_ba_budget := false
	for b_idx := 0; b_idx < budget_seeds.len; b_idx++ {
		st.base_calls = 0
		st.cand_calls = 0
		if mut r := run_paired(c_a, c_b, PairedRunConfig{
			...good_pcfg
			seed:       budget_seeds[b_idx]
			run_config: RunConfig{
				...base_rcfg
				max_total_duration_ns: 150
			}
		}) {
			r.destroy()
			assert false
		} else {
			assert err.code() == err_budget_exceeded
			errors.destroy_error(err)
		}
		// Exactly ONE slot ran before budget check stopped slot 1!
		assert st.base_calls + st.cand_calls == 1
		if st.base_calls == 1 {
			saw_ab_budget = true
		} else {
			saw_ba_budget = true
		}
	}
	assert saw_ab_budget && saw_ba_budget

	// Quality .require_pass failure + per_sample hooks + attached counters mid-run rollback (LSan path)
	st.base_step_ns = 50
	st.cand_step_ns = 50
	st.pass_cand_q = false
	st.base_setups = 0
	st.base_teardown = 0
	st.cand_setups = 0
	st.cand_teardown = 0
	c_a_ps := new_case(CaseConfig{
		name:       'a.ps'
		unit:       unit_a
		env:        env_a
		func:       paired_work_base
		setup:      paired_setup_base
		teardown:   paired_teardown_base
		hook_scope: .per_sample
		user_data:  voidptr(st)
	}) or { panic(err) }
	c_b_ps := new_case(CaseConfig{
		name:       'b.ps'
		unit:       unit_a
		env:        env_a
		func:       paired_work_cand
		setup:      paired_setup_cand
		teardown:   paired_teardown_cand
		hook_scope: .per_sample
		user_data:  voidptr(st)
	}) or { panic(err) }
	mut cs_st2 := &CustomCounterState{}
	defer {
		unsafe { free(cs_st2) }
	}
	mut specs2 := []counters.CounterSpec{len: 1, cap: 1, init: counters.CounterSpec{
		kind:        .cpu_cycles
		bit_width:   64
		wrap_policy: .reject_backward
	}}
	mut cs2 := counters.open(counters.CounterSetConfig{
		backend:      .custom_provider
		open_policy:  .require_all
		specs:        specs2
		custom_open:  custom_open_ok
		custom_read:  custom_read_ok
		custom_close: custom_close_noop
		user_data:    voidptr(cs_st2)
	}) or { panic(err) }
	unsafe { specs2.free() }
	defer {
		cs2.destroy()
	}
	if mut r := run_paired(c_a_ps, c_b_ps, PairedRunConfig{
		...good_pcfg
		warmup_scope: .once_before_blocks
		run_config:   RunConfig{
			...base_rcfg
			warmup_policy:      .fixed_duration_ns
			warmup_duration_ns: 150
			warmup_max_iters:   20
			quality_policy:     .require_pass
			counter_policy:     .attach_required
			counter_set:        &cs2
		}
	}) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_quality_failed
		errors.destroy_error(err)
	}
	assert st.base_setups == st.base_teardown
	assert st.cand_setups == st.cand_teardown && st.cand_teardown >= 1
}
