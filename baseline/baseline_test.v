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

fn test_decode_rejects_inconsistent_summary_and_protocol_metadata() {
	mut rep, wall := make_test_report('meta.case', 100, 0, false, false) or {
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

	// Summary starts at sz - wire_trailer_len - wire_summary_len for summary_only without alloc.
	sum_off := sz - wire_trailer_len - wire_summary_len

	// 1. outlier_policy == .none with total_outliers > 0 -> err_corrupt_baseline
	mut bad_out := base_wire.clone()
	bad_out[sum_off + 5] = u8(int(analysis.OutlierPolicy.none))
	put_u32_le(mut bad_out, sum_off + 7 + 152, u32(1)) // low_mild_outliers = 1
	put_u32_le(mut bad_out, sum_off + 7 + 152 + 16, u32(1)) // total_outliers = 1
	recompute_crc(mut bad_out)
	if mut r := decode(bad_out) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_corrupt_baseline
		errors.destroy_error(err)
	}
	unsafe { bad_out.free() }

	// 2. count == 1 (!has_dispersion) with non-zero variance, std_dev, or std_err -> err_corrupt_baseline
	disp_offsets := [24, 32, 40]!
	mut bad_disp := []u8{len: sz, cap: sz}
	defer {
		unsafe { bad_disp.free() }
	}
	for doff in disp_offsets {
		for k := 0; k < sz; k++ {
			bad_disp[k] = base_wire[k]
		}
		put_u32_le(mut bad_disp, sum_off, u32(1)) // count = 1
		bad_disp[sum_off + 6] = u8(0) // has_dispersion = false, cv_valid = false
		put_f64_le(mut bad_disp, sum_off + 7 + doff, 4.0)
		recompute_crc(mut bad_disp)
		if mut r := decode(bad_disp) {
			r.destroy()
			assert false
		} else {
			assert err.code() == err_corrupt_baseline
			errors.destroy_error(err)
		}
	}

	// 3. !cv_valid with non-zero cv -> err_corrupt_baseline
	mut bad_cv := base_wire.clone()
	bad_cv[sum_off + 6] = summary_flag_has_dispersion // cv_valid = false
	put_f64_le(mut bad_cv, sum_off + 7 + 144, 0.25) // cv = 0.25
	recompute_crc(mut bad_cv)
	if mut r := decode(bad_cv) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_corrupt_baseline
		errors.destroy_error(err)
	}
	unsafe { bad_cv.free() }

	// 4. calibrated_iters == 0 -> err_corrupt_baseline
	// Run counters (40B) + QualityObservation (16B) immediately precede ns_per_op_summary.
	run_off := sum_off - 16 - 40
	mut bad_cal := base_wire.clone()
	put_u64_le(mut bad_cal, run_off + 8, u64(0))
	recompute_crc(mut bad_cal)
	if mut r := decode(bad_cal) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_corrupt_baseline
		errors.destroy_error(err)
	}
	unsafe { bad_cal.free() }

	// 5. has_overhead flag cleared while overhead_policy == .measure_only -> err_corrupt_baseline
	mut bad_oh := base_wire.clone()
	put_u32_le(mut bad_oh, 10, get_u32_le(bad_oh, 10) & ~flag_has_overhead)
	put_u64_le(mut bad_oh, run_off + 16, u64(0))
	recompute_crc(mut bad_oh)
	if mut r := decode(bad_oh) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_corrupt_baseline
		errors.destroy_error(err)
	}
	unsafe { bad_oh.free() }

	// 6. !quality_has_score with non-finite NaN score payload -> err_corrupt_baseline
	qual_off := sum_off - 16
	mut bad_q := base_wire.clone()
	put_u32_le(mut bad_q, 10, get_u32_le(bad_q, 10) & ~flag_quality_has_score)
	put_f64_le(mut bad_q, qual_off + 8, math.nan())
	recompute_crc(mut bad_q)
	if mut r := decode(bad_q) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_corrupt_baseline
		errors.destroy_error(err)
	}
	unsafe { bad_q.free() }

	// 7. !quality_has_score with finite non-zero score, and !quality_has_digest with non-zero digest -> err_corrupt_baseline
	mut bad_q_fin := base_wire.clone()
	put_u32_le(mut bad_q_fin, 10, get_u32_le(bad_q_fin, 10) & ~flag_quality_has_score)
	put_f64_le(mut bad_q_fin, qual_off + 8, 1.25)
	recompute_crc(mut bad_q_fin)
	if mut r := decode(bad_q_fin) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_corrupt_baseline
		errors.destroy_error(err)
	}
	unsafe { bad_q_fin.free() }

	mut bad_q_dig := base_wire.clone()
	put_u32_le(mut bad_q_dig, 10, get_u32_le(bad_q_dig, 10) & ~flag_quality_has_digest)
	put_u64_le(mut bad_q_dig, qual_off, u64(0x1234))
	recompute_crc(mut bad_q_dig)
	if mut r := decode(bad_q_dig) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_corrupt_baseline
		errors.destroy_error(err)
	}
	unsafe { bad_q_dig.free() }

	// 8. Constant summary (min == max) with non-zero variance, cv, Tukey outliers, or mismatched iqr -> err_corrupt_baseline
	mut bad_const_var := base_wire.clone()
	put_f64_le(mut bad_const_var, sum_off + 7 + 24, 4.0) // variance = 4.0, std_dev = 0.0
	recompute_crc(mut bad_const_var)
	if mut r := decode(bad_const_var) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_corrupt_baseline
		errors.destroy_error(err)
	}
	unsafe { bad_const_var.free() }

	mut bad_const_cv := base_wire.clone()
	bad_const_cv[sum_off + 6] = summary_flag_has_dispersion | summary_flag_cv_valid
	put_f64_le(mut bad_const_cv, sum_off + 7 + 144, 0.25) // cv = 0.25 on constant summary
	recompute_crc(mut bad_const_cv)
	if mut r := decode(bad_const_cv) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_corrupt_baseline
		errors.destroy_error(err)
	}
	unsafe { bad_const_cv.free() }

	mut bad_const_out := base_wire.clone()
	put_u32_le(mut bad_const_out, sum_off + 7 + 152, u32(1)) // low_mild = 1 on constant summary
	put_u32_le(mut bad_const_out, sum_off + 7 + 152 + 16, u32(1)) // total_outliers = 1
	recompute_crc(mut bad_const_out)
	if mut r := decode(bad_const_out) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_corrupt_baseline
		errors.destroy_error(err)
	}
	unsafe { bad_const_out.free() }

	// Non-constant summary (min < max): verify iqr != p75 - p25 and inconsistent zero dispersion checks independently.
	mut bad_iqr := base_wire.clone()
	put_f64_le(mut bad_iqr, sum_off + 7 + 8, 60.0) // max = 60.0 > min = 50.0 (non-constant)
	put_f64_le(mut bad_iqr, sum_off + 7 + 120, 60.0) // p999 = 60.0
	put_f64_le(mut bad_iqr, sum_off + 7 + 128, 100.0) // iqr = 100.0 while p75 == p25 == 50.0
	recompute_crc(mut bad_iqr)
	if mut r := decode(bad_iqr) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_corrupt_baseline
		errors.destroy_error(err)
	}
	unsafe { bad_iqr.free() }

	mut bad_zdisp := base_wire.clone()
	put_f64_le(mut bad_zdisp, sum_off + 7 + 8, 60.0) // max = 60.0 (non-constant)
	put_f64_le(mut bad_zdisp, sum_off + 7 + 120, 60.0) // p999 = 60.0
	put_f64_le(mut bad_zdisp, sum_off + 7 + 24, 4.0) // variance = 4.0 while std_dev == 0.0
	recompute_crc(mut bad_zdisp)
	if mut r := decode(bad_zdisp) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_corrupt_baseline
		errors.destroy_error(err)
	}
	unsafe { bad_zdisp.free() }

	// Non-constant summary with all-zero variance/std_dev/std_err/cv -> err_corrupt_baseline (below spread lower bound)
	mut bad_all_zero_disp := base_wire.clone()
	put_f64_le(mut bad_all_zero_disp, sum_off + 7 + 8, 60.0) // max = 60.0 > min = 50.0
	put_f64_le(mut bad_all_zero_disp, sum_off + 7 + 120, 60.0) // p999 = 60.0
	recompute_crc(mut bad_all_zero_disp)
	if mut r := decode(bad_all_zero_disp) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_corrupt_baseline
		errors.destroy_error(err)
	}
	unsafe { bad_all_zero_disp.free() }

	// Non-constant summary with non-zero variance = 4.0, std_dev = 3.0 (!= sqrt(4)), std_err = 1.0 -> err_corrupt_baseline
	mut bad_sd := base_wire.clone()
	put_f64_le(mut bad_sd, sum_off + 7 + 8, 60.0)
	put_f64_le(mut bad_sd, sum_off + 7 + 120, 60.0)
	put_f64_le(mut bad_sd, sum_off + 7 + 24, 4.0)
	put_f64_le(mut bad_sd, sum_off + 7 + 32, 3.0)
	put_f64_le(mut bad_sd, sum_off + 7 + 40, 1.0)
	recompute_crc(mut bad_sd)
	if mut r := decode(bad_sd) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_corrupt_baseline
		errors.destroy_error(err)
	}
	unsafe { bad_sd.free() }

	// 9. quality_policy == .require_pass with checked == false, passed == false -> err_corrupt_baseline
	mut bad_qpol := base_wire.clone()
	put_u32_le(mut bad_qpol, 10, get_u32_le(bad_qpol, 10) & ~(flag_quality_checked | flag_quality_passed))
	recompute_crc(mut bad_qpol)
	if mut r := decode(bad_qpol) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_corrupt_baseline
		errors.destroy_error(err)
	}
	unsafe { bad_qpol.free() }

	// 10. warmup_policy == .fixed_iters with warmup_iters == 0 -> err_corrupt_baseline
	mut bad_warm := base_wire.clone()
	put_u64_le(mut bad_warm, run_off, u64(0))
	recompute_crc(mut bad_warm)
	if mut r := decode(bad_warm) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_corrupt_baseline
		errors.destroy_error(err)
	}
	unsafe { bad_warm.free() }

	// 11. !has_overhead with overhead_ns != 0, and has_alloc_summary mismatch -> err_corrupt_baseline
	// Protocol byte offsets: proto sits immediately before FunctionalUnit (40B + 1B len + 2B 'op') + run (40B) + quality (16B).
	proto_off := run_off - (40 + 1 + 2) - 6
	mut bad_oh_nz := base_wire.clone()
	bad_oh_nz[proto_off + 2] = u8(int(bench.OverheadPolicy.disabled))
	put_u32_le(mut bad_oh_nz, 10, get_u32_le(bad_oh_nz, 10) & ~flag_has_overhead)
	put_u64_le(mut bad_oh_nz, run_off + 16, u64(42)) // non-zero overhead_ns with disabled overhead
	recompute_crc(mut bad_oh_nz)
	if mut r := decode(bad_oh_nz) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_corrupt_baseline
		errors.destroy_error(err)
	}
	unsafe { bad_oh_nz.free() }

	mut bad_alloc_pol := base_wire.clone()
	bad_alloc_pol[proto_off + 5] = u8(int(bench.AllocUsagePolicy.attach_tracker)) // policy says attached, flag says absent
	recompute_crc(mut bad_alloc_pol)
	if mut r := decode(bad_alloc_pol) {
		r.destroy()
		assert false
	} else {
		assert err.code() == err_corrupt_baseline
		errors.destroy_error(err)
	}
	unsafe { bad_alloc_pol.free() }

	mut rep_no_oh, _ := make_test_report('meta.noalloc', 100, 0, false, false) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		rep_no_oh.destroy()
	}
	mut b_no_oh := from_report(&rep_no_oh, wall, .summary_only) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		b_no_oh.destroy()
	}
	// Encode-side rejections (validate_for_encode leaves dst untouched)
	mut dst_guard := []u8{len: sz, cap: sz, init: u8(0x5a)}
	defer {
		unsafe { dst_guard.free() }
	}
	bad_enc_cases := [
		Baseline{
			...b_no_oh
			calibrated_iters_per_sample: 0
		},
		Baseline{
			...b_no_oh
			warmup_iters_executed: 0
		},
		Baseline{
			...b_no_oh
			has_overhead: false
		},
		Baseline{
			...b_no_oh
			protocol: bench.RunProtocol{
				...b_no_oh.protocol
				alloc_policy: .attach_tracker
			}
		},
		Baseline{
			...b_no_oh
			quality: bench.QualityObservation{
				checked: true
				passed:  true
				score:   1.5
			}
		},
		Baseline{
			...b_no_oh
			quality: bench.QualityObservation{
				checked:       true
				passed:        true
				output_digest: 0xdead
			}
		},
		Baseline{
			...b_no_oh
			quality: bench.QualityObservation{
				checked: false
				passed:  false
			}
		},
		Baseline{
			...b_no_oh
			ns_per_op_summary: analysis.DistributionSummary{
				...b_no_oh.ns_per_op_summary
				std_dev: 1.0
			}
		},
		Baseline{
			...b_no_oh
			ns_per_op_summary: analysis.DistributionSummary{
				...b_no_oh.ns_per_op_summary
				iqr: 10.0
			}
		},
	]!
	for bad_enc in bad_enc_cases {
		if _ := bad_enc.encode_into(mut dst_guard) {
			assert false
		} else {
			assert err.code() == err_invalid_config
			errors.destroy_error(err)
		}
	}
	for byte in dst_guard {
		assert byte == u8(0x5a)
	}
}

fn test_save_file_does_not_clobber_unrelated_dot_tmp() {
	mut rep, wall := make_test_report('tmp.safe', 100, 0, false, false) or {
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
	path := '.build/test_baseline/keep_tmp_target.rbnch'
	unrelated_tmp := '.build/test_baseline/keep_tmp_target.rbnch.tmp'
	ensure_parent_dirs(path) or {
		errors.destroy_error(err)
		assert false
		return
	}
	// Pre-populate unrelated <path>.tmp with distinct sentinel bytes.
	mut sentinel := [u8(`S`), `E`, `N`, `T`, `I`, `N`, `E`, `L`]
	defer {
		unsafe { sentinel.free() }
	}
	mut c_unrel := alloc_c_path(unrelated_tmp) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		unsafe { c_unrel.free() }
	}
	mut c_seed := alloc_c_path('.build/test_baseline/keep_tmp_seed') or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		unsafe { c_seed.free() }
	}
	_ = unsafe { C.bench_baseline_remove_file(&char(&c_unrel[0])) }
	_ = unsafe { C.bench_baseline_remove_file(&char(&c_seed[0])) }
	rc_w := unsafe {
		C.bench_baseline_write_atomic(&char(&c_unrel[0]), &char(&c_seed[0]), &sentinel[0],
			u64(sentinel.len))
	}
	assert rc_w == bench_io_ok

	// save_file(path, &b) must succeed WITHOUT modifying or deleting unrelated_tmp!
	save_file(path, &b) or {
		errors.destroy_error(err)
		assert false
		return
	}
	mut verify_buf := []u8{len: 64, cap: 64}
	defer {
		unsafe { verify_buf.free() }
	}
	mut out_len := u64(0)
	rc_r := unsafe {
		C.bench_baseline_read_file(&char(&c_unrel[0]), &verify_buf[0], u64(64), &out_len)
	}
	assert rc_r == bench_io_ok
	assert out_len == u64(sentinel.len)
	for i := 0; i < sentinel.len; i++ {
		assert verify_buf[i] == sentinel[i]
	}
	mut loaded := load_file(path) or {
		errors.destroy_error(err)
		assert false
		return
	}
	loaded.destroy()
	_ = unsafe { C.bench_baseline_remove_file(&char(path.str)) }
	_ = unsafe { C.bench_baseline_remove_file(&char(&c_unrel[0])) }

	// Verify actual generated staging-file collision retries on BENCH_IO_EXISTS without clobbering.
	pid := C.bench_baseline_pid()
	cur_seq := C.bench_baseline_next_seq()
	dir_len := parent_prefix_len(path)
	mut collide_path := []u8{len: dir_len + 64, cap: dir_len + 64}
	defer {
		unsafe { collide_path.free() }
	}
	write_c_tmp_path(path, dir_len, pid, cur_seq + 1, 0, mut collide_path)
	_ = unsafe { C.bench_baseline_remove_file(&char(&collide_path[0])) }
	_ = unsafe { C.bench_baseline_remove_file(&char(&c_seed[0])) }
	rc_col := unsafe {
		C.bench_baseline_write_atomic(&char(&collide_path[0]), &char(&c_seed[0]), &sentinel[0],
			u64(sentinel.len))
	}
	assert rc_col == bench_io_ok

	save_file(path, &b) or {
		errors.destroy_error(err)
		assert false
		return
	}
	// Verify retry actually consumed at least 2 sequence numbers (attempt 0 collided, attempt 1 succeeded).
	after_seq := C.bench_baseline_next_seq()
	assert after_seq >= cur_seq + 3
	mut col_len := u64(0)
	rc_col_r := unsafe {
		C.bench_baseline_read_file(&char(&collide_path[0]), &verify_buf[0], u64(64), &col_len)
	}
	assert rc_col_r == bench_io_ok && col_len == u64(sentinel.len)
	for i := 0; i < sentinel.len; i++ {
		assert verify_buf[i] == sentinel[i]
	}
	_ = unsafe { C.bench_baseline_remove_file(&char(path.str)) }
	_ = unsafe { C.bench_baseline_remove_file(&char(&collide_path[0])) }

	// Reserved staging prefix target rejected case-insensitively (prevents Windows/macOS staging aliasing).
	if _ := save_file('.build/test_baseline/.rbnch-tmp.1.1.0', &b) {
		assert false
	} else {
		assert err.code() == err_invalid_config
		errors.destroy_error(err)
	}
	if _ := save_file('.build/test_baseline/.RBNCH-TMP.1.1.0', &b) {
		assert false
	} else {
		assert err.code() == err_invalid_config
		errors.destroy_error(err)
	}

	// Verify wire summary checks:
	// (a) [3u, 4u] subnormal underflow passes summary_wire_error,
	// (b) forged [1e-310, 2e-310, 3e-310] with all-zero dispersion is rejected,
	// (c) v0.4.0 Welford tight pair [1e6, 1e6 + 1] remains wire-compatible.
	u_sub := math.ldexp(1.0, -1074)
	sub_pair := [3.0 * u_sub, 4.0 * u_sub]
	defer {
		unsafe { sub_pair.free() }
	}
	sub_sum := analysis.summarize(sub_pair, analysis.SummaryConfig{
		quantile_method: .linear_r7
		outlier_policy:  .none
		trim_fraction:   0.0
	}) or { panic(err) }
	assert summary_wire_error(sub_sum) == ''

	// Legacy v0.4.0 Welford on [1e-310, 2e-310, 3e-310] underflows variance/std_dev/std_err to 0.0
	// (indistinguishable on wire from legacy output) and is accepted; forged non-zero tiny std_dev,
	// impossible variance/std_dev above Popoviciu, and forged zero dispersion above subnormal range fail closed.
	legacy_tiny_zero := analysis.DistributionSummary{
		count:           3
		min:             1e-310
		max:             3e-310
		mean:            2e-310
		has_dispersion:  true
		trimmed_mean:    2e-310
		p05:             1.1e-310
		p25:             1.5e-310
		p50:             2e-310
		p75:             2.5e-310
		p90:             2.8e-310
		p95:             2.9e-310
		p99:             2.98e-310
		p999:            2.998e-310
		iqr:             2.5e-310 - 1.5e-310
		mad:             1e-310
		cv_valid:        true
		quantile_method: .linear_r7
		outlier_policy:  .none
		valid:           true
	}
	assert summary_wire_error(legacy_tiny_zero) == ''
	forged_tiny_below := analysis.DistributionSummary{
		...legacy_tiny_zero
		std_dev:  1e-311
		std_err:  1e-311 / math.sqrt(3.0)
		cv:       1e-311 / 2e-310
		cv_valid: true
	}
	assert summary_wire_error(forged_tiny_below) != ''
	forged_tiny_huge := analysis.DistributionSummary{
		...legacy_tiny_zero
		std_dev:  1e-165
		std_err:  1e-165 / math.sqrt(3.0)
		cv:       1e-165 / 2e-310
		cv_valid: true
	}
	assert summary_wire_error(forged_tiny_huge) != ''
	forged_tiny_u := analysis.DistributionSummary{
		...legacy_tiny_zero
		variance: math.ldexp(1.0, -1074)
		std_dev:  math.ldexp(1.0, -537)
		std_err:  math.ldexp(1.0, -537) / math.sqrt(3.0)
		cv:       math.ldexp(1.0, -537) / 2e-310
		cv_valid: true
	}
	assert summary_wire_error(forged_tiny_u) != ''
	z537 := math.ldexp(1.0, -537)
	forged_zero_above_sub := analysis.DistributionSummary{
		count:           3
		min:             2.0 * z537
		max:             6.0 * z537
		mean:            4.0 * z537
		has_dispersion:  true
		trimmed_mean:    4.0 * z537
		p05:             2.2 * z537
		p25:             3.0 * z537
		p50:             4.0 * z537
		p75:             5.0 * z537
		p90:             5.6 * z537
		p95:             5.8 * z537
		p99:             5.96 * z537
		p999:            5.996 * z537
		iqr:             (5.0 * z537) - (3.0 * z537)
		mad:             2.0 * z537
		quantile_method: .linear_r7
		outlier_policy:  .none
		valid:           true
	}
	assert summary_wire_error(forged_zero_above_sub) != ''

	welford_sd := math.sqrt(0.5) * (1.0 - 1e-9)
	welford_v040 := analysis.DistributionSummary{
		count:           2
		min:             1e6
		max:             1e6 + 1.0
		mean:            1e6 + 0.5
		has_dispersion:  true
		variance:        welford_sd * welford_sd
		std_dev:         welford_sd
		std_err:         welford_sd / math.sqrt(2.0)
		trimmed_mean:    1e6 + 0.5
		p05:             1e6 + 0.05
		p25:             1e6 + 0.25
		p50:             1e6 + 0.5
		p75:             1e6 + 0.75
		p90:             1e6 + 0.9
		p95:             1e6 + 0.95
		p99:             1e6 + 0.99
		p999:            1e6 + 0.999
		iqr:             (1e6 + 0.75) - (1e6 + 0.25)
		mad:             0.5
		cv:              welford_sd / (1e6 + 0.5)
		cv_valid:        true
		quantile_method: .linear_r7
		outlier_policy:  .none
		valid:           true
	}
	assert summary_wire_error(welford_v040) == ''

	// Adv-R6 MED #2: v0.4.0 Welford tight pair [2^52, 2^52 + 47] (var = 1081, sd = 32.87856) remains compatible.
	p52 := math.ldexp(1.0, 52)
	w52_sd := math.sqrt(1081.0)
	welford_2_52 := analysis.DistributionSummary{
		count:           2
		min:             p52
		max:             p52 + 47.0
		mean:            p52 + 24.0
		has_dispersion:  true
		variance:        1081.0
		std_dev:         w52_sd
		std_err:         w52_sd / math.sqrt(2.0)
		trimmed_mean:    p52 + 24.0
		p05:             p52 + 2.35
		p25:             p52 + 11.75
		p50:             p52 + 23.5
		p75:             p52 + 35.25
		p90:             p52 + 42.3
		p95:             p52 + 44.65
		p99:             p52 + 46.53
		p999:            p52 + 46.953
		iqr:             (p52 + 35.25) - (p52 + 11.75)
		mad:             23.5
		cv:              w52_sd / (p52 + 24.0)
		cv_valid:        true
		quantile_method: .linear_r7
		outlier_policy:  .none
		valid:           true
	}
	assert summary_wire_error(welford_2_52) == ''

	// Adv-R6 MED #3: forged variance = 1e-26 and std_err = 1e-13 on [1e-310, 2e-310, 3e-310] rejected by relative tolerance.
	tiny_triple := [1e-310, 2e-310, 3e-310]
	defer {
		unsafe { tiny_triple.free() }
	}
	tiny_ok := analysis.summarize(tiny_triple, analysis.SummaryConfig{
		quantile_method: .linear_r7
		outlier_policy:  .none
		trim_fraction:   0.0
	}) or { panic(err) }
	assert summary_wire_error(tiny_ok) == ''
	forged_tiny_var := analysis.DistributionSummary{
		...tiny_ok
		variance: 1e-26
		std_err:  1e-13
	}
	assert summary_wire_error(forged_tiny_var) != ''
	forged_tiny_se := analysis.DistributionSummary{
		...tiny_ok
		std_err: 1e-13
	}
	assert summary_wire_error(forged_tiny_se) != ''

	// Rev-R7 MED-1 & Adv-R7 MED #1: subnormal variance summaries ([1e-158..3e-158], [0, 3e-162]) pass,
	// while forged zero variance on [2^-536, 2*2^-536, 3*2^-536] (true variance 4u) is rejected.
	sub_v1 := [1e-158, 2e-158, 3e-158]
	sub_v2 := [0.0, 3e-162]
	x536 := math.ldexp(1.0, -536)
	sub_v3 := [x536, 2.0 * x536, 3.0 * x536]
	defer {
		unsafe {
			sub_v1.free()
			sub_v2.free()
			sub_v3.free()
		}
	}
	sv1 := analysis.summarize(sub_v1, analysis.SummaryConfig{
		quantile_method: .linear_r7
		outlier_policy:  .none
		trim_fraction:   0.0
	}) or { panic(err) }
	sv2 := analysis.summarize(sub_v2, analysis.SummaryConfig{
		quantile_method: .linear_r7
		outlier_policy:  .none
		trim_fraction:   0.0
	}) or { panic(err) }
	sv3 := analysis.summarize(sub_v3, analysis.SummaryConfig{
		quantile_method: .linear_r7
		outlier_policy:  .none
		trim_fraction:   0.0
	}) or { panic(err) }
	assert summary_wire_error(sv1) == ''
	assert summary_wire_error(sv2) == ''
	assert summary_wire_error(sv3) == ''
	forged_zero_v3 := analysis.DistributionSummary{
		...sv3
		variance: 0.0
	}
	assert summary_wire_error(forged_zero_v3) != ''

	// Adv-R7 MED #2: tight-range [2^52, 2^52 + 47] rejects forged inflated SD = 1e9 via Popoviciu upper bound.
	forged_huge_sd := analysis.DistributionSummary{
		...welford_2_52
		variance: 1e18
		std_dev:  1e9
		std_err:  1e9 / math.sqrt(2.0)
		cv:       1e9 / (p52 + 24.0)
	}
	assert summary_wire_error(forged_huge_sd) != ''

	// Adv-R8 MED #2 & Adv-R9 MED: [2^52, 2^52 + 47] rejects forged zero or SD=1 dispersion,
	// and [2^52, 2^52 + 4] rejects forged all-zero dispersion.
	forged_zero_52 := analysis.DistributionSummary{
		...welford_2_52
		variance: 0.0
		std_dev:  0.0
		std_err:  0.0
		cv:       0.0
		cv_valid: false
	}
	assert summary_wire_error(forged_zero_52) != ''
	forged_sd1_52 := analysis.DistributionSummary{
		...welford_2_52
		variance: 1.0
		std_dev:  1.0
		std_err:  1.0 / math.sqrt(2.0)
		cv:       1.0 / (p52 + 24.0)
		cv_valid: true
	}
	assert summary_wire_error(forged_sd1_52) != ''
	forged_zero_4 := analysis.DistributionSummary{
		...welford_2_52
		max:          p52 + 4.0
		mean:         p52 + 2.0
		trimmed_mean: p52 + 2.0
		variance:     0.0
		std_dev:      0.0
		std_err:      0.0
		p05:          p52
		p25:          p52 + 1.0
		p50:          p52 + 2.0
		p75:          p52 + 3.0
		p90:          p52 + 4.0
		p95:          p52 + 4.0
		p99:          p52 + 4.0
		p999:         p52 + 4.0
		iqr:          (p52 + 3.0) - (p52 + 1.0)
		mad:          2.0
		cv:           0.0
		cv_valid:     false
	}
	assert summary_wire_error(forged_zero_4) != ''
	// Adv-Final MED: [2^52, 2^52 + 4] n == 2 also rejects forged SD = 1.0 (exact/Welford variance == 8).
	forged_sd1_4 := analysis.DistributionSummary{
		...forged_zero_4
		variance: 1.0
		std_dev:  1.0
		std_err:  1.0 / math.sqrt(2.0)
		cv:       1.0 / (p52 + 2.0)
		cv_valid: true
	}
	assert summary_wire_error(forged_sd1_4) != ''
	// Adv-Signoff MED: [2^52, 2^52 + 4] n == 2 also rejects forged inflated SD = 5.0 (closed-form ceiling ~3.19).
	forged_sd5_4 := analysis.DistributionSummary{
		...forged_zero_4
		variance: 25.0
		std_dev:  5.0
		std_err:  5.0 / math.sqrt(2.0)
		cv:       5.0 / (p52 + 2.0)
		cv_valid: true
	}
	assert summary_wire_error(forged_sd5_4) != ''

	// Adv-R10 MED: power-of-two binade boundary [2^53 - 4, 2^53] uses downward ULP (1.0) -> forged zero rejected.
	p53 := math.ldexp(1.0, 53)
	forged_binade := analysis.DistributionSummary{
		...forged_zero_4
		min:          p53 - 4.0
		max:          p53
		mean:         p53 - 2.0
		trimmed_mean: p53 - 2.0
		p05:          p53 - 4.0
		p25:          p53 - 3.0
		p50:          p53 - 2.0
		p75:          p53 - 1.0
		p90:          p53
		p95:          p53
		p99:          p53
		p999:         p53
		iqr:          (p53 - 1.0) - (p53 - 3.0)
	}
	assert summary_wire_error(forged_binade) != ''

	// Adv-R11 MED: binade-straddling [2^53 - 2, 2^53 + 2] (raw_range = 4 == 2 * max_ulp) rejects forged zero.
	forged_straddle := analysis.DistributionSummary{
		...forged_zero_4
		min:          p53 - 2.0
		max:          p53 + 2.0
		mean:         p53
		trimmed_mean: p53
		p05:          p53 - 2.0
		p25:          p53 - 1.0
		p50:          p53
		p75:          p53 + 1.0
		p90:          p53 + 2.0
		p95:          p53 + 2.0
		p99:          p53 + 2.0
		p999:         p53 + 2.0
		iqr:          (p53 + 1.0) - (p53 - 1.0)
	}
	assert summary_wire_error(forged_straddle) != ''

	// Rev-R11 LOW-1: power-of-two s.max == 2^53 legacy Welford [2^53-4, 2^53-3, 2^53-1, 2^53] passes.
	w53_sd := math.sqrt(4.0 / 3.0)
	welford_p53 := analysis.DistributionSummary{
		count:           4
		min:             p53 - 4.0
		max:             p53
		mean:            p53 - 2.0
		has_dispersion:  true
		variance:        4.0 / 3.0
		std_dev:         w53_sd
		std_err:         w53_sd / 2.0
		trimmed_mean:    p53 - 2.0
		p05:             p53 - 4.0
		p25:             p53 - 3.0
		p50:             p53 - 2.0
		p75:             p53 - 1.0
		p90:             p53
		p95:             p53
		p99:             p53
		p999:            p53
		iqr:             (p53 - 1.0) - (p53 - 3.0)
		mad:             1.5
		cv:              w53_sd / (p53 - 2.0)
		cv_valid:        true
		quantile_method: .linear_r7
		outlier_policy:  .none
		valid:           true
	}
	assert summary_wire_error(welford_p53) == ''

	// Rev-R10 LOW-1: 4-sample legacy v0.4.0 Welford [2^52+1, +2, +4, +5] (var = 4/3) passes.
	w4_sd := math.sqrt(4.0 / 3.0)
	welford_4 := analysis.DistributionSummary{
		count:           4
		min:             p52 + 1.0
		max:             p52 + 5.0
		mean:            p52 + 3.0
		has_dispersion:  true
		variance:        4.0 / 3.0
		std_dev:         w4_sd
		std_err:         w4_sd / 2.0
		trimmed_mean:    p52 + 3.0
		p05:             p52 + 1.15
		p25:             p52 + 1.75
		p50:             p52 + 3.0
		p75:             p52 + 4.25
		p90:             p52 + 4.7
		p95:             p52 + 4.85
		p99:             p52 + 4.97
		p999:            p52 + 4.997
		iqr:             (p52 + 4.25) - (p52 + 1.75)
		mad:             1.5
		cv:              w4_sd / (p52 + 3.0)
		cv_valid:        true
		quantile_method: .linear_r7
		outlier_policy:  .none
		valid:           true
	}
	assert summary_wire_error(welford_4) == ''

	// Rev-R12 MED: 6-sample legacy v0.4.0 Welford [2^52+1, +14, +13, +16, +15, +28] (var = 60.6) passes.
	w6_sd := math.sqrt(60.6)
	welford_6 := analysis.DistributionSummary{
		count:           6
		min:             p52 + 1.0
		max:             p52 + 28.0
		mean:            p52 + 16.0
		has_dispersion:  true
		variance:        60.6
		std_dev:         w6_sd
		std_err:         w6_sd / math.sqrt(6.0)
		trimmed_mean:    p52 + 14.5
		p05:             p52 + 4.0
		p25:             p52 + 13.25
		p50:             p52 + 14.5
		p75:             p52 + 15.75
		p90:             p52 + 22.0
		p95:             p52 + 25.0
		p99:             p52 + 27.4
		p999:            p52 + 27.94
		iqr:             (p52 + 15.75) - (p52 + 13.25)
		mad:             1.5
		cv:              w6_sd / (p52 + 16.0)
		cv_valid:        true
		quantile_method: .linear_r7
		outlier_policy:  .none
		valid:           true
	}
	assert summary_wire_error(welford_6) == ''

	// Rev-Final MED: 123-sample 4096-ULP worst-case legacy v0.4.0 Welford (m2 = 8189288) passes.
	w123_var := 8189288.0 / 122.0
	w123_sd := math.sqrt(w123_var)
	welford_123 := analysis.DistributionSummary{
		count:           123
		min:             p52
		max:             p52 + 4096.0
		mean:            p52 + 2048.0
		has_dispersion:  true
		variance:        w123_var
		std_dev:         w123_sd
		std_err:         w123_sd / math.sqrt(123.0)
		trimmed_mean:    p52 + 2048.0
		p05:             p52 + 1975.0
		p25:             p52 + 2010.0
		p50:             p52 + 2048.0
		p75:             p52 + 2075.0
		p90:             p52 + 2082.0
		p95:             p52 + 2084.0
		p99:             p52 + 2086.0
		p999:            p52 + 4096.0
		iqr:             (p52 + 2075.0) - (p52 + 2010.0)
		mad:             30.0
		cv:              w123_sd / (p52 + 2048.0)
		cv_valid:        true
		quantile_method: .linear_r7
		outlier_policy:  .none
		valid:           true
	}
	assert summary_wire_error(welford_123) == ''

	// Stagnated legacy v0.4.0 Welford (64x 2^52 + 192x (2^52 + 32), SD = 27.7671) stays compatible under raw_range cap.
	w256_var := (192.0 * 32.0 * 32.0) / 255.0
	w256_sd := math.sqrt(w256_var)
	welford_stagnated := analysis.DistributionSummary{
		count:           256
		min:             p52
		max:             p52 + 32.0
		mean:            p52
		has_dispersion:  true
		variance:        w256_var
		std_dev:         w256_sd
		std_err:         w256_sd / 16.0
		trimmed_mean:    p52
		p05:             p52
		p25:             p52 + 24.0
		p50:             p52 + 32.0
		p75:             p52 + 32.0
		p90:             p52 + 32.0
		p95:             p52 + 32.0
		p99:             p52 + 32.0
		p999:            p52 + 32.0
		iqr:             (p52 + 32.0) - (p52 + 24.0)
		mad:             0.0
		cv:              w256_sd / p52
		cv_valid:        true
		quantile_method: .linear_r7
		outlier_policy:  .none
		valid:           true
	}
	assert summary_wire_error(welford_stagnated) == ''

	// Adv-Signoff3 MED & Rev-Signoff3 LOW-1: count == 3 on [2^52, 2^52 + 32] rejects forged SD = 36 (> raw_range).
	forged_sd36_3 := analysis.DistributionSummary{
		count:           3
		min:             p52
		max:             p52 + 32.0
		mean:            p52 + 16.0
		has_dispersion:  true
		variance:        1296.0
		std_dev:         36.0
		std_err:         36.0 / math.sqrt(3.0)
		trimmed_mean:    p52 + 16.0
		p05:             p52 + 1.6
		p25:             p52 + 8.0
		p50:             p52 + 16.0
		p75:             p52 + 24.0
		p90:             p52 + 28.8
		p95:             p52 + 30.4
		p99:             p52 + 31.68
		p999:            p52 + 31.968
		iqr:             (p52 + 24.0) - (p52 + 8.0)
		mad:             16.0
		cv:              36.0 / (p52 + 16.0)
		cv_valid:        true
		quantile_method: .linear_r7
		outlier_policy:  .none
		valid:           true
	}
	assert summary_wire_error(forged_sd36_3) != ''
	// Adv-Signoff4 MED: count == 3 on [2^52, 2^52 + 32] also rejects forged SD = 28 (ceiling ~19.53).
	forged_sd28_3 := analysis.DistributionSummary{
		...forged_sd36_3
		variance: 784.0
		std_dev:  28.0
		std_err:  28.0 / math.sqrt(3.0)
		cv:       28.0 / (p52 + 16.0)
	}
	assert summary_wire_error(forged_sd28_3) != ''

	// Adv-Signoff5 MED: legacy Welford [0, 0, 1.5 * 2^-537] (subnormal variance rounds up to 2^-1074, SD = 2^-537) passes.
	sub_hi := 1.5 * math.ldexp(1.0, -537)
	sub_sd := math.ldexp(1.0, -537)
	welford_sub_up := analysis.DistributionSummary{
		count:           3
		min:             0.0
		max:             sub_hi
		mean:            sub_hi / 3.0
		has_dispersion:  true
		variance:        math.ldexp(1.0, -1074)
		std_dev:         sub_sd
		std_err:         sub_sd / math.sqrt(3.0)
		trimmed_mean:    sub_hi / 3.0
		p05:             0.0
		p25:             0.0
		p50:             0.0
		p75:             0.5 * sub_hi
		p90:             0.8 * sub_hi
		p95:             0.9 * sub_hi
		p99:             0.98 * sub_hi
		p999:            0.998 * sub_hi
		iqr:             0.5 * sub_hi
		mad:             0.0
		cv:              sub_sd / (sub_hi / 3.0)
		cv_valid:        true
		quantile_method: .linear_r7
		outlier_policy:  .none
		valid:           true
	}
	assert summary_wire_error(welford_sub_up) == ''

	// Rev-Signoff6 & Adv-Signoff6: symmetric subnormal Welford acceptance & forged rejection.
	u1074 := math.ldexp(1.0, -1074)
	// Legacy Welford [0, 1.625*z] (variance = 1u, SD = z) and [0, z, 2.125*z] (variance = 1u, SD = z) pass.
	welford_pair_dn := analysis.DistributionSummary{
		count:           2
		min:             0.0
		max:             1.625 * sub_sd
		mean:            0.8125 * sub_sd
		has_dispersion:  true
		variance:        u1074
		std_dev:         sub_sd
		std_err:         sub_sd / math.sqrt(2.0)
		trimmed_mean:    0.8125 * sub_sd
		p05:             0.05 * 1.625 * sub_sd
		p25:             0.25 * 1.625 * sub_sd
		p50:             0.5 * 1.625 * sub_sd
		p75:             0.75 * 1.625 * sub_sd
		p90:             0.9 * 1.625 * sub_sd
		p95:             0.95 * 1.625 * sub_sd
		p99:             0.99 * 1.625 * sub_sd
		p999:            0.999 * 1.625 * sub_sd
		iqr:             (0.75 * 1.625 * sub_sd) - (0.25 * 1.625 * sub_sd)
		mad:             0.8125 * sub_sd
		cv:              sub_sd / (0.8125 * sub_sd)
		cv_valid:        true
		quantile_method: .linear_r7
		outlier_policy:  .none
		valid:           true
	}
	assert summary_wire_error(welford_pair_dn) == ''
	welford_tri_dn := analysis.DistributionSummary{
		...welford_sub_up
		max:          2.125 * sub_sd
		mean:         (sub_sd + 2.125 * sub_sd) / 3.0
		trimmed_mean: (sub_sd + 2.125 * sub_sd) / 3.0
		p25:          0.5 * sub_sd
		p50:          sub_sd
		p75:          0.5 * (sub_sd + 2.125 * sub_sd)
		p90:          0.8 * (2.125 * sub_sd - sub_sd) + sub_sd
		p95:          0.9 * (2.125 * sub_sd - sub_sd) + sub_sd
		p99:          0.98 * (2.125 * sub_sd - sub_sd) + sub_sd
		p999:         0.998 * (2.125 * sub_sd - sub_sd) + sub_sd
		iqr:          (0.5 * (sub_sd + 2.125 * sub_sd)) - (0.5 * sub_sd)
		mad:          sub_sd
		cv:           sub_sd / ((sub_sd + 2.125 * sub_sd) / 3.0)
	}
	assert summary_wire_error(welford_tri_dn) == ''
	// Legacy Welford [0, 0, 1.2*z] (underflows to variance = 0, SD = 0) and [0, 1.75*z, 0] (rounds up to 2u) pass.
	welford_sub_zero := analysis.DistributionSummary{
		...welford_sub_up
		max:          1.2 * sub_sd
		mean:         0.4 * sub_sd
		trimmed_mean: 0.4 * sub_sd
		variance:     0.0
		std_dev:      0.0
		std_err:      0.0
		p75:          0.6 * sub_sd
		p90:          0.96 * sub_sd
		p95:          1.08 * sub_sd
		p99:          1.176 * sub_sd
		p999:         1.1976 * sub_sd
		iqr:          0.6 * sub_sd
		cv:           0.0
		cv_valid:     true
	}
	assert summary_wire_error(welford_sub_zero) == ''
	sd_2u := math.sqrt(2.0 * u1074)
	welford_alt_2u := analysis.DistributionSummary{
		...welford_sub_up
		max:          1.75 * sub_sd
		mean:         (1.75 * sub_sd) / 3.0
		trimmed_mean: (1.75 * sub_sd) / 3.0
		variance:     2.0 * u1074
		std_dev:      sd_2u
		std_err:      sd_2u / math.sqrt(3.0)
		p75:          0.5 * 1.75 * sub_sd
		p90:          0.8 * 1.75 * sub_sd
		p95:          0.9 * 1.75 * sub_sd
		p99:          0.98 * 1.75 * sub_sd
		p999:         0.998 * 1.75 * sub_sd
		iqr:          0.5 * 1.75 * sub_sd
		cv:           sd_2u / ((1.75 * sub_sd) / 3.0)
	}
	assert summary_wire_error(welford_alt_2u) == ''
	// Forged [0, z] with impossible variance = 2u, SD = sqrt(2u) fails closed.
	forged_pair_2u := analysis.DistributionSummary{
		...welford_pair_dn
		max:          sub_sd
		mean:         0.5 * sub_sd
		trimmed_mean: 0.5 * sub_sd
		variance:     2.0 * u1074
		std_dev:      sd_2u
		std_err:      sd_2u / math.sqrt(2.0)
		p05:          0.05 * sub_sd
		p25:          0.25 * sub_sd
		p50:          0.5 * sub_sd
		p75:          0.75 * sub_sd
		p90:          0.9 * sub_sd
		p95:          0.95 * sub_sd
		p99:          0.99 * sub_sd
		p999:         0.999 * sub_sd
		iqr:          (0.75 * sub_sd) - (0.25 * sub_sd)
		mad:          0.5 * sub_sd
		cv:           sd_2u / (0.5 * sub_sd)
	}
	assert summary_wire_error(forged_pair_2u) != ''
	// Adv-Signoff7 MED #4: forged [0, 0, 0.75*z] with variance = u, SD = z (every Welford permutation
	// gives 0 variance and exact variance is 0.1875*u) and forged variance = 0 with SD = sqrt(2u) fail closed.
	forged_075z := analysis.DistributionSummary{
		...welford_sub_up
		max:          0.75 * sub_sd
		mean:         0.25 * sub_sd
		trimmed_mean: 0.25 * sub_sd
		variance:     u1074
		std_dev:      sub_sd
		std_err:      sub_sd / math.sqrt(3.0)
		p75:          0.375 * sub_sd
		p90:          0.6 * sub_sd
		p95:          0.675 * sub_sd
		p99:          0.735 * sub_sd
		p999:         0.7485 * sub_sd
		iqr:          0.375 * sub_sd
		cv:           4.0
		cv_valid:     true
	}
	assert summary_wire_error(forged_075z) == 'variance exceeds Popoviciu upper bound'
	forged_zero_var_2u := analysis.DistributionSummary{
		...forged_pair_2u
		variance: 0.0
	}
	assert summary_wire_error(forged_zero_var_2u) == 'std_dev does not match sqrt(variance)'

	// Rev-Signoff8 MED & Adv-Signoff8 MED #3: legacy Welford stagnated-mean pair [2^-485, 2^-485 + 2^-537]
	// (ULP = 2^-537, variance = 2^-1074, SD = 2^-537) passes.
	a485 := math.ldexp(1.0, -485)
	b485 := a485 + sub_sd
	welford_485 := analysis.DistributionSummary{
		count:           2
		min:             a485
		max:             b485
		mean:            a485
		has_dispersion:  true
		variance:        u1074
		std_dev:         sub_sd
		std_err:         sub_sd / math.sqrt(2.0)
		trimmed_mean:    a485
		p05:             a485
		p25:             a485
		p50:             a485
		p75:             b485
		p90:             b485
		p95:             b485
		p99:             b485
		p999:            b485
		iqr:             b485 - a485
		mad:             0.0
		cv:              sub_sd / a485
		cv_valid:        true
		quantile_method: .linear_r7
		outlier_policy:  .none
		valid:           true
	}
	assert summary_wire_error(welford_485) == ''

	// Adv-Signoff8 MED #4: summarize([0, 1.25 * 2^-537]) produces variance = 1u; mutating only variance to 0 fails closed.
	s125_data := [0.0, 1.25 * sub_sd]
	defer {
		unsafe { s125_data.free() }
	}
	s125 := analysis.summarize(s125_data, analysis.SummaryConfig{
		quantile_method: .linear_r7
		outlier_policy:  .none
		trim_fraction:   0.0
	}) or { panic(err) }
	assert s125.variance == u1074
	assert summary_wire_error(s125) == ''
	forged_s125_zero := analysis.DistributionSummary{
		...s125
		variance: 0.0
	}
	assert summary_wire_error(forged_s125_zero) == 'std_dev does not match sqrt(variance)'

	// Rev-R8 LOW-1: [0, 2^-537] (zero-variance underflow) and worst-case Welford [2^52, 2^52 + 1] (sd = 1.0) pass.
	sub_537 := [0.0, math.ldexp(1.0, -537)]
	defer {
		unsafe { sub_537.free() }
	}
	sv537 := analysis.summarize(sub_537, analysis.SummaryConfig{
		quantile_method: .linear_r7
		outlier_policy:  .none
		trim_fraction:   0.0
	}) or { panic(err) }
	assert summary_wire_error(sv537) == ''
	welford_ulp := analysis.DistributionSummary{
		...welford_2_52
		max:          p52 + 1.0
		mean:         p52
		trimmed_mean: p52
		variance:     1.0
		std_dev:      1.0
		std_err:      1.0 / math.sqrt(2.0)
		p05:          p52
		p25:          p52
		p50:          p52
		p75:          p52 + 1.0
		p90:          p52 + 1.0
		p95:          p52 + 1.0
		p99:          p52 + 1.0
		p999:         p52 + 1.0
		iqr:          (p52 + 1.0) - p52
		mad:          0.0
		cv:           1.0 / p52
		cv_valid:     true
	}
	assert summary_wire_error(welford_ulp) == ''

	// Verify 250-byte target basename fits within POSIX NAME_MAX = 255 using short same-dir staging file.
	$if !windows {
		long_dir := '.build/test_baseline/'
		long_name := 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.rbnch'
		assert long_name.len == 250
		long_path := '${long_dir}${long_name}'
		defer {
			unsafe { long_path.free() }
		}
		save_file(long_path, &b) or {
			errors.destroy_error(err)
			assert false
			return
		}
		mut loaded_long := load_file(long_path) or {
			errors.destroy_error(err)
			assert false
			return
		}
		assert loaded_long.is_valid()
		loaded_long.destroy()
		_ = unsafe { C.bench_baseline_remove_file(&char(long_path.str)) }
	}
}

fn test_signoff9_subnormal_variance_0z_rejects_1u() {
	scfg := analysis.SummaryConfig{
		quantile_method: .linear_r7
		outlier_policy:  .none
		trim_fraction:   0.0
	}
	z537 := math.ldexp(1.0, -537)
	u1074 := math.ldexp(1.0, -1074)

	// Adv-Signoff9 #4: summarize([0, 2^-537]) has true variance 0.5u -> rounded 0.0;
	// mutating only variance from 0.0 to 1u must fail closed.
	s0z_data := [0.0, z537]
	defer {
		unsafe { s0z_data.free() }
	}
	s0z := analysis.summarize(s0z_data, scfg) or { panic(err) }
	assert s0z.variance == 0.0
	assert summary_wire_error(s0z) == ''
	forged_0z_1u := analysis.DistributionSummary{
		...s0z
		variance: u1074
	}
	assert summary_wire_error(forged_0z_1u) != ''

	// Valid neighbor [0, nextafter(2^-537, +inf)] genuinely rounds variance to 1u (and rejects 0.0).
	z_next := math.f64_from_bits(math.f64_bits(z537) + 1)
	s0zn_data := [0.0, z_next]
	defer {
		unsafe { s0zn_data.free() }
	}
	s0zn := analysis.summarize(s0zn_data, scfg) or { panic(err) }
	assert s0zn.variance == u1074
	assert summary_wire_error(s0zn) == ''
	forged_0zn_0 := analysis.DistributionSummary{
		...s0zn
		variance: 0.0
	}
	assert summary_wire_error(forged_0zn_0) != ''
}

fn test_signoff9_subnormal_std_err_2u_rejects_5u() {
	scfg := analysis.SummaryConfig{
		quantile_method: .linear_r7
		outlier_policy:  .none
		trim_fraction:   0.0
	}
	u1074 := math.ldexp(1.0, -1074)

	// Adv-Signoff9 #5: summarize([0, 2u]) must reject forged std_err = 5u (and 2u),
	// while accepting genuine subnormal summaries [0, u] and [0, 3u].
	s2u_data := [0.0, 2.0 * u1074]
	s1u_data := [0.0, u1074]
	s3u_data := [0.0, 3.0 * u1074]
	defer {
		unsafe {
			s2u_data.free()
			s1u_data.free()
			s3u_data.free()
		}
	}
	s2u := analysis.summarize(s2u_data, scfg) or { panic(err) }
	s1u := analysis.summarize(s1u_data, scfg) or { panic(err) }
	s3u := analysis.summarize(s3u_data, scfg) or { panic(err) }
	assert summary_wire_error(s2u) == ''
	assert summary_wire_error(s1u) == ''
	assert summary_wire_error(s3u) == ''
	forged_2u_se5 := analysis.DistributionSummary{
		...s2u
		std_err: 5.0 * u1074
	}
	assert summary_wire_error(forged_2u_se5) != ''
	forged_2u_se2 := analysis.DistributionSummary{
		...s2u
		std_err: 2.0 * u1074
	}
	assert summary_wire_error(forged_2u_se2) != ''
}

fn test_signoff9_cv_valid_false_rejected_when_computable() {
	scfg := analysis.SummaryConfig{
		quantile_method: .linear_r7
		outlier_policy:  .none
		trim_fraction:   0.0
	}

	// Adv-Signoff9 #6: reject cv_valid = false, cv = 0 when cv is finite & computable
	// (e.g. summarize([1, 3])), while preserving v0.4.0 compatibility when mean == 0 or count == 1.
	s13_data := [1.0, 3.0]
	s00_data := [0.0, 0.0]
	s1_data := [2.0]
	defer {
		unsafe {
			s13_data.free()
			s00_data.free()
			s1_data.free()
		}
	}
	s13 := analysis.summarize(s13_data, scfg) or { panic(err) }
	s00 := analysis.summarize(s00_data, scfg) or { panic(err) }
	s1 := analysis.summarize(s1_data, scfg) or { panic(err) }
	assert s13.cv_valid && summary_wire_error(s13) == ''
	assert !s00.cv_valid && summary_wire_error(s00) == ''
	assert !s1.cv_valid && summary_wire_error(s1) == ''
	forged_13_nocv := analysis.DistributionSummary{
		...s13
		cv_valid: false
		cv:       0.0
	}
	assert summary_wire_error(forged_13_nocv) != ''
}

fn test_round1_review_baseline_subnormal_wire_invariants() {
	scfg := analysis.SummaryConfig{
		quantile_method: .linear_r7
		outlier_policy:  .none
		trim_fraction:   0.0
	}
	z537 := math.ldexp(1.0, -537)
	u1074 := math.ldexp(1.0, -1074)

	// Rev-R1 MED #2 & Adv-R1 HIGH #3: genuine summarize() subnormal pairs pass discrete membership.
	p_adv3 := [1.9e-155, 1.08e-154]
	p_rev2a := [math.f64_from_bits(u64(0x1ff_d928f181b5d9d)),
		math.f64_from_bits(u64(0x201_24177aff5e510))]
	p_rev2b := [math.f64_from_bits(u64(0x1fa_a325ec5860290)),
		math.f64_from_bits(u64(0x1ff_8f16f55ca5bed))]
	defer {
		unsafe {
			p_adv3.free()
			p_rev2a.free()
			p_rev2b.free()
		}
	}
	s_adv3 := analysis.summarize(p_adv3, scfg) or { panic(err) }
	s_rev2a := analysis.summarize(p_rev2a, scfg) or { panic(err) }
	s_rev2b := analysis.summarize(p_rev2b, scfg) or { panic(err) }
	assert summary_wire_error(s_adv3) == ''
	assert summary_wire_error(s_rev2a) == ''
	assert summary_wire_error(s_rev2b) == ''

	// Adv-R1 MED #6: discrete pair variance rejects unattainable intermediate 4u on [2^-483, 2^-483 + 4z]
	// (attainable set is {0u, 8u, 16u}).
	a483 := math.ldexp(1.0, -483)
	b483 := a483 + 4.0 * z537
	p_adv6 := [a483, b483]
	defer {
		unsafe { p_adv6.free() }
	}
	s_adv6 := analysis.summarize(p_adv6, scfg) or { panic(err) }
	assert summary_wire_error(s_adv6) == ''
	forged_4u := analysis.DistributionSummary{
		...s_adv6
		variance: 4.0 * u1074
		std_dev:  2.0 * z537
		std_err:  (2.0 * z537) / math.sqrt(2.0)
		cv:       (2.0 * z537) / math.abs(s_adv6.mean)
		cv_valid: true
	}
	assert summary_wire_error(forged_4u) != ''

	// Adv-R1 MED #7: n == 3 subnormal [0, 0, 39/32*z] rejects impossible variance = 1u.
	p_adv7 := [0.0, 0.0, (39.0 / 32.0) * z537]
	defer {
		unsafe { p_adv7.free() }
	}
	s_adv7 := analysis.summarize(p_adv7, scfg) or { panic(err) }
	assert s_adv7.variance == 0.0 && summary_wire_error(s_adv7) == ''
	forged_adv7 := analysis.DistributionSummary{
		...s_adv7
		variance: u1074
		std_dev:  z537
		std_err:  z537 / math.sqrt(3.0)
		cv:       z537 / math.abs(s_adv7.mean)
		cv_valid: true
	}
	assert summary_wire_error(forged_adv7) != ''

	// Adv-R1 MED #8: near-subnormal-boundary [0, 2^-1022] rejects forged std_err shifted by 2u or 1000u.
	p_adv8 := [0.0, math.ldexp(1.0, -1022)]
	defer {
		unsafe { p_adv8.free() }
	}
	s_adv8 := analysis.summarize(p_adv8, scfg) or { panic(err) }
	assert summary_wire_error(s_adv8) == ''
	forged_adv8_1000 := analysis.DistributionSummary{
		...s_adv8
		std_err: s_adv8.std_err + 1000.0 * u1074
	}
	forged_adv8_2 := analysis.DistributionSummary{
		...s_adv8
		std_err: s_adv8.std_err + 2.0 * u1074
	}
	assert summary_wire_error(forged_adv8_1000) != ''
	assert summary_wire_error(forged_adv8_2) != ''

	// Adv-R2 MED #1: n == 3 subnormal [2^-485, 2^-485, 2^-485 + 32z] rejects forged variance = 441u.
	a485 := math.ldexp(1.0, -485)
	p_r2_1 := [a485, a485, a485 + 32.0 * z537]
	defer {
		unsafe { p_r2_1.free() }
	}
	s_r2_1 := analysis.summarize(p_r2_1, scfg) or { panic(err) }
	assert summary_wire_error(s_r2_1) == ''
	forged_r2_1 := analysis.DistributionSummary{
		...s_r2_1
		variance: 441.0 * u1074
		std_dev:  21.0 * z537
		std_err:  (21.0 * z537) / math.sqrt(3.0)
		cv:       (21.0 * z537) / math.abs(s_r2_1.mean)
		cv_valid: true
	}
	assert summary_wire_error(forged_r2_1) != ''

	// Adv-R2 MED #2: n == 2 subnormal [2^-485, 2^-485 + z] rejects cross-producer tuple
	// (variance = 1u paired with current std_dev = sqrt(0.5)*z).
	p_r2_2 := [a485, a485 + z537]
	defer {
		unsafe { p_r2_2.free() }
	}
	s_r2_2 := analysis.summarize(p_r2_2, scfg) or { panic(err) }
	assert s_r2_2.variance == 0.0 && summary_wire_error(s_r2_2) == ''
	forged_r2_2 := analysis.DistributionSummary{
		...s_r2_2
		variance: u1074
	}
	assert summary_wire_error(forged_r2_2) != ''

	// Adv-R2 MED #3A & #3B: subnormal and normal-to-subnormal std_err reject impossible +2u shifts
	// on both n == 2 and n == 3 (exercising both pair tuple matching and general std_err lattice bounds).
	p_r2_3a := [0.0, math.ldexp(515.0 / 512.0, -1022)]
	p_r2_3b := [0.0, math.ldexp(1.5, -1022)]
	p_r2_3a3 := [0.0, 0.0, math.ldexp(515.0 / 512.0, -1022)]
	p_r2_3b3 := [0.0, 0.0, math.ldexp(2.0, -1022)]
	defer {
		unsafe {
			p_r2_3a.free()
			p_r2_3b.free()
			p_r2_3a3.free()
			p_r2_3b3.free()
		}
	}
	s_r2_3a := analysis.summarize(p_r2_3a, scfg) or { panic(err) }
	s_r2_3b := analysis.summarize(p_r2_3b, scfg) or { panic(err) }
	s_r2_3a3 := analysis.summarize(p_r2_3a3, scfg) or { panic(err) }
	s_r2_3b3 := analysis.summarize(p_r2_3b3, scfg) or { panic(err) }
	assert summary_wire_error(s_r2_3a) == '' && summary_wire_error(s_r2_3b) == ''
	assert summary_wire_error(s_r2_3a3) == '' && summary_wire_error(s_r2_3b3) == ''
	forged_r2_3a := analysis.DistributionSummary{
		...s_r2_3a
		std_err: s_r2_3a.std_err + 2.0 * u1074
	}
	forged_r2_3b := analysis.DistributionSummary{
		...s_r2_3b
		std_err: s_r2_3b.std_err + 2.0 * u1074
	}
	forged_r2_3a3 := analysis.DistributionSummary{
		...s_r2_3a3
		std_err: s_r2_3a3.std_err + 2.0 * u1074
	}
	forged_r2_3b3 := analysis.DistributionSummary{
		...s_r2_3b3
		std_err: s_r2_3b3.std_err + 2.0 * u1074
	}
	assert summary_wire_error(forged_r2_3a) != ''
	assert summary_wire_error(forged_r2_3b) != ''
	assert summary_wire_error(forged_r2_3a3) != ''
	assert summary_wire_error(forged_r2_3b3) != ''

	// Adv-R3 MED #1 & Adv-R4 LOW #1: adjacent-float triple [2^-485, 2^-485, 2^-485 + z] rejects
	// impossible variance = 2u, while genuine legacy Welford [2^-485, 2^-485 + z, 2^-485 + z]
	// ascending produces attainable variance = 1u and passes.
	p_r3_1 := [a485, a485, a485 + z537]
	p_r3_1_w := [a485, a485 + z537, a485 + z537]
	defer {
		unsafe {
			p_r3_1.free()
			p_r3_1_w.free()
		}
	}
	s_r3_1 := analysis.summarize(p_r3_1, scfg) or { panic(err) }
	s_r3_1_w := analysis.summarize(p_r3_1_w, scfg) or { panic(err) }
	assert summary_wire_error(s_r3_1) == '' && summary_wire_error(s_r3_1_w) == ''
	legacy_r3_1u := analysis.DistributionSummary{
		...s_r3_1_w
		mean:         a485
		trimmed_mean: a485
		variance:     u1074
		std_dev:      z537
		std_err:      z537 / math.sqrt(3.0)
		cv:           z537 / a485
		cv_valid:     true
	}
	assert summary_wire_error(legacy_r3_1u) == ''

	// Adv-Signoff MED & Rev-Signoff LOW: cross-build unfused + FMA legacy Welford triple acceptance
	// on [A + 8h, A + h, A + h] (A = 2^-486, h = 2^-538): unfused gives 4u, FMA gives 3u, forged 5u fails.
	a486 := math.ldexp(1.0, -486)
	h538 := math.ldexp(1.0, -538)
	p_fma := [a486 + 8.0 * h538, a486 + h538, a486 + h538]
	defer {
		unsafe { p_fma.free() }
	}
	s_fma := analysis.summarize(p_fma, scfg) or { panic(err) }
	assert summary_wire_error(s_fma) == ''
	sd_3u := math.sqrt(3.0 * u1074)
	legacy_fma_3u := analysis.DistributionSummary{
		...s_fma
		variance: 3.0 * u1074
		std_dev:  sd_3u
		std_err:  sd_3u / math.sqrt(3.0)
		cv:       sd_3u / math.abs(s_fma.mean)
		cv_valid: true
	}
	assert summary_wire_error(legacy_fma_3u) == ''
	sd_4u := math.sqrt(4.0 * u1074)
	legacy_unfused_4u_a := analysis.DistributionSummary{
		...s_fma
		variance: 4.0 * u1074
		std_dev:  sd_4u
		std_err:  sd_4u / math.sqrt(3.0)
		cv:       sd_4u / math.abs(s_fma.mean)
		cv_valid: true
	}
	assert summary_wire_error(legacy_unfused_4u_a) == ''
	sd_5u := math.sqrt(5.0 * u1074)
	forged_fma_5u := analysis.DistributionSummary{
		...s_fma
		variance: 5.0 * u1074
		std_dev:  sd_5u
		std_err:  sd_5u / math.sqrt(3.0)
		cv:       sd_5u / math.abs(s_fma.mean)
		cv_valid: true
	}
	assert summary_wire_error(forged_fma_5u) != ''

	// Rev-Final MED: [A + 9h, A, A + 2h] isolates unfused legacy Welford (4u) from both
	// current summarize (6u) and all 6 FMA-contracted Welford permutations ({5u, 6u}).
	p_unfused := [a486 + 9.0 * h538, a486, a486 + 2.0 * h538]
	defer {
		unsafe { p_unfused.free() }
	}
	s_unfused := analysis.summarize(p_unfused, scfg) or { panic(err) }
	assert summary_wire_error(s_unfused) == ''
	legacy_unfused_4u := analysis.DistributionSummary{
		...s_unfused
		variance: 4.0 * u1074
		std_dev:  sd_4u
		std_err:  sd_4u / math.sqrt(3.0)
		cv:       sd_4u / math.abs(s_unfused.mean)
		cv_valid: true
	}
	assert summary_wire_error(legacy_unfused_4u) == ''
	sd_2u := math.sqrt(2.0 * u1074)
	forged_r3_2u := analysis.DistributionSummary{
		...s_r3_1
		variance: 2.0 * u1074
		std_dev:  sd_2u
		std_err:  sd_2u / math.sqrt(3.0)
		cv:       sd_2u / math.abs(s_r3_1.mean)
		cv_valid: true
	}
	assert summary_wire_error(forged_r3_2u) != ''

	// Adv-R4 MED #2: [2^-485, 2^-485, 2^-485 + 2z] rejects impossible variance = 4u
	// (attainable set: current {1u}, legacy Welford {1u, 2u}).
	p_r4_2 := [a485, a485, a485 + 2.0 * z537]
	defer {
		unsafe { p_r4_2.free() }
	}
	s_r4_2 := analysis.summarize(p_r4_2, scfg) or { panic(err) }
	assert summary_wire_error(s_r4_2) == ''
	forged_r4_4u := analysis.DistributionSummary{
		...s_r4_2
		variance: 4.0 * u1074
		std_dev:  2.0 * z537
		std_err:  (2.0 * z537) / math.sqrt(3.0)
		cv:       (2.0 * z537) / math.abs(s_r4_2.mean)
		cv_valid: true
	}
	assert summary_wire_error(forged_r4_4u) != ''

	// Adv-R3 MED #2: [0, 0, 3 * 2^-1022] (std_err == 2^-1022) rejects forged subnormal std_err = N - 4096u.
	min_norm := math.ldexp(1.0, -1022)
	p_r3_2 := [0.0, 0.0, 3.0 * min_norm]
	defer {
		unsafe { p_r3_2.free() }
	}
	s_r3_2 := analysis.summarize(p_r3_2, scfg) or { panic(err) }
	assert s_r3_2.std_err == min_norm && summary_wire_error(s_r3_2) == ''
	forged_r3_2 := analysis.DistributionSummary{
		...s_r3_2
		std_err: min_norm - 4096.0 * u1074
	}
	assert summary_wire_error(forged_r3_2) != ''

	// Adv-R3 MED #3 & Rev-R4/Adv-R4 MED #1:
	// [0, 0, 2u] rejects forged std_err = 0.0 and forged (std_dev = 2u, std_err = u);
	// [0, 0, u] (genuine std_dev = u, std_err = 0) rejects forged std_err = u.
	p_r3_3 := [0.0, 0.0, 2.0 * u1074]
	p_r4_1 := [0.0, 0.0, u1074]
	defer {
		unsafe {
			p_r3_3.free()
			p_r4_1.free()
		}
	}
	s_r3_3 := analysis.summarize(p_r3_3, scfg) or { panic(err) }
	s_r4_1 := analysis.summarize(p_r4_1, scfg) or { panic(err) }
	assert s_r3_3.std_dev == u1074 && s_r3_3.std_err == u1074 && summary_wire_error(s_r3_3) == ''
	assert s_r4_1.std_dev == u1074 && s_r4_1.std_err == 0.0 && summary_wire_error(s_r4_1) == ''
	forged_r3_3 := analysis.DistributionSummary{
		...s_r3_3
		std_err: 0.0
	}
	forged_r4_2u_sd := analysis.DistributionSummary{
		...s_r3_3
		std_dev: 2.0 * u1074
		std_err: u1074
		cv:      (2.0 * u1074) / math.abs(s_r3_3.mean)
	}
	forged_r4_1u_se := analysis.DistributionSummary{
		...s_r4_1
		std_err: u1074
	}
	assert summary_wire_error(forged_r3_3) != ''
	assert summary_wire_error(forged_r4_2u_sd) != ''
	assert summary_wire_error(forged_r4_1u_se) != ''

	// Rev-R3 LOW #2, Rev-R4 LOW & Adv-R3 LOW #4: verify bit-exact parity of stack-only
	// pair_current_dispersion and triple_current_dispersion against analysis.summarize
	// across subnormal, 2^-1022, 1e-290, 2^-537, and 2^-485 regimes, plus explicit
	// legacy v0.4.0 Welford acceptance in both sample orders.
	parity_scales := [u1074, min_norm, 1e-290, z537, a485]!
	mut pair_buf := []f64{len: 2, cap: 2}
	mut triple_buf := []f64{len: 3, cap: 3}
	defer {
		unsafe {
			pair_buf.free()
			triple_buf.free()
		}
	}
	for sc in parity_scales {
		for k in 1 .. 16 {
			a_v := if sc == a485 { sc } else { f64(k - 1) * sc * 0.25 }
			b_v := if sc == a485 { sc + f64(k) * z537 } else { a_v + f64(k) * sc * 0.375 }
			pair_buf[0] = a_v
			pair_buf[1] = b_v
			sp := analysis.summarize(pair_buf, scfg) or { panic(err) }
			vp, sdp, sep := pair_current_dispersion(a_v, b_v)
			assert math.f64_bits(vp) == math.f64_bits(sp.variance)
			assert math.f64_bits(sdp) == math.f64_bits(sp.std_dev)
			assert math.f64_bits(sep) == math.f64_bits(sp.std_err)
			assert summary_wire_error(sp) == ''

			m_v := if k % 3 == 0 {
				a_v
			} else if k % 3 == 1 {
				b_v
			} else {
				0.5 * (a_v + b_v)
			}
			triple_buf[0] = a_v
			triple_buf[1] = m_v
			triple_buf[2] = b_v
			st := analysis.summarize(triple_buf, scfg) or { panic(err) }
			vt, sdt, set := triple_current_dispersion(st.min, st.p50, st.max)
			assert math.f64_bits(vt) == math.f64_bits(st.variance)
			assert math.f64_bits(sdt) == math.f64_bits(st.std_dev)
			assert math.f64_bits(set) == math.f64_bits(st.std_err)
			assert summary_wire_error(st) == ''
		}
	}
	v_p1, sd_p1, se_p1 := pair_current_dispersion(p_adv3[0], p_adv3[1])
	assert math.f64_bits(v_p1) == math.f64_bits(s_adv3.variance)
	assert math.f64_bits(sd_p1) == math.f64_bits(s_adv3.std_dev)
	assert math.f64_bits(se_p1) == math.f64_bits(s_adv3.std_err)
	v_p2, sd_p2, se_p2 := pair_current_dispersion(p_rev2a[0], p_rev2a[1])
	assert math.f64_bits(v_p2) == math.f64_bits(s_rev2a.variance)
	assert math.f64_bits(sd_p2) == math.f64_bits(s_rev2a.std_dev)
	assert math.f64_bits(se_p2) == math.f64_bits(s_rev2a.std_err)
	// Legacy Welford ascending [a485, a485 + z] -> (1u, z, z/sqrt(2)) and descending -> (0, 0, 0).
	legacy_r2_w1 := analysis.DistributionSummary{
		...s_r2_2
		variance: u1074
		std_dev:  z537
		std_err:  z537 / math.sqrt(2.0)
		cv:       z537 / math.abs(s_r2_2.mean)
		cv_valid: true
	}
	legacy_r2_w2 := analysis.DistributionSummary{
		...s_r2_2
		variance: 0.0
		std_dev:  0.0
		std_err:  0.0
		cv:       0.0
		cv_valid: true
	}
	assert summary_wire_error(legacy_r2_w1) == ''
	assert summary_wire_error(legacy_r2_w2) == ''
	// Legacy Welford [a483, a483 + 4z] ascending -> (16u, 4z, 4z/sqrt(2)) and descending -> (0, 0, 0).
	legacy_adv6_w1 := analysis.DistributionSummary{
		...s_adv6
		variance: 16.0 * u1074
		std_dev:  4.0 * z537
		std_err:  (4.0 * z537) / math.sqrt(2.0)
		cv:       (4.0 * z537) / math.abs(s_adv6.mean)
		cv_valid: true
	}
	legacy_adv6_w2 := analysis.DistributionSummary{
		...s_adv6
		variance: 0.0
		std_dev:  0.0
		std_err:  0.0
		cv:       0.0
		cv_valid: true
	}
	assert summary_wire_error(legacy_adv6_w1) == ''
	assert summary_wire_error(legacy_adv6_w2) == ''
}
