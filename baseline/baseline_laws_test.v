module baseline

import base.clock
import base.errors
import bench
import bench.analysis
import bench.counters
import check
import math
import time

struct LawWorkState {
mut:
	clk     clock.ManualClock
	step_ns i64
}

fn law_workload(mut b bench.Bencher, ud voidptr) ! {
	mut st := unsafe { &LawWorkState(ud) }
	mut acc := u64(0)
	for i := u64(0); i < b.iters(); i++ {
		acc += bench.black_box_u64(i + 1)
		st.clk.advance(time.Duration(st.step_ns))!
	}
	b.keep_u64(acc)
	b.set_output_digest(acc)
	b.set_quality_passed(true)
}

fn make_law_report(name string, step_ns i64, samples int, qm analysis.QuantileMethod, op analysis.OutlierPolicy, oh bench.OverheadPolicy) !bench.RunReport {
	wall := clock.parse('2026-03-10T08:00:00Z')!
	mut st := &LawWorkState{
		clk:     clock.new_manual_clock(wall, 500)!
		step_ns: step_ns
	}
	defer {
		st.clk.destroy()
		unsafe { free(st) }
	}
	clk_src := st.clk.monotonic_source()!
	env := bench.capture_environment(bench.EnvironmentConfig{
		os_label:        'linux'
		toolchain_label: 'v-gcc'
		memory_mode:     bench.compiled_memory_mode()
		build_profile:   .debug
		clock_kind:      .manual_virtual
		machine_tag:     'law-host'
	})!
	unit := bench.new_functional_unit(1, 'op')!
	c := bench.new_case(bench.CaseConfig{
		name:       name
		unit:       unit
		env:        env
		func:       law_workload
		hook_scope: .none
		user_data:  voidptr(st)
	})!
	rcfg := bench.RunConfig{
		clock:                 clk_src
		warmup_policy:         .fixed_iters
		warmup_iters:          1
		batch_policy:          .fixed_iters
		iters_per_sample:      3
		sample_count:          samples
		max_total_duration_ns: 1_000_000_000
		overhead_policy:       oh
		overhead_samples:      if oh == .disabled { 0 } else { 3 }
		summary_config:        analysis.SummaryConfig{
			quantile_method: qm
			outlier_policy:  op
			trim_fraction:   0.0
		}
		quality_policy:        .require_pass
		counter_policy:        .disabled
		alloc_policy:          .disabled
	}
	return bench.run(c, rcfg)
}

fn test_law_seeded_round_trip_varied_configs() {
	seed := check.new_seed(42, 1, .xoshiro256ss_v1) or {
		errors.destroy_error(err)
		assert false
		return
	}
	mut rng := seed.rng() or {
		errors.destroy_error(err)
		assert false
		return
	}

	offsets := [0, -300, 120, 330]!
	qmethods := [analysis.QuantileMethod.nearest_rank, .linear_r7]!
	opolicies := [analysis.OutlierPolicy.none, .tukey_iqr, .modified_z_mad]!
	ohpolicies := [bench.OverheadPolicy.disabled, .measure_only, .subtract_clamped]!
	spolicies := [StoragePolicy.summary_only, .summary_and_samples]!

	for trial := 0; trial < 12; trial++ {
		step := i64(50 + int(rng.next_u64_bounded(200) or { 0 }))
		scount := 3 + int(rng.next_u64_bounded(10) or { 0 })
		qm := qmethods[trial % qmethods.len]
		op := opolicies[trial % opolicies.len]
		oh := ohpolicies[trial % ohpolicies.len]
		sp := spolicies[trial % spolicies.len]
		off := offsets[trial % offsets.len]
		off_k := if off == 0 && trial % 2 == 0 {
			clock.OffsetKind.utc_z
		} else if off == 0 {
			clock.OffsetKind.unknown_local
		} else {
			clock.OffsetKind.fixed_offset
		}
		ts := clock.new_timestamp(1_770_000_000 + i64(trial * 37), 123_456_000, off,
			off_k, 3, .manual) or {
			errors.destroy_error(err)
			assert false
			return
		}

		mut rep := make_law_report('law.trial', step, scount, qm, op, oh) or {
			errors.destroy_error(err)
			assert false
			return
		}
		mut snap := from_report(&rep, ts, sp) or {
			errors.destroy_error(err)
			assert false
			return
		}
		rep.destroy()

		sz := snap.encoded_size() or {
			errors.destroy_error(err)
			assert false
			return
		}
		mut wire := []u8{len: sz, cap: sz}
		n := snap.encode_into(mut wire) or {
			errors.destroy_error(err)
			assert false
			return
		}

		mut dec := decode(wire[..n]) or {
			errors.destroy_error(err)
			assert false
			return
		}
		unsafe { wire.free() }

		assert dec.is_valid()
		assert dec.storage_policy == snap.storage_policy
		assert dec.has_samples() == snap.has_samples()
		assert dec.sample_count() == snap.sample_count()
		assert math.f64_bits(dec.ns_per_op_summary.p50) == math.f64_bits(snap.ns_per_op_summary.p50)
		assert dec.ns_per_op_summary.total_outliers == snap.ns_per_op_summary.total_outliers
		if sp == .summary_and_samples {
			v1 := snap.ns_per_op_view()
			v2 := dec.ns_per_op_view()
			assert v1.len == v2.len
			for i := 0; i < v1.len; i++ {
				assert math.f64_bits(v1[i]) == math.f64_bits(v2[i])
			}
		}

		dec.destroy()
		snap.destroy()
	}
}

fn test_law_exhaustive_single_bit_corruption() {
	mut rep := make_law_report('law.bitflip', 120, 5, .linear_r7, .tukey_iqr, .disabled) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		rep.destroy()
	}
	ts := clock.parse('2026-04-01T00:00:00Z') or {
		errors.destroy_error(err)
		assert false
		return
	}
	mut snap := from_report(&rep, ts, .summary_and_samples) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		snap.destroy()
	}
	sz := snap.encoded_size() or {
		errors.destroy_error(err)
		assert false
		return
	}
	mut wire := []u8{len: sz, cap: sz}
	defer {
		unsafe { wire.free() }
	}
	n := snap.encode_into(mut wire) or {
		errors.destroy_error(err)
		assert false
		return
	}

	mut corrupted := []u8{len: n, cap: n}
	defer {
		unsafe { corrupted.free() }
	}
	masks := [u8(0x01), u8(0x80)]!
	for byte_idx := 0; byte_idx < n; byte_idx++ {
		for mask in masks {
			for k := 0; k < n; k++ {
				corrupted[k] = wire[k]
			}
			corrupted[byte_idx] ^= mask
			if mut r := decode(corrupted) {
				r.destroy()
				assert false
			} else {
				code := err.code()
				assert code == err_corrupt_baseline || code == err_unsupported_version
					|| code == err_checksum_mismatch
				errors.destroy_error(err)
			}
		}
	}
}

fn test_law_formatting_determinism_and_exact_boundary() {
	mut rep := make_law_report('law.fmt', 90, 5, .linear_r7, .tukey_iqr, .disabled) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		rep.destroy()
	}
	ts := clock.parse('2026-05-01T12:30:45.125-05:00') or {
		errors.destroy_error(err)
		assert false
		return
	}
	mut snap := from_report(&rep, ts, .summary_and_samples) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		snap.destroy()
	}

	// Find exact needed length using a generous buffer
	mut big := []u8{len: 16384, cap: 16384}
	defer {
		unsafe { big.free() }
	}
	needed_json := format_json_into(&snap, mut big) or {
		errors.destroy_error(err)
		assert false
		return
	}

	// needed - 1 must fail with err_buffer_too_small and leave sentinel untouched
	mut under := []u8{len: needed_json - 1, cap: needed_json - 1, init: 0xCC}
	defer {
		unsafe { under.free() }
	}
	if _ := format_json_into(&snap, mut under) {
		assert false
	} else {
		assert err.code() == err_buffer_too_small
		errors.destroy_error(err)
	}
	for b in under {
		assert b == 0xCC
	}

	// Exact needed length succeeds and is byte-identical to big[..needed_json]
	mut exact := []u8{len: needed_json, cap: needed_json}
	defer {
		unsafe { exact.free() }
	}
	n_exact := format_json_into(&snap, mut exact) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert n_exact == needed_json
	for i := 0; i < needed_json; i++ {
		assert exact[i] == big[i]
	}

	// Text formatting boundary as well
	needed_txt := format_text_into(&snap, mut big) or {
		errors.destroy_error(err)
		assert false
		return
	}
	mut under_txt := []u8{len: needed_txt - 1, cap: needed_txt - 1, init: 0xDD}
	defer {
		unsafe { under_txt.free() }
	}
	if _ := format_text_into(&snap, mut under_txt) {
		assert false
	} else {
		assert err.code() == err_buffer_too_small
		errors.destroy_error(err)
	}
	for b in under_txt {
		assert b == 0xDD
	}

	mut exact_txt := []u8{len: needed_txt, cap: needed_txt}
	defer {
		unsafe { exact_txt.free() }
	}
	n_txt := format_text_into(&snap, mut exact_txt) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert n_txt == needed_txt
	for i := 0; i < needed_txt; i++ {
		assert exact_txt[i] == big[i]
	}

	// Unused import guard for counters
	_ = counters.err_invalid_config
}
