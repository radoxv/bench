module baseline

import base.clock
import base.errors
import bench
import bench.analysis
import bench.counters
import check
import kernels.bits
import math
import time
import x.json2

struct TestWorkState {
mut:
	clk         clock.ManualClock
	tracker     counters.AllocTracker
	with_alloc  bool
	step_ns     i64
	alloc_bytes u64
}

fn unit_workload(mut b bench.Bencher, ud voidptr) ! {
	mut st := unsafe { &TestWorkState(ud) }
	mut acc := u64(0)
	for i := u64(0); i < b.iters(); i++ {
		acc += bench.black_box_u64(i + 1)
		st.clk.advance(time.Duration(st.step_ns))!
		if st.with_alloc && st.alloc_bytes > 0 {
			st.tracker.record_alloc(st.alloc_bytes)!
			st.tracker.record_free(st.alloc_bytes)!
		}
	}
	b.keep_u64(acc)
	b.set_output_digest(acc)
	b.set_quality_passed(true)
	b.set_quality_score(1.5)!
}

fn make_test_env() !bench.Environment {
	return bench.capture_environment(bench.EnvironmentConfig{
		os_label:        'linux'
		toolchain_label: 'v-gcc'
		memory_mode:     bench.compiled_memory_mode()
		build_profile:   .debug
		clock_kind:      .manual_virtual
		machine_tag:     'unit-host'
	})
}

fn make_test_report(name string, step_ns i64, alloc_bytes u64, use_bytes bool, with_alloc bool) !(bench.RunReport, clock.Timestamp) {
	wall := clock.parse('2026-06-15T10:20:30.123456+02:00')!
	mut st := &TestWorkState{
		clk:         clock.new_manual_clock(wall, 1000)!
		tracker:     counters.new_alloc_tracker()!
		with_alloc:  with_alloc
		step_ns:     step_ns
		alloc_bytes: alloc_bytes
	}
	defer {
		st.clk.destroy()
		unsafe { free(st) }
	}
	clk_src := st.clk.monotonic_source()!
	env := make_test_env()!
	unit := if use_bytes {
		bench.new_byte_functional_unit(2, 64, 'B/iter')!
	} else {
		bench.new_functional_unit(2, 'op')!
	}
	c := bench.new_case(bench.CaseConfig{
		name:       name
		unit:       unit
		env:        env
		func:       unit_workload
		hook_scope: .none
		user_data:  voidptr(st)
	})!
	rcfg := bench.RunConfig{
		clock:                 clk_src
		warmup_policy:         .fixed_iters
		warmup_iters:          2
		batch_policy:          .fixed_iters
		iters_per_sample:      4
		sample_count:          6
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
		alloc_policy:          if with_alloc {
			bench.AllocUsagePolicy.attach_tracker
		} else {
			bench.AllocUsagePolicy.disabled
		}
		alloc_tracker:         if with_alloc { &st.tracker } else { unsafe { nil } }
	}
	rep := bench.run(c, rcfg)!
	return rep, wall
}

fn recompute_crc(mut frame []u8) {
	crc := bits.crc32c(frame[..frame.len - 4])
	put_u32_le(mut frame, frame.len - 4, crc)
}

fn test_crc32c_golden_vector() {
	data := '123456789'.bytes()
	defer {
		unsafe { data.free() }
	}
	assert bits.crc32c(data) == u32(0xe3069283)
}

fn test_round_trip_summary_and_samples_and_summary_only() {
	mut rep, wall := make_test_report('rt.case', 100, 32, true, true) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		rep.destroy()
	}

	// 1. summary_and_samples
	mut b_full := from_report(&rep, wall, .summary_and_samples) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		b_full.destroy()
	}
	assert b_full.is_valid()
	assert b_full.has_samples()
	assert b_full.sample_count() == 6

	sz := b_full.encoded_size() or {
		errors.destroy_error(err)
		assert false
		return
	}
	mut wire := []u8{len: sz, cap: sz}
	defer {
		unsafe { wire.free() }
	}
	n := b_full.encode_into(mut wire) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert n == sz

	mut dec := decode(wire[..n]) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		dec.destroy()
	}
	assert dec.is_valid()
	assert dec.has_samples()
	assert dec.sample_count() == 6
	assert dec.case_name.equals(b_full.case_name)
	assert dec.recorded_at.unix_seconds() == wall.unix_seconds()
	assert dec.recorded_at.offset_minutes() == wall.offset_minutes()
	assert dec.recorded_at.offset_kind() == wall.offset_kind()
	assert dec.recorded_at.frac_digits() == wall.frac_digits()
	assert dec.quality.output_digest == b_full.quality.output_digest
	assert dec.quality.has_score && b_full.quality.has_score
	assert math.f64_bits(dec.quality.score) == math.f64_bits(b_full.quality.score)

	ns_orig := b_full.ns_per_op_view()
	ns_dec := dec.ns_per_op_view()
	assert ns_orig.len == ns_dec.len
	for i := 0; i < ns_orig.len; i++ {
		assert math.f64_bits(ns_orig[i]) == math.f64_bits(ns_dec[i])
	}
	al_orig := b_full.alloc_bytes_view()
	al_dec := dec.alloc_bytes_view()
	assert al_orig.len == al_dec.len
	for i := 0; i < al_orig.len; i++ {
		assert math.f64_bits(al_orig[i]) == math.f64_bits(al_dec[i])
	}

	// 2. summary_only
	mut b_sum := from_report(&rep, wall, .summary_only) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		b_sum.destroy()
	}
	assert b_sum.is_valid()
	assert !b_sum.has_samples()
	assert b_sum.sample_count() == 0
	assert b_sum.ns_per_op_view().len == 0
	assert b_sum.alloc_bytes_view().len == 0

	sz2 := b_sum.encoded_size() or {
		errors.destroy_error(err)
		assert false
		return
	}
	mut wire2 := []u8{len: sz2, cap: sz2}
	defer {
		unsafe { wire2.free() }
	}
	n2 := b_sum.encode_into(mut wire2) or {
		errors.destroy_error(err)
		assert false
		return
	}
	mut dec2 := decode(wire2[..n2]) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		dec2.destroy()
	}
	assert dec2.is_valid()
	assert !dec2.has_samples()
	assert dec2.storage_policy == .summary_only
	assert dec2.ns_per_op_summary.count == 6
}

fn test_encode_rejects_unset_protocol_without_writing() {
	mut rep, wall := make_test_report('invalid.protocol', 100, 0, false, false) or { panic(err) }
	defer {
		rep.destroy()
	}
	mut snapshot := from_report(&rep, wall, .summary_only) or { panic(err) }
	defer {
		snapshot.destroy()
	}
	invalid := Baseline{
		...snapshot
		protocol: bench.RunProtocol{
			...snapshot.protocol
			overhead_policy: .unset
		}
	}
	sz := snapshot.encoded_size() or { panic(err) }
	mut dst := []u8{len: sz, init: 0xa5}
	defer {
		unsafe { dst.free() }
	}
	assert !invalid.is_valid()
	if _ := invalid.encode_into(mut dst) {
		assert false
	} else {
		assert err.code() == err_uninitialized
		assert errors.category_of(err) == .invalid_input
		errors.destroy_error(err)
	}
	bad_summary := Baseline{
		...snapshot
		ns_per_op_summary: analysis.DistributionSummary{
			...snapshot.ns_per_op_summary
			mean: snapshot.ns_per_op_summary.max + 10.0
		}
	}
	if _ := bad_summary.encode_into(mut dst) {
		assert false
	} else {
		assert err.code() == err_invalid_config
		assert errors.category_of(err) == .invalid_input
		errors.destroy_error(err)
	}
	for byte in dst {
		assert byte == 0xa5
	}
}

fn test_decode_negatives_and_semantic_validation() {
	mut rep, wall := make_test_report('neg.case', 100, 16, false, true) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		rep.destroy()
	}
	mut b := from_report(&rep, wall, .summary_and_samples) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		b.destroy()
	}
	sz := b.encoded_size() or {
		errors.destroy_error(err)
		assert false
		return
	}
	mut base_wire := []u8{len: sz, cap: sz}
	defer {
		unsafe { base_wire.free() }
	}
	_ = b.encode_into(mut base_wire) or {
		errors.destroy_error(err)
		assert false
		return
	}

	// Single-bit CRC failure -> err_checksum_mismatch
	mut bad_crc := base_wire.clone()
	bad_crc[sz - 1] ^= 0x01
	if mut r := decode(bad_crc) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_checksum_mismatch
		errors.destroy_error(err)
	}
	unsafe { bad_crc.free() }

	// Bad magic -> err_corrupt_baseline
	mut bad_magic := base_wire.clone()
	bad_magic[0] = `X`
	if mut r := decode(bad_magic) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_corrupt_baseline
		errors.destroy_error(err)
	}
	unsafe { bad_magic.free() }

	// Bad version -> err_unsupported_version
	mut bad_ver := base_wire.clone()
	put_u16_le(mut bad_ver, 8, u16(2))
	if mut r := decode(bad_ver) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_unsupported_version
		errors.destroy_error(err)
	}
	unsafe { bad_ver.free() }

	// Truncated frame -> err_corrupt_baseline
	if mut r := decode(base_wire[..sz - 1]) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_corrupt_baseline
		errors.destroy_error(err)
	}

	// Trailing bytes -> err_corrupt_baseline
	mut trailing := []u8{len: sz + 1, cap: sz + 1}
	for i := 0; i < sz; i++ {
		trailing[i] = base_wire[i]
	}
	if mut r := decode(trailing) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_corrupt_baseline
		errors.destroy_error(err)
	}
	unsafe { trailing.free() }

	// Oversized frame -> err_limit_exceeded
	mut oversized := []u8{len: max_baseline_frame_bytes + 1, cap: max_baseline_frame_bytes + 1}
	if mut r := decode(oversized) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_limit_exceeded
		errors.destroy_error(err)
	}
	unsafe { oversized.free() }

	// Valid-CRC unknown flag bit 17 -> err_corrupt_baseline
	mut unk_flag := base_wire.clone()
	put_u32_le(mut unk_flag, 10, get_u32_le(unk_flag, 10) | (u32(1) << 17))
	recompute_crc(mut unk_flag)
	if mut r := decode(unk_flag) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_corrupt_baseline
		errors.destroy_error(err)
	}
	unsafe { unk_flag.free() }

	// Valid-CRC impossible flag combination (is_uniform without uniform_known) -> err_corrupt_baseline
	mut bad_combo := base_wire.clone()
	mut f_combo := get_u32_le(bad_combo, 10)
	f_combo = (f_combo & ~flag_uniform_known) | flag_is_uniform
	put_u32_le(mut bad_combo, 10, f_combo)
	recompute_crc(mut bad_combo)
	if mut r := decode(bad_combo) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_corrupt_baseline
		errors.destroy_error(err)
	}
	unsafe { bad_combo.free() }

	// Valid-CRC frame with patched payload_len + 1 extra trailing body byte -> err_corrupt_baseline
	mut extra_body := []u8{len: sz + 1, cap: sz + 1}
	for i := 0; i < sz - wire_trailer_len; i++ {
		extra_body[i] = base_wire[i]
	}
	extra_body[sz - wire_trailer_len] = 0x5a
	put_u32_le(mut extra_body, 14, get_u32_le(extra_body, 14) + 1)
	recompute_crc(mut extra_body)
	if mut r := decode(extra_body) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_corrupt_baseline
		errors.destroy_error(err)
	}
	unsafe { extra_body.free() }

	// Valid-CRC frame where raw samples contradict summary.min/summary.max -> err_corrupt_baseline
	mut bad_samples := base_wire.clone()
	ns_sample0_off := sz - wire_trailer_len - (6 * 8 * 2)
	put_f64_le(mut bad_samples, ns_sample0_off, get_f64_le(bad_samples, ns_sample0_off) + 12345.0)
	recompute_crc(mut bad_samples)
	if mut r := decode(bad_samples) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_corrupt_baseline
		errors.destroy_error(err)
	}
	unsafe { bad_samples.free() }

	// Valid-CRC .summary_only frame where alloc_summary.count != ns_summary.count -> err_corrupt_baseline
	mut b_sum_only := from_report(&rep, wall, .summary_only) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		b_sum_only.destroy()
	}
	sz_sum := b_sum_only.encoded_size() or {
		errors.destroy_error(err)
		assert false
		return
	}
	mut bad_alloc_cnt := []u8{len: sz_sum, cap: sz_sum}
	_ = b_sum_only.encode_into(mut bad_alloc_cnt) or {
		errors.destroy_error(err)
		assert false
		return
	}
	alloc_cnt_off := sz_sum - wire_trailer_len - wire_summary_len
	put_u32_le(mut bad_alloc_cnt, alloc_cnt_off, u32(5))
	recompute_crc(mut bad_alloc_cnt)
	if mut r := decode(bad_alloc_cnt) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_corrupt_baseline
		errors.destroy_error(err)
	}
	unsafe { bad_alloc_cnt.free() }
}

fn test_compare_against_baseline_differential_and_summary_only() {
	mut base_rep, wall := make_test_report('diff.case', 200, 64, true, true) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		base_rep.destroy()
	}
	mut cand_rep, _ := make_test_report('diff.case', 100, 32, true, true) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		cand_rep.destroy()
	}

	mut b_full := from_report(&base_rep, wall, .summary_and_samples) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		b_full.destroy()
	}
	sz := b_full.encoded_size() or {
		errors.destroy_error(err)
		assert false
		return
	}
	mut wire := []u8{len: sz, cap: sz}
	defer {
		unsafe { wire.free() }
	}
	n := b_full.encode_into(mut wire) or {
		errors.destroy_error(err)
		assert false
		return
	}
	mut dec := decode(wire[..n]) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		dec.destroy()
	}

	seed := check.new_seed(11, 1, .xoshiro256ss_v1) or {
		errors.destroy_error(err)
		assert false
		return
	}

	lower_metrics := [bench.MetricKind.ns_per_op, .alloc_bytes_per_op]!
	for m in lower_metrics {
		cfg := bench.BenchCompareConfig{
			metric:          m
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
		live := bench.compare(&base_rep, &cand_rep, cfg) or {
			errors.destroy_error(err)
			assert false
			return
		}
		persisted := compare_against_baseline(&dec, &cand_rep, cfg) or {
			errors.destroy_error(err)
			assert false
			return
		}
		assert live.verdict == persisted.verdict
		assert live.verdict == .improved
		assert math.f64_bits(live.stats.baseline_estimate) == math.f64_bits(persisted.stats.baseline_estimate)
		assert math.f64_bits(live.stats.candidate_estimate) == math.f64_bits(persisted.stats.candidate_estimate)
	}

	higher_metrics := [bench.MetricKind.ops_per_sec, .bytes_per_sec]!
	for m in higher_metrics {
		cfg := bench.BenchCompareConfig{
			metric:          m
			analysis:        analysis.CompareConfig{
				direction:           .higher_is_better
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
		live := bench.compare(&base_rep, &cand_rep, cfg) or {
			errors.destroy_error(err)
			assert false
			return
		}
		persisted := compare_against_baseline(&dec, &cand_rep, cfg) or {
			errors.destroy_error(err)
			assert false
			return
		}
		assert live.verdict == persisted.verdict
		assert live.verdict == .improved
	}

	// .allocs_per_op is unavailable on Baseline -> err_metric_unavailable under .fail_error, .inconclusive under .mark_inconclusive
	allocs_cfg := bench.BenchCompareConfig{
		metric:          .allocs_per_op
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
		mismatch_policy: .mark_inconclusive
	}
	allocs_rep := compare_against_baseline(&dec, &cand_rep, allocs_cfg) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert allocs_rep.verdict == .inconclusive
	assert allocs_rep.gate_reason == .metric_unavailable

	// .summary_only -> err_missing_samples (50309)
	mut b_sum := from_report(&base_rep, wall, .summary_only) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		b_sum.destroy()
	}
	ns_cfg := bench.BenchCompareConfig{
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
	if _ := compare_against_baseline(&b_sum, &cand_rep, ns_cfg) {
		assert false
	} else {
		assert err.code() == err_missing_samples
		errors.destroy_error(err)
	}
}

fn test_save_and_load_file() {
	mut rep, wall := make_test_report('io.case', 100, 0, false, false) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		rep.destroy()
	}
	mut b := from_report(&rep, wall, .summary_and_samples) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		b.destroy()
	}

	path := '.build/test_baseline/nested/dir/snap.rbnch'
	save_file(path, &b) or {
		errors.destroy_error(err)
		assert false
		return
	}
	mut loaded := load_file(path) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		loaded.destroy()
	}
	assert loaded.is_valid()
	assert loaded.case_name.equals(b.case_name)
	assert loaded.sample_count() == b.sample_count()

	// Missing file -> err_io_failed
	if mut r := load_file('.build/test_baseline/does_not_exist.rbnch') {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_io_failed
		errors.destroy_error(err)
	}

	// Empty path -> err_invalid_config
	mut empty_path_err := false
	save_file('', &b) or {
		empty_path_err = true
		assert err.code() == err_invalid_config
		errors.destroy_error(err)
	}
	assert empty_path_err

	// Atomic overwrite: failed save_file with invalid baseline preserves existing valid file
	invalid_b := Baseline{}
	mut failed_overwrite := false
	save_file(path, &invalid_b) or {
		failed_overwrite = true
		assert err.code() == err_uninitialized
		errors.destroy_error(err)
	}
	assert failed_overwrite
	mut still_valid := load_file(path) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert still_valid.is_valid()
	assert still_valid.case_name.equals(b.case_name)
	still_valid.destroy()

	// Atomic overwrite: valid new baseline replaces existing file cleanly
	mut b2 := from_report(&rep, wall, .summary_only) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		b2.destroy()
	}
	save_file(path, &b2) or {
		errors.destroy_error(err)
		assert false
		return
	}
	mut loaded2 := load_file(path) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		loaded2.destroy()
	}
	assert loaded2.is_valid()
	assert loaded2.storage_policy == .summary_only

	// Clean up test file
	_ = unsafe { C.bench_baseline_remove_file(&char(path.str)) }
}

fn test_format_json_and_regression_json_and_atomicity() {
	// Maximal 64-byte label with quotes and backslashes
	max_lbl := '"\\a"\\a"\\a"\\a"\\a"\\a"\\a"\\a"\\a"\\a"\\a"\\a"\\a"\\a"\\a"\\a"\\a"\\a"\\a"\\a"\\a!'
	assert max_lbl.len == 64

	mut base_rep, _ := make_test_report(max_lbl, 200, 64, false, false) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		base_rep.destroy()
	}
	mut cand_rep, _ := make_test_report('cand', 100, 32, false, false) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		cand_rep.destroy()
	}

	// Test Z, -00:00, and +02:00 timestamps
	ts_list := [
		'2026-01-01T00:00:00Z',
		'2026-01-01T00:00:00-00:00',
		'2026-06-15T10:20:30.5+02:00',
	]!
	for ts_str in ts_list {
		ts := clock.parse(ts_str) or {
			errors.destroy_error(err)
			assert false
			return
		}
		mut b := from_report(&base_rep, ts, .summary_only) or {
			errors.destroy_error(err)
			assert false
			return
		}
		defer {
			b.destroy()
		}

		// Sentinel buffer too small -> untouched
		mut small := []u8{len: 10, cap: 10, init: 0xAA}
		defer {
			unsafe { small.free() }
		}
		if _ := format_json_into(&b, mut small) {
			assert false
		} else {
			assert err.code() == err_buffer_too_small
			errors.destroy_error(err)
		}
		for ch in small {
			assert ch == 0xAA
		}

		mut buf := []u8{len: 8192, cap: 8192}
		defer {
			unsafe { buf.free() }
		}
		n := format_json_into(&b, mut buf) or {
			errors.destroy_error(err)
			assert false
			return
		}
		json_str := unsafe { tos(&buf[0], n) }
		$if gcboehm ? {
			parsed := json2.decode[json2.Any](json_str) or {
				errors.destroy_error(err)
				assert false
				return
			}
			_ = parsed
		}
		assert json_str.len == n && json_str[0] == `{` && json_str[n - 1] == `}`
	}

	// Unformattable year > 9999 -> err_invalid_config
	bad_ts := clock.new_timestamp(300_000_000_000, 0, 0, .utc_z, 0, .manual) or {
		errors.destroy_error(err)
		assert false
		return
	}
	mut b_bad_ts := from_report(&base_rep, bad_ts, .summary_only) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		b_bad_ts.destroy()
	}
	mut bad_buf := []u8{len: 8192, cap: 8192, init: 0x55}
	defer {
		unsafe { bad_buf.free() }
	}
	if _ := format_json_into(&b_bad_ts, mut bad_buf) {
		assert false
	} else {
		assert err.code() == err_invalid_config
		errors.destroy_error(err)
	}
	assert bad_buf[0] == 0x55

	// Regression JSON + json2.decode verification
	seed := check.new_seed(13, 1, .xoshiro256ss_v1) or {
		errors.destroy_error(err)
		assert false
		return
	}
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
	reg_rep := bench.compare(&base_rep, &cand_rep, cmp_cfg) or {
		errors.destroy_error(err)
		assert false
		return
	}
	mut reg_buf := []u8{len: 16384, cap: 16384}
	defer {
		unsafe { reg_buf.free() }
	}
	rn := format_regression_json_into(&reg_rep, mut reg_buf) or {
		errors.destroy_error(err)
		assert false
		return
	}
	reg_str := unsafe { tos(&reg_buf[0], rn) }
	$if gcboehm ? {
		reg_parsed := json2.decode[json2.Any](reg_str) or {
			errors.destroy_error(err)
			assert false
			return
		}
		reg_map := reg_parsed.as_map()
		stats_val := reg_map['stats'] or {
			assert false
			return
		}
		stats_map := stats_val.as_map()
		welch_val := stats_map['welch'] or {
			assert false
			return
		}
		mw_val := stats_map['mann_whitney'] or {
			assert false
			return
		}
		assert welch_val is json2.Null
		assert mw_val is json2.Null
	}
	assert reg_str.len == rn && reg_str[0] == `{` && reg_str[rn - 1] == `}`

	// Under .conservative_all, both welch and mann_whitney are non-null with exact values
	all_cfg := bench.BenchCompareConfig{
		metric:          .ns_per_op
		analysis:        analysis.CompareConfig{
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
		env_policy:      .strict_identical
		quality_policy:  .require_digest_match
		mismatch_policy: .fail_error
	}
	all_rep := bench.compare(&base_rep, &cand_rep, all_cfg) or {
		errors.destroy_error(err)
		assert false
		return
	}
	mut all_buf := []u8{len: 16384, cap: 16384}
	defer {
		unsafe { all_buf.free() }
	}
	an := format_regression_json_into(&all_rep, mut all_buf) or {
		errors.destroy_error(err)
		assert false
		return
	}
	all_str := unsafe { tos(&all_buf[0], an) }
	$if gcboehm ? {
		all_parsed := json2.decode[json2.Any](all_str) or {
			errors.destroy_error(err)
			assert false
			return
		}
		all_map := all_parsed.as_map()
		all_stats := (all_map['stats'] or {
			assert false
			return
		}).as_map()
		w_val := all_stats['welch'] or {
			assert false
			return
		}
		m_val := all_stats['mann_whitney'] or {
			assert false
			return
		}
		assert w_val !is json2.Null
		assert m_val !is json2.Null
		w_map := w_val.as_map()
		m_map := m_val.as_map()
		assert math.f64_bits((w_map['p_value'] or { json2.Any(-1.0) }).f64()) == math.f64_bits(all_rep.stats.welch.p_value)
		assert math.f64_bits((m_map['u_stat'] or { json2.Any(-1.0) }).f64()) == math.f64_bits(all_rep.stats.mann_whitney.u_stat)
		assert math.f64_bits((m_map['p_value'] or { json2.Any(-1.0) }).f64()) == math.f64_bits(all_rep.stats.mann_whitney.p_value)
	}
	assert all_str.len == an && all_str[0] == `{` && all_str[an - 1] == `}`
}

fn test_file_io_empty_and_interior_nul_paths_rejected() {
	mut rep, wall := make_test_report('nul.case', 100, 0, false, false) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		rep.destroy()
	}
	mut b := from_report(&rep, wall, .summary_only) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		b.destroy()
	}

	if _ := save_file('', &b) {
		assert false
	} else {
		assert err.code() == err_invalid_config
		errors.destroy_error(err)
	}
	if mut r := load_file('') {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_invalid_config
		errors.destroy_error(err)
	}
	nul_path := '.build/test_baseline/bad\x00name.rbnch'
	if _ := save_file(nul_path, &b) {
		assert false
	} else {
		assert err.code() == err_invalid_config
		errors.destroy_error(err)
	}
	if mut r := load_file(nul_path) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_invalid_config
		errors.destroy_error(err)
	}
}
