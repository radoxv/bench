module main

import base.clock
import base.errors
import bench
import bench.analysis
import bench.baseline
import bench.counters
import check
import time

struct ExampleState {
mut:
	clk           clock.ManualClock
	alloc_tracker counters.AllocTracker
	has_alloc     bool
	step_ns       i64
	alloc_bytes   u64
}

struct CounterState {
mut:
	ticks      u64
	enabled_ns u64
	running_ns u64
}

fn custom_counter_open(kind counters.CounterKind, ud voidptr) counters.CounterAvailability {
	_ = ud
	return match kind {
		.cpu_cycles { counters.CounterAvailability.multiplexed }
		.instructions { counters.CounterAvailability.available }
		else { counters.CounterAvailability.unsupported }
	}
}

fn custom_counter_read(kind counters.CounterKind, ud voidptr) counters.CounterReadRaw {
	mut st := unsafe { &CounterState(ud) }
	st.ticks += 100
	st.enabled_ns += 1000
	if kind == .cpu_cycles {
		st.running_ns += 500
		return counters.CounterReadRaw{
			raw_value:       st.ticks * 2
			time_enabled_ns: st.enabled_ns
			time_running_ns: st.running_ns
			availability:    .multiplexed
		}
	}
	st.running_ns += 1000
	return counters.CounterReadRaw{
		raw_value:       st.ticks * 4
		time_enabled_ns: st.enabled_ns
		time_running_ns: st.enabled_ns
		availability:    .available
	}
}

fn custom_counter_close(kind counters.CounterKind, ud voidptr) {
	_ = kind
	_ = ud
}

fn workload(mut b bench.Bencher, ud voidptr) ! {
	mut st := unsafe { &ExampleState(ud) }
	mut acc := u64(0)
	for i := u64(0); i < b.iters(); i++ {
		acc += bench.black_box_u64(i + 1)
		st.clk.advance(time.Duration(st.step_ns))!
		if st.has_alloc && st.alloc_bytes > 0 {
			st.alloc_tracker.record_alloc(st.alloc_bytes)!
			st.alloc_tracker.record_free(st.alloc_bytes)!
		}
	}
	b.keep_u64(acc)
	b.set_output_digest(acc)
	b.set_quality_passed(true)
}

fn run_example() ! {
	wall := clock.parse('2026-01-15T12:00:00Z')!
	env := bench.capture_environment(bench.EnvironmentConfig{
		os_label:        'linux'
		toolchain_label: 'v-gcc'
		memory_mode:     bench.compiled_memory_mode()
		build_profile:   .debug
		clock_kind:      .manual_virtual
		machine_tag:     'example-host'
	})!
	unit := bench.new_functional_unit(1, 'op')!

	mut cst := &CounterState{}
	defer {
		unsafe { free(cst) }
	}
	mut specs := []counters.CounterSpec{len: 2, cap: 2}
	specs[0] = counters.CounterSpec{
		kind:        .cpu_cycles
		bit_width:   64
		wrap_policy: .single_wrap
	}
	specs[1] = counters.CounterSpec{
		kind:        .instructions
		bit_width:   64
		wrap_policy: .single_wrap
	}
	defer {
		unsafe { specs.free() }
	}
	mut cs := counters.open(counters.CounterSetConfig{
		backend:      .custom_provider
		open_policy:  .require_all
		specs:        specs
		custom_open:  custom_counter_open
		custom_read:  custom_counter_read
		custom_close: custom_counter_close
		user_data:    voidptr(cst)
	})!
	defer {
		cs.destroy()
	}

	mut base_state := &ExampleState{
		clk:           clock.new_manual_clock(wall, 1000)!
		alloc_tracker: counters.new_alloc_tracker()!
		has_alloc:     true
		step_ns:       200
		alloc_bytes:   64
	}
	defer {
		base_state.clk.destroy()
		unsafe { free(base_state) }
	}
	mut cand_state := &ExampleState{
		clk:           clock.new_manual_clock(wall, 1000)!
		alloc_tracker: counters.new_alloc_tracker()!
		has_alloc:     true
		step_ns:       100
		alloc_bytes:   32
	}
	defer {
		cand_state.clk.destroy()
		unsafe { free(cand_state) }
	}

	base_clk_src := base_state.clk.monotonic_source()!
	cand_clk_src := cand_state.clk.monotonic_source()!

	base_case := bench.new_case(bench.CaseConfig{
		name:       'sum.baseline'
		unit:       unit
		env:        env
		func:       workload
		hook_scope: .none
		user_data:  voidptr(base_state)
	})!
	cand_case := bench.new_case(bench.CaseConfig{
		name:       'sum.candidate'
		unit:       unit
		env:        env
		func:       workload
		hook_scope: .none
		user_data:  voidptr(cand_state)
	})!

	base_rcfg := bench.RunConfig{
		clock:                 base_clk_src
		warmup_policy:         .fixed_iters
		warmup_iters:          2
		batch_policy:          .fixed_iters
		iters_per_sample:      10
		sample_count:          8
		max_total_duration_ns: 1_000_000_000
		overhead_policy:       .disabled
		summary_config:        analysis.SummaryConfig{
			quantile_method: .linear_r7
			outlier_policy:  .tukey_iqr
			trim_fraction:   0.0
		}
		quality_policy:        .require_pass
		counter_policy:        .attach_required
		counter_set:           &cs
		alloc_policy:          .attach_tracker
		alloc_tracker:         &base_state.alloc_tracker
	}
	cand_rcfg := bench.RunConfig{
		clock:                 cand_clk_src
		warmup_policy:         .fixed_iters
		warmup_iters:          2
		batch_policy:          .fixed_iters
		iters_per_sample:      10
		sample_count:          8
		max_total_duration_ns: 1_000_000_000
		overhead_policy:       .disabled
		summary_config:        analysis.SummaryConfig{
			quantile_method: .linear_r7
			outlier_policy:  .tukey_iqr
			trim_fraction:   0.0
		}
		quality_policy:        .require_pass
		counter_policy:        .attach_required
		counter_set:           &cs
		alloc_policy:          .attach_tracker
		alloc_tracker:         &cand_state.alloc_tracker
	}

	mut base_rep := bench.run(base_case, base_rcfg)!
	defer {
		base_rep.destroy()
	}
	mut cand_rep := bench.run(cand_case, cand_rcfg)!
	defer {
		cand_rep.destroy()
	}

	seed := check.new_seed(7, 1, .xoshiro256ss_v1)!
	cmp_cfg := bench.BenchCompareConfig{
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
		env_policy:      .strict_identical
		quality_policy:  .require_digest_match
		mismatch_policy: .fail_error
	}

	live_cmp := bench.compare(&base_rep, &cand_rep, cmp_cfg)!
	assert live_cmp.verdict == .improved

	mut snap := baseline.from_report(&base_rep, wall, .summary_and_samples)!
	defer {
		snap.destroy()
	}
	enc_sz := snap.encoded_size()!
	mut wire := []u8{len: enc_sz, cap: enc_sz}
	defer {
		unsafe { wire.free() }
	}
	n := snap.encode_into(mut wire)!

	mut decoded := baseline.decode(wire[..n])!
	defer {
		decoded.destroy()
	}

	persisted_cmp := baseline.compare_against_baseline(&decoded, &cand_rep, cmp_cfg)!
	assert persisted_cmp.verdict == .improved

	mut txt_buf := []u8{len: 2048, cap: 2048}
	defer {
		unsafe { txt_buf.free() }
	}
	txt_n := baseline.format_text_into(&decoded, mut txt_buf)!
	txt_buf[txt_n] = 0
	println(unsafe { tos(&txt_buf[0], txt_n) })

	mut json_buf := []u8{len: 4096, cap: 4096}
	defer {
		unsafe { json_buf.free() }
	}
	json_n := baseline.format_json_into(&decoded, mut json_buf)!
	assert json_n > 0
}

fn main() {
	run_example() or {
		errors.destroy_error(err)
		eprintln('example failed')
		exit(1)
	}
}
