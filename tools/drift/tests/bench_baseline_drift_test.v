module main

import base.clock
import base.errors
import bench
import bench.analysis
import bench.baseline
import check
import drift_v
import kernels.bits
import os
import time
import x.json2

struct BaseWorkState {
mut:
	clk     clock.ManualClock
	step_ns i64
}

fn base_work(mut b bench.Bencher, ud voidptr) ! {
	mut st := unsafe { &BaseWorkState(ud) }
	mut acc := u64(0)
	for i := u64(0); i < b.iters(); i++ {
		acc += bench.black_box_u64(i + 1)
		st.clk.advance(time.Duration(st.step_ns))!
	}
	b.keep_u64(acc)
	b.set_output_digest(0x777)
	b.set_quality_passed(true)
}

fn build_test_report(case_name string, sample_count int, step_ns i64) !bench.RunReport {
	wall := clock.parse('2026-01-01T00:00:00Z')!
	mut st := &BaseWorkState{
		clk:     clock.new_manual_clock(wall, 1000)!
		step_ns: step_ns
	}
	defer {
		st.clk.destroy()
		unsafe { free(st) }
	}
	env := bench.capture_environment(bench.EnvironmentConfig{
		os_label:        'linux'
		toolchain_label: 'v-gcc'
		memory_mode:     bench.compiled_memory_mode()
		build_profile:   .release_prod
		clock_kind:      .manual_virtual
		machine_tag:     'drift-base'
	})!
	unit := bench.new_functional_unit(1, 'op')!
	c := bench.new_case(bench.CaseConfig{
		name:       case_name
		unit:       unit
		env:        env
		func:       base_work
		hook_scope: .none
		user_data:  voidptr(st)
	})!
	return bench.run(c, bench.RunConfig{
		clock:                 st.clk.monotonic_source()!
		warmup_policy:         .disabled
		batch_policy:          .fixed_iters
		iters_per_sample:      1
		sample_count:          sample_count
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
	})
}

fn make_base_compare_cfg() !bench.BenchCompareConfig {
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
		env_policy:      .strict_identical
		quality_policy:  .require_digest_match
		mismatch_policy: .fail_error
	}
}

fn run_baseline_case(mut ctx drift_v.DriftContext, case_id string) ! {
	op := ctx.when_str(case_id, 'operation')!
	mut ok := true
	mut err_code := ''
	mut category := ''
	mut status := ''
	mut int_out := i64(0)
	mut float_out := 0.0
	mut bool_out := false
	mut text_out := ''
	mut observed_writes := []string{}
	wall := clock.parse('2026-01-01T00:00:00Z')!

	match op {
		'roundtrip_with_samples' {
			sc := int(ctx.when_int(case_id, 'int_input')!)
			step_ns := ctx.when_int(case_id, 'int_arg')!
			mut rep := build_test_report('base.rt', sc, step_ns)!
			defer {
				rep.destroy()
			}
			mut b := baseline.from_report(&rep, wall, .summary_and_samples)!
			defer {
				b.destroy()
			}
			sz := b.encoded_size()!
			mut buf := []u8{len: sz, cap: sz}
			defer {
				unsafe { buf.free() }
			}
			n := b.encode_into(mut buf)!
			mut dec := baseline.decode(buf[..n])!
			defer {
				dec.destroy()
			}
			int_out = i64(dec.sample_count())
			float_out = dec.ns_per_op_summary.p50
			bool_out = dec.has_samples()
			observed_writes = ['out']
		}
		'roundtrip_summary_only' {
			sc := int(ctx.when_int(case_id, 'int_input')!)
			step_ns := ctx.when_int(case_id, 'int_arg')!
			mut rep := build_test_report('base.sumonly', sc, step_ns)!
			defer {
				rep.destroy()
			}
			mut b := baseline.from_report(&rep, wall, .summary_only)!
			defer {
				b.destroy()
			}
			sz := b.encoded_size()!
			mut buf := []u8{len: sz, cap: sz}
			defer {
				unsafe { buf.free() }
			}
			n := b.encode_into(mut buf)!
			mut dec := baseline.decode(buf[..n])!
			defer {
				dec.destroy()
			}
			int_out = i64(dec.sample_count())
			float_out = dec.ns_per_op_summary.p50
			bool_out = dec.has_samples()
			observed_writes = ['out']
		}
		'decode_crc_corrupt' {
			mut rep := build_test_report('base.crc', 6, 100)!
			defer {
				rep.destroy()
			}
			mut b := baseline.from_report(&rep, wall, .summary_only)!
			defer {
				b.destroy()
			}
			sz := b.encoded_size()!
			mut buf := []u8{len: sz, cap: sz}
			defer {
				unsafe { buf.free() }
			}
			n := b.encode_into(mut buf)!
			buf[20] ^= 0x01
			if mut dec := baseline.decode(buf[..n]) {
				dec.destroy()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'decode_bad_version' {
			bad_ver := u16(ctx.when_int(case_id, 'int_input')!)
			mut rep := build_test_report('base.ver', 6, 100)!
			defer {
				rep.destroy()
			}
			mut b := baseline.from_report(&rep, wall, .summary_only)!
			defer {
				b.destroy()
			}
			sz := b.encoded_size()!
			mut buf := []u8{len: sz, cap: sz}
			defer {
				unsafe { buf.free() }
			}
			n := b.encode_into(mut buf)!
			buf[8] = u8(bad_ver & 0xff)
			buf[9] = u8((bad_ver >> 8) & 0xff)
			if mut dec := baseline.decode(buf[..n]) {
				dec.destroy()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'decode_truncated' {
			mut rep := build_test_report('base.trunc', 6, 100)!
			defer {
				rep.destroy()
			}
			mut b := baseline.from_report(&rep, wall, .summary_only)!
			defer {
				b.destroy()
			}
			sz := b.encoded_size()!
			mut buf := []u8{len: sz, cap: sz}
			defer {
				unsafe { buf.free() }
			}
			n := b.encode_into(mut buf)!
			if mut dec := baseline.decode(buf[..n - 5]) {
				dec.destroy()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'decode_trailing' {
			mut rep := build_test_report('base.trail', 6, 100)!
			defer {
				rep.destroy()
			}
			mut b := baseline.from_report(&rep, wall, .summary_only)!
			defer {
				b.destroy()
			}
			sz := b.encoded_size()!
			mut buf := []u8{len: sz + 1, cap: sz + 1}
			defer {
				unsafe { buf.free() }
			}
			n := b.encode_into(mut buf)!
			buf[n] = 0xaa
			if mut dec := baseline.decode(buf[..n + 1]) {
				dec.destroy()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'decode_unknown_flags' {
			mut rep := build_test_report('base.flags', 6, 100)!
			defer {
				rep.destroy()
			}
			mut b := baseline.from_report(&rep, wall, .summary_only)!
			defer {
				b.destroy()
			}
			sz := b.encoded_size()!
			mut buf := []u8{len: sz, cap: sz}
			defer {
				unsafe { buf.free() }
			}
			n := b.encode_into(mut buf)!
			buf[13] |= 0x80
			crc := bits.crc32c(buf[..n - 4])
			buf[n - 4] = u8(crc & 0xff)
			buf[n - 3] = u8((crc >> 8) & 0xff)
			buf[n - 2] = u8((crc >> 16) & 0xff)
			buf[n - 1] = u8((crc >> 24) & 0xff)
			if mut dec := baseline.decode(buf[..n]) {
				dec.destroy()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'compare_summary_only_error' {
			mut rep := build_test_report('base.sumcmp', 6, 100)!
			defer {
				rep.destroy()
			}
			mut b := baseline.from_report(&rep, wall, .summary_only)!
			defer {
				b.destroy()
			}
			cmp_cfg := make_base_compare_cfg()!
			if _ := baseline.compare_against_baseline(&b, &rep, cmp_cfg) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'compare_decoded_regression' {
			base_ns := ctx.when_int(case_id, 'int_input')!
			cand_ns := ctx.when_int(case_id, 'int_arg')!
			mut rep_base := build_test_report('base.cmp', 6, base_ns)!
			defer {
				rep_base.destroy()
			}
			mut b := baseline.from_report(&rep_base, wall, .summary_and_samples)!
			defer {
				b.destroy()
			}
			sz := b.encoded_size()!
			mut buf := []u8{len: sz, cap: sz}
			defer {
				unsafe { buf.free() }
			}
			n := b.encode_into(mut buf)!
			mut dec := baseline.decode(buf[..n])!
			defer {
				dec.destroy()
			}
			mut rep_cand := build_test_report('base.cmp', 6, cand_ns)!
			defer {
				rep_cand.destroy()
			}
			cmp_cfg := make_base_compare_cfg()!
			cmp := baseline.compare_against_baseline(&dec, &rep_cand, cmp_cfg)!
			status = cmp.verdict.str()
			float_out = cmp.stats.rel_change
			observed_writes = ['out']
		}
		'file_save_load' {
			path := ctx.when_str(case_id, 'text_arg')!
			if os.is_file(path) {
				os.rm(path) or {}
			}
			defer {
				if os.is_file(path) {
					os.rm(path) or {}
				}
			}
			mut rep := build_test_report('base.file', 6, 250)!
			defer {
				rep.destroy()
			}
			mut b := baseline.from_report(&rep, wall, .summary_and_samples)!
			defer {
				b.destroy()
			}
			existed_before := os.exists(path)
			baseline.save_file(path, &b)!
			if os.exists(path) && !existed_before {
				observed_writes = ['fs']
			}
			mut loaded := baseline.load_file(path)!
			defer {
				loaded.destroy()
			}
			int_out = i64(loaded.sample_count())
			float_out = loaded.ns_per_op_summary.p50
		}
		'format_json_valid' {
			case_arg := ctx.when_str(case_id, 'text_arg')!
			mut rep := build_test_report(case_arg, 6, 100)!
			defer {
				rep.destroy()
			}
			mut b := baseline.from_report(&rep, wall, .summary_only)!
			defer {
				b.destroy()
			}
			mut buf := []u8{len: 8192, cap: 8192}
			defer {
				unsafe { buf.free() }
			}
			n := baseline.format_json_into(&b, mut buf)!
			json_str := buf[..n].bytestr()
			defer {
				unsafe { json_str.free() }
			}
			doc := json2.decode[json2.Any](json_str)!
			m := doc.as_map()
			text_out = (m['case_name'] or { json2.Any('') }).str()
			alloc_val := m['alloc_bytes_per_op_summary'] or { json2.Any(0) }
			bool_out = alloc_val is json2.Null
			observed_writes = ['out']
		}
		'format_json_buffer_too_small' {
			mut rep := build_test_report('base.tiny', 6, 100)!
			defer {
				rep.destroy()
			}
			mut b := baseline.from_report(&rep, wall, .summary_only)!
			defer {
				b.destroy()
			}
			mut tiny := []u8{len: 16, cap: 16, init: u8(0xaa)}
			defer {
				unsafe { tiny.free() }
			}
			if _ := baseline.format_json_into(&b, mut tiny) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			for ch in tiny {
				if ch != u8(0xaa) {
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
	if 'state' !in observed_writes {
		frame_map['state'] = json2.Any(0)
	}
	if 'out' !in observed_writes {
		frame_map['out'] = json2.Any(0)
	}
	if 'fs' !in observed_writes {
		frame_map['fs'] = json2.Any(0)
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
	obs_map['int_output'] = json2.Any(int_out)
	obs_map['float_output'] = json2.Any(float_out)
	obs_map['bool_output'] = json2.Any(bool_out)
	obs_map['text_output'] = json2.Any(text_out)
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
		}
	}
	ctx.check_projection(case_id, obs)!
	if !ctx.in_mutation {
		payload := json2.decode[json2.Any](obs)!
		ctx.record_observation_with_writes(case_id, payload, observed_writes)
	}
}

fn test_bench_baseline_contract() ! {
	cases := [
		'encode-decode-roundtrip-with-samples',
		'encode-decode-summary-only-preserves-summary-and-protocol',
		'decode-crc32c-bitflip-rejected',
		'decode-unsupported-schema-version-rejected',
		'decode-truncated-frame-rejected',
		'decode-trailing-bytes-rejected',
		'decode-unknown-flags-valid-crc-rejected',
		'compare-against-summary-only-fails-missing-samples',
		'compare-against-decoded-baseline-matches-live-regression',
		'save-load-file-roundtrip',
		'format-json-escaped-rfc8259-and-null-missing',
		'format-json-undersized-buffer-fails-atomic',
	]
	outcome := drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'bench-baseline'
		test:     'tools.drift.tests.bench_baseline_drift_test#test_bench_baseline_contract'
		cases:    cases
	}, fn (mut ctx drift_v.DriftContext) ! {
		for cid in ctx.cases {
			run_baseline_case(mut ctx, cid)!
		}
	})!
	assert outcome == 'passed'
}
