module baseline

import base.clock
import base.errors
import base.realtime
import bench
import bench.analysis
import kernels.cpu
import math

struct BufWriter {
mut:
	dst        []u8
	pos        int
	count_only bool
}

fn (mut w BufWriter) write_byte(b u8) {
	if !w.count_only {
		w.dst[w.pos] = b
	}
	w.pos++
}

fn (mut w BufWriter) write_str(s string) {
	if !w.count_only {
		for i := 0; i < s.len; i++ {
			w.dst[w.pos + i] = s[i]
		}
	}
	w.pos += s.len
}

fn (mut w BufWriter) write_bool(v bool) {
	if v {
		w.write_str('true')
	} else {
		w.write_str('false')
	}
}

fn (mut w BufWriter) write_u64(val u64) {
	if val == 0 {
		w.write_byte(`0`)
		return
	}
	mut buf := [24]u8{}
	mut idx := 0
	mut v := val
	for v > 0 {
		buf[idx] = u8(`0` + v % 10)
		idx++
		v /= 10
	}
	for i := idx - 1; i >= 0; i-- {
		w.write_byte(buf[i])
	}
}

fn (mut w BufWriter) write_i64(val i64) {
	if val < 0 {
		w.write_byte(`-`)
		if val == min_i64 {
			w.write_str('9223372036854775808')
			return
		}
		w.write_u64(u64(-val))
		return
	}
	w.write_u64(u64(val))
}

fn (mut w BufWriter) write_hex_u64(val u64) {
	hex := '0123456789abcdef'
	w.write_str('"0x')
	for shift := 60; shift >= 0; shift -= 4 {
		nib := int((val >> u64(shift)) & 0x0f)
		w.write_byte(hex[nib])
	}
	w.write_byte(`"`)
}

fn (mut w BufWriter) write_f64(val f64) ! {
	if !math.is_finite(val) {
		return errors.new_literal(err_invalid_config, .invalid_input, 'non-finite float cannot be formatted')
	}
	mut buf := [64]u8{}
	n := unsafe { C.bench_baseline_fmt_f64(val, &char(&buf[0]), u32(64)) }
	if n <= 0 || n >= 64 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'float formatting failed')
	}
	for i := 0; i < int(n); i++ {
		w.write_byte(buf[i])
	}
}

fn (mut w BufWriter) write_json_bytes(data []u8, len int) {
	hex := '0123456789abcdef'
	w.write_byte(`"`)
	for i := 0; i < len; i++ {
		b := data[i]
		match b {
			`"` {
				w.write_str('\\"')
			}
			`\\` {
				w.write_str('\\\\')
			}
			`\b` {
				w.write_str('\\b')
			}
			`\f` {
				w.write_str('\\f')
			}
			`\n` {
				w.write_str('\\n')
			}
			`\r` {
				w.write_str('\\r')
			}
			`\t` {
				w.write_str('\\t')
			}
			else {
				if b < 0x20 {
					w.write_str('\\u00')
					w.write_byte(hex[(b >> 4) & 0x0f])
					w.write_byte(hex[b & 0x0f])
				} else {
					w.write_byte(b)
				}
			}
		}
	}
	w.write_byte(`"`)
}

fn (mut w BufWriter) write_json_label(lbl bench.Label) ! {
	n := lbl.len()
	hex := '0123456789abcdef'
	w.write_byte(`"`)
	for i := 0; i < n; i++ {
		b := lbl.byte_at(i)!
		match b {
			`"` {
				w.write_str('\\"')
			}
			`\\` {
				w.write_str('\\\\')
			}
			`\b` {
				w.write_str('\\b')
			}
			`\f` {
				w.write_str('\\f')
			}
			`\n` {
				w.write_str('\\n')
			}
			`\r` {
				w.write_str('\\r')
			}
			`\t` {
				w.write_str('\\t')
			}
			else {
				if b < 0x20 {
					w.write_str('\\u00')
					w.write_byte(hex[(b >> 4) & 0x0f])
					w.write_byte(hex[b & 0x0f])
				} else {
					w.write_byte(b)
				}
			}
		}
	}
	w.write_byte(`"`)
}

fn (mut w BufWriter) write_plain_label(lbl bench.Label) ! {
	n := lbl.len()
	for i := 0; i < n; i++ {
		w.write_byte(lbl.byte_at(i)!)
	}
}

fn civil_from_days(z i64) (i64, int, int) {
	zz := z + 719468
	era := if zz >= 0 { zz / 146097 } else { (zz - 146096) / 146097 }
	doe := zz - era * 146097
	yoe := (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
	mut y := yoe + era * 400
	doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
	mp := (5 * doy + 2) / 153
	d := doy - (153 * mp + 2) / 5 + 1
	m := if mp < 10 { mp + 3 } else { mp - 9 }
	if m <= 2 {
		y += 1
	}
	return y, int(m), int(d)
}

fn (mut w BufWriter) write_2_digits(val int) {
	w.write_byte(u8(`0` + (val / 10) % 10))
	w.write_byte(u8(`0` + val % 10))
}

fn (mut w BufWriter) write_4_digits(val int) {
	w.write_byte(u8(`0` + (val / 1000) % 10))
	w.write_byte(u8(`0` + (val / 100) % 10))
	w.write_byte(u8(`0` + (val / 10) % 10))
	w.write_byte(u8(`0` + val % 10))
}

fn (mut w BufWriter) write_rfc3339(ts clock.Timestamp) ! {
	sec := ts.unix_seconds()
	nsec := ts.nanoseconds()
	off_m := ts.offset_minutes()
	off_k := ts.offset_kind()
	fdig := ts.frac_digits()

	off_s := i64(off_m) * 60
	if (off_s > 0 && sec > max_i64 - off_s) || (off_s < 0 && sec < min_i64 - off_s) {
		return errors.new_literal(err_invalid_config, .invalid_input, 'timestamp out of range')
	}
	local_sec := sec + off_s
	mut days := local_sec / 86400
	mut rem := local_sec % 86400
	if rem < 0 {
		rem += 86400
		days -= 1
	}
	year, month, day := civil_from_days(days)
	if year < 0 || year > 9999 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'civil year out of 0000..9999')
	}
	hour := int(rem / 3600)
	minute := int((rem % 3600) / 60)
	second := int(rem % 60)

	w.write_4_digits(int(year))
	w.write_byte(`-`)
	w.write_2_digits(month)
	w.write_byte(`-`)
	w.write_2_digits(day)
	w.write_byte(`T`)
	w.write_2_digits(hour)
	w.write_byte(`:`)
	w.write_2_digits(minute)
	w.write_byte(`:`)
	w.write_2_digits(second)

	if fdig > 0 {
		w.write_byte(`.`)
		mut div := 1
		for _ in int(fdig) .. 9 {
			div *= 10
		}
		mut scaled := nsec / div
		mut fbuf := [9]u8{}
		for j := int(fdig) - 1; j >= 0; j-- {
			fbuf[j] = u8(`0` + scaled % 10)
			scaled /= 10
		}
		for j := 0; j < int(fdig); j++ {
			w.write_byte(fbuf[j])
		}
	}

	if off_k == .utc_z {
		w.write_byte(`Z`)
	} else if off_k == .unknown_local {
		w.write_str('-00:00')
	} else {
		if off_m < 0 {
			w.write_byte(`-`)
		} else {
			w.write_byte(`+`)
		}
		abs_m := if off_m < 0 { -off_m } else { off_m }
		w.write_2_digits(abs_m / 60)
		w.write_byte(`:`)
		w.write_2_digits(abs_m % 60)
	}
}

fn storage_policy_str(p StoragePolicy) string {
	return match p {
		.unset { 'unset' }
		.summary_only { 'summary_only' }
		.summary_and_samples { 'summary_and_samples' }
	}
}

fn arch_str(a cpu.Arch) string {
	return match a {
		.unknown { 'unknown' }
		.amd64 { 'amd64' }
		.arm64 { 'arm64' }
		.x86 { 'x86' }
		.riscv64 { 'riscv64' }
		.other { 'other' }
	}
}

fn memory_mode_str(m realtime.MemoryMode) string {
	return match m {
		.unset { 'unset' }
		.gc_default { 'gc_default' }
		.gc_none { 'gc_none' }
	}
}

fn build_profile_str(p bench.BuildProfile) string {
	return match p {
		.unset { 'unset' }
		.debug { 'debug' }
		.release_prod { 'release_prod' }
		.sanitizer { 'sanitizer' }
	}
}

fn clock_kind_str(k bench.ClockKind) string {
	return match k {
		.unset { 'unset' }
		.os_monotonic { 'os_monotonic' }
		.manual_virtual { 'manual_virtual' }
	}
}

fn warmup_policy_str(p bench.WarmupPolicy) string {
	return match p {
		.unset { 'unset' }
		.disabled { 'disabled' }
		.fixed_iters { 'fixed_iters' }
		.fixed_duration_ns { 'fixed_duration_ns' }
	}
}

fn batch_policy_str(p bench.BatchPolicy) string {
	return match p {
		.unset { 'unset' }
		.fixed_iters { 'fixed_iters' }
		.target_sample_ns { 'target_sample_ns' }
	}
}

fn overhead_policy_str(p bench.OverheadPolicy) string {
	return match p {
		.unset { 'unset' }
		.disabled { 'disabled' }
		.measure_only { 'measure_only' }
		.subtract_clamped { 'subtract_clamped' }
	}
}

fn quality_policy_str(p bench.QualityPolicy) string {
	return match p {
		.unset { 'unset' }
		.disabled { 'disabled' }
		.record_only { 'record_only' }
		.require_pass { 'require_pass' }
	}
}

fn counter_policy_str(p bench.CounterUsagePolicy) string {
	return match p {
		.unset { 'unset' }
		.disabled { 'disabled' }
		.attach_optional { 'attach_optional' }
		.attach_required { 'attach_required' }
	}
}

fn alloc_policy_str(p bench.AllocUsagePolicy) string {
	return match p {
		.unset { 'unset' }
		.disabled { 'disabled' }
		.attach_tracker { 'attach_tracker' }
	}
}

fn quantile_method_str(q analysis.QuantileMethod) string {
	return match q {
		.unset { 'unset' }
		.nearest_rank { 'nearest_rank' }
		.linear_r7 { 'linear_r7' }
	}
}

fn outlier_policy_str(o analysis.OutlierPolicy) string {
	return match o {
		.unset { 'unset' }
		.none { 'none' }
		.tukey_iqr { 'tukey_iqr' }
		.modified_z_mad { 'modified_z_mad' }
	}
}

fn metric_kind_str(m bench.MetricKind) string {
	return match m {
		.unset { 'unset' }
		.ns_per_op { 'ns_per_op' }
		.ops_per_sec { 'ops_per_sec' }
		.bytes_per_sec { 'bytes_per_sec' }
		.alloc_bytes_per_op { 'alloc_bytes_per_op' }
		.allocs_per_op { 'allocs_per_op' }
	}
}

fn gate_reason_str(g bench.GateReason) string {
	return match g {
		.none { 'none' }
		.environment_mismatch { 'environment_mismatch' }
		.protocol_mismatch { 'protocol_mismatch' }
		.unit_mismatch { 'unit_mismatch' }
		.quality_mismatch { 'quality_mismatch' }
		.metric_unavailable { 'metric_unavailable' }
	}
}

fn verdict_str(v analysis.Verdict) string {
	return match v {
		.unset { 'unset' }
		.improved { 'improved' }
		.regressed { 'regressed' }
		.no_change { 'no_change' }
		.inconclusive { 'inconclusive' }
	}
}

fn inconclusive_reason_str(r analysis.InconclusiveReason) string {
	return match r {
		.none { 'none' }
		.insufficient_samples { 'insufficient_samples' }
		.zero_baseline { 'zero_baseline' }
		.high_noise_ci_spans_threshold { 'high_noise_ci_spans_threshold' }
		.not_significant_no_equivalence_bound { 'not_significant_no_equivalence_bound' }
		.conflicting_signals { 'conflicting_signals' }
	}
}

fn direction_str(d analysis.OptimizationDirection) string {
	return match d {
		.unset { 'unset' }
		.lower_is_better { 'lower_is_better' }
		.higher_is_better { 'higher_is_better' }
	}
}

fn estimator_str(e analysis.EstimatorKind) string {
	return match e {
		.unset { 'unset' }
		.median { 'median' }
		.mean { 'mean' }
	}
}

fn ci_method_str(m analysis.CiMethod) string {
	return match m {
		.unset { 'unset' }
		.bootstrap_percentile { 'bootstrap_percentile' }
		.student_t { 'student_t' }
	}
}

fn (mut w BufWriter) write_summary_json(s analysis.DistributionSummary) ! {
	if !s.valid {
		w.write_str('null')
		return
	}
	w.write_str('{"count":')
	w.write_i64(i64(s.count))
	w.write_str(',"min":')
	w.write_f64(s.min)!
	w.write_str(',"max":')
	w.write_f64(s.max)!
	w.write_str(',"mean":')
	w.write_f64(s.mean)!
	w.write_str(',"has_dispersion":')
	w.write_bool(s.has_dispersion)
	w.write_str(',"variance":')
	if s.has_dispersion {
		w.write_f64(s.variance)!
	} else {
		w.write_str('null')
	}
	w.write_str(',"std_dev":')
	if s.has_dispersion {
		w.write_f64(s.std_dev)!
	} else {
		w.write_str('null')
	}
	w.write_str(',"std_err":')
	if s.has_dispersion {
		w.write_f64(s.std_err)!
	} else {
		w.write_str('null')
	}
	w.write_str(',"trimmed_mean":')
	w.write_f64(s.trimmed_mean)!
	w.write_str(',"trim_fraction":')
	w.write_f64(s.trim_fraction)!
	w.write_str(',"p05":')
	w.write_f64(s.p05)!
	w.write_str(',"p25":')
	w.write_f64(s.p25)!
	w.write_str(',"p50":')
	w.write_f64(s.p50)!
	w.write_str(',"p75":')
	w.write_f64(s.p75)!
	w.write_str(',"p90":')
	w.write_f64(s.p90)!
	w.write_str(',"p95":')
	w.write_f64(s.p95)!
	w.write_str(',"p99":')
	w.write_f64(s.p99)!
	w.write_str(',"p999":')
	w.write_f64(s.p999)!
	w.write_str(',"iqr":')
	w.write_f64(s.iqr)!
	w.write_str(',"mad":')
	w.write_f64(s.mad)!
	w.write_str(',"cv":')
	if s.cv_valid {
		w.write_f64(s.cv)!
	} else {
		w.write_str('null')
	}
	w.write_str(',"low_mild_outliers":')
	w.write_i64(i64(s.low_mild_outliers))
	w.write_str(',"low_severe_outliers":')
	w.write_i64(i64(s.low_severe_outliers))
	w.write_str(',"high_mild_outliers":')
	w.write_i64(i64(s.high_mild_outliers))
	w.write_str(',"high_severe_outliers":')
	w.write_i64(i64(s.high_severe_outliers))
	w.write_str(',"total_outliers":')
	w.write_i64(i64(s.total_outliers))
	w.write_str(',"quantile_method":"')
	w.write_str(quantile_method_str(s.quantile_method))
	w.write_str('","outlier_policy":"')
	w.write_str(outlier_policy_str(s.outlier_policy))
	w.write_str('"}')
}

fn (mut w BufWriter) write_baseline_json(b &Baseline) ! {
	w.write_str('{"schema_version":')
	w.write_u64(u64(b.schema_ver))
	w.write_str(',"storage_policy":"')
	w.write_str(storage_policy_str(b.storage_policy))
	w.write_str('","recorded_at":"')
	w.write_rfc3339(b.recorded_at)!
	w.write_str('","case_name":')
	w.write_json_label(b.case_name)!

	// env
	w.write_str(',"env":{"arch":"')
	w.write_str(arch_str(b.env.arch()))
	w.write_str('","cpu_feature_bits":')
	w.write_hex_u64(b.env.cpu_feature_bits())
	w.write_str(',"logical_cores":')
	w.write_i64(i64(b.env.logical_cores()))
	w.write_str(',"physical_cores":')
	if b.env.physical_known() {
		w.write_i64(i64(b.env.physical_cores()))
	} else {
		w.write_str('null')
	}
	w.write_str(',"is_uniform":')
	if b.env.uniform_known() {
		w.write_bool(b.env.is_uniform())
	} else {
		w.write_str('null')
	}
	w.write_str(',"cache_line_bytes":')
	if b.env.cache_line_known() {
		w.write_u64(u64(b.env.cache_line_bytes()))
	} else {
		w.write_str('null')
	}
	w.write_str(',"l1d_bytes":')
	if b.env.l1d_known() {
		w.write_u64(b.env.l1d_bytes())
	} else {
		w.write_str('null')
	}
	w.write_str(',"l2_bytes":')
	if b.env.l2_known() {
		w.write_u64(b.env.l2_bytes())
	} else {
		w.write_str('null')
	}
	w.write_str(',"l3_bytes":')
	if b.env.l3_known() {
		w.write_u64(b.env.l3_bytes())
	} else {
		w.write_str('null')
	}
	w.write_str(',"pointer_bits":')
	w.write_i64(i64(b.env.pointer_bits()))
	w.write_str(',"is_little_endian":')
	w.write_bool(b.env.is_little_endian())
	w.write_str(',"os_label":')
	w.write_json_label(b.env.os_label())!
	w.write_str(',"toolchain_label":')
	w.write_json_label(b.env.toolchain_label())!
	w.write_str(',"memory_mode":"')
	w.write_str(memory_mode_str(b.env.memory_mode()))
	w.write_str('","build_profile":"')
	w.write_str(build_profile_str(b.env.build_profile()))
	w.write_str('","clock_kind":"')
	w.write_str(clock_kind_str(b.env.clock_kind()))
	w.write_str('","machine_tag":')
	w.write_json_label(b.env.machine_tag())!
	w.write_byte(`}`)

	// unit
	w.write_str(',"unit":{"ops_per_iter":')
	w.write_u64(b.unit.ops_per_iter())
	w.write_str(',"bytes_per_iter":')
	if b.unit.has_bytes() {
		w.write_u64(b.unit.bytes_per_iter())
	} else {
		w.write_str('null')
	}
	w.write_str(',"has_bytes":')
	w.write_bool(b.unit.has_bytes())
	w.write_str(',"unit_label":')
	w.write_json_label(b.unit.unit_label())!
	w.write_byte(`}`)

	// protocol
	w.write_str(',"protocol":{"warmup_policy":"')
	w.write_str(warmup_policy_str(b.protocol.warmup_policy))
	w.write_str('","batch_policy":"')
	w.write_str(batch_policy_str(b.protocol.batch_policy))
	w.write_str('","overhead_policy":"')
	w.write_str(overhead_policy_str(b.protocol.overhead_policy))
	w.write_str('","quality_policy":"')
	w.write_str(quality_policy_str(b.protocol.quality_policy))
	w.write_str('","counter_policy":"')
	w.write_str(counter_policy_str(b.protocol.counter_policy))
	w.write_str('","alloc_policy":"')
	w.write_str(alloc_policy_str(b.protocol.alloc_policy))
	w.write_str('"}')

	// counters
	w.write_str(',"warmup_iters_executed":')
	w.write_u64(b.warmup_iters_executed)
	w.write_str(',"calibrated_iters_per_sample":')
	w.write_u64(b.calibrated_iters_per_sample)
	w.write_str(',"overhead_per_sample_ns":')
	if b.has_overhead {
		w.write_u64(b.overhead_per_sample_ns)
	} else {
		w.write_str('null')
	}
	w.write_str(',"total_elapsed_ns":')
	w.write_u64(b.total_elapsed_ns)
	w.write_str(',"work_sink":')
	w.write_hex_u64(b.work_sink)

	// quality
	w.write_str(',"quality":{"checked":')
	w.write_bool(b.quality.checked)
	w.write_str(',"passed":')
	w.write_bool(b.quality.passed)
	w.write_str(',"output_digest":')
	if b.quality.has_digest {
		w.write_hex_u64(b.quality.output_digest)
	} else {
		w.write_str('null')
	}
	w.write_str(',"score":')
	if b.quality.has_score {
		w.write_f64(b.quality.score)!
	} else {
		w.write_str('null')
	}
	w.write_byte(`}`)

	// summaries
	w.write_str(',"ns_per_op_summary":')
	w.write_summary_json(b.ns_per_op_summary)!
	w.write_str(',"alloc_bytes_per_op_summary":')
	w.write_summary_json(b.alloc_bytes_per_op_summary)!

	// samples
	w.write_str(',"ns_per_op_samples":')
	if b.has_samples() {
		w.write_byte(`[`)
		for i := 0; i < b.ns_per_op_samples.len; i++ {
			if i > 0 {
				w.write_byte(`,`)
			}
			w.write_f64(b.ns_per_op_samples[i])!
		}
		w.write_byte(`]`)
	} else {
		w.write_str('null')
	}
	w.write_str(',"alloc_bytes_samples":')
	if b.has_samples() && b.has_alloc_samples {
		w.write_byte(`[`)
		for i := 0; i < b.alloc_bytes_samples.len; i++ {
			if i > 0 {
				w.write_byte(`,`)
			}
			w.write_f64(b.alloc_bytes_samples[i])!
		}
		w.write_byte(`]`)
	} else {
		w.write_str('null')
	}
	w.write_byte(`}`)
}

fn (mut w BufWriter) write_ci_json(ci analysis.ConfidenceInterval) ! {
	if !ci.valid {
		w.write_str('null')
		return
	}
	w.write_str('{"estimate":')
	w.write_f64(ci.estimate)!
	w.write_str(',"lower":')
	w.write_f64(ci.lower)!
	w.write_str(',"upper":')
	w.write_f64(ci.upper)!
	w.write_str(',"confidence_level":')
	w.write_f64(ci.confidence_level)!
	w.write_str(',"method":"')
	w.write_str(ci_method_str(ci.method))
	w.write_str('"}')
}

fn (mut w BufWriter) write_regression_json(rep &bench.RegressionReport) ! {
	w.write_str('{"baseline_name":')
	w.write_json_label(rep.baseline_name)!
	w.write_str(',"candidate_name":')
	w.write_json_label(rep.candidate_name)!
	w.write_str(',"metric":"')
	w.write_str(metric_kind_str(rep.metric))
	w.write_str('","env_compat":{"compatible":')
	w.write_bool(rep.env_compat.compatible)
	w.write_str(',"arch_match":')
	w.write_bool(rep.env_compat.arch_match)
	w.write_str(',"isa_match":')
	w.write_bool(rep.env_compat.isa_match)
	w.write_str(',"topology_match":')
	w.write_bool(rep.env_compat.topology_match)
	w.write_str(',"cache_match":')
	w.write_bool(rep.env_compat.cache_match)
	w.write_str(',"pointer_endian_match":')
	w.write_bool(rep.env_compat.pointer_endian_match)
	w.write_str(',"os_match":')
	w.write_bool(rep.env_compat.os_match)
	w.write_str(',"toolchain_match":')
	w.write_bool(rep.env_compat.toolchain_match)
	w.write_str(',"memory_mode_match":')
	w.write_bool(rep.env_compat.memory_mode_match)
	w.write_str(',"build_profile_match":')
	w.write_bool(rep.env_compat.build_profile_match)
	w.write_str(',"clock_kind_match":')
	w.write_bool(rep.env_compat.clock_kind_match)
	w.write_str(',"machine_tag_match":')
	w.write_bool(rep.env_compat.machine_tag_match)
	w.write_str('},"protocol_compatible":')
	w.write_bool(rep.protocol_compatible)
	w.write_str(',"unit_compatible":')
	w.write_bool(rep.unit_compatible)
	w.write_str(',"quality_equivalent":')
	w.write_bool(rep.quality_equivalent)
	w.write_str(',"gate_reason":"')
	w.write_str(gate_reason_str(rep.gate_reason))
	w.write_str('","verdict":"')
	w.write_str(verdict_str(rep.verdict))
	w.write_str('","stats":')
	if !rep.stats.valid {
		w.write_str('null')
	} else {
		st := rep.stats
		w.write_str('{"verdict":"')
		w.write_str(verdict_str(st.verdict))
		w.write_str('","inconclusive_reason":"')
		w.write_str(inconclusive_reason_str(st.inconclusive_reason))
		w.write_str('","direction":"')
		w.write_str(direction_str(st.direction))
		w.write_str('","estimator":"')
		w.write_str(estimator_str(st.estimator))
		w.write_str('","confidence_level":')
		w.write_f64(st.confidence_level)!
		w.write_str(',"baseline_summary":')
		w.write_summary_json(st.baseline_summary)!
		w.write_str(',"candidate_summary":')
		w.write_summary_json(st.candidate_summary)!
		w.write_str(',"baseline_estimate":')
		w.write_f64(st.baseline_estimate)!
		w.write_str(',"candidate_estimate":')
		w.write_f64(st.candidate_estimate)!
		w.write_str(',"abs_diff":')
		w.write_f64(st.abs_diff)!
		w.write_str(',"rel_change":')
		if st.has_rel_change {
			w.write_f64(st.rel_change)!
		} else {
			w.write_str('null')
		}
		w.write_str(',"speedup":')
		if st.has_speedup {
			w.write_f64(st.speedup)!
		} else {
			w.write_str('null')
		}
		w.write_str(',"abs_diff_ci":')
		w.write_ci_json(st.abs_diff_ci)!
		w.write_str(',"rel_change_ci":')
		if st.has_rel_change_ci {
			w.write_ci_json(st.rel_change_ci)!
		} else {
			w.write_str('null')
		}
		w.write_str(',"undefined_bootstrap_count":')
		w.write_i64(i64(st.undefined_bootstrap_count))
		w.write_str(',"welch":')
		if !st.welch.valid {
			w.write_str('null')
		} else {
			w.write_str('{"t_stat":')
			if st.welch.has_t_stat {
				w.write_f64(st.welch.t_stat)!
			} else {
				w.write_str('null')
			}
			w.write_str(',"df":')
			w.write_f64(st.welch.df)!
			w.write_str(',"p_value":')
			w.write_f64(st.welch.p_value)!
			w.write_str(',"degenerate":')
			w.write_bool(st.welch.degenerate)
			w.write_byte(`}`)
		}
		w.write_str(',"mann_whitney":')
		if !st.mann_whitney.valid {
			w.write_str('null')
		} else {
			w.write_str('{"u_stat":')
			w.write_f64(st.mann_whitney.u_stat)!
			w.write_str(',"z_stat":')
			w.write_f64(st.mann_whitney.z_stat)!
			w.write_str(',"p_value":')
			w.write_f64(st.mann_whitney.p_value)!
			w.write_str(',"cliffs_delta":')
			w.write_f64(st.mann_whitney.cliffs_delta)!
			w.write_byte(`}`)
		}
		w.write_byte(`}`)
	}
	w.write_byte(`}`)
}

fn (mut w BufWriter) write_baseline_text(b &Baseline) ! {
	w.write_str('baseline: ')
	w.write_plain_label(b.case_name)!
	w.write_str('\nrecorded_at: ')
	w.write_rfc3339(b.recorded_at)!
	w.write_str('\nstorage: ')
	w.write_str(storage_policy_str(b.storage_policy))
	w.write_str(' (samples=')
	w.write_i64(i64(b.ns_per_op_summary.count))
	w.write_str(')\nenv: ')
	w.write_str(arch_str(b.env.arch()))
	w.write_str(' ')
	w.write_plain_label(b.env.os_label())!
	w.write_str(' ')
	w.write_plain_label(b.env.toolchain_label())!
	w.write_str(' ')
	w.write_str(memory_mode_str(b.env.memory_mode()))
	w.write_str('\nns_per_op: mean=')
	w.write_f64(b.ns_per_op_summary.mean)!
	w.write_str(' p50=')
	w.write_f64(b.ns_per_op_summary.p50)!
	w.write_str(' p95=')
	w.write_f64(b.ns_per_op_summary.p95)!
	w.write_str(' p99=')
	w.write_f64(b.ns_per_op_summary.p99)!
	if b.alloc_bytes_per_op_summary.valid {
		w.write_str('\nalloc_bytes_per_op: mean=')
		w.write_f64(b.alloc_bytes_per_op_summary.mean)!
		w.write_str(' p50=')
		w.write_f64(b.alloc_bytes_per_op_summary.p50)!
	}
	w.write_byte(`\n`)
}

// format_json_into renders b as deterministic RFC 8259 JSON into dst without heap allocations.
pub fn format_json_into(b &Baseline, mut dst []u8) !int {
	if b == unsafe { nil } || !b.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'invalid or uninitialized baseline')
	}
	mut cw := BufWriter{
		count_only: true
	}
	cw.write_baseline_json(b)!
	needed := cw.pos
	if dst.len < needed {
		return errors.new_literal(err_buffer_too_small, .invalid_input, 'destination buffer too small for baseline JSON')
	}
	mut w := BufWriter{
		dst:        dst
		count_only: false
	}
	w.write_baseline_json(b)!
	return w.pos
}

// format_regression_json_into renders rep as deterministic RFC 8259 JSON into dst without heap allocations.
pub fn format_regression_json_into(rep &bench.RegressionReport, mut dst []u8) !int {
	if rep == unsafe { nil } || !rep.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'invalid or uninitialized regression report')
	}
	mut cw := BufWriter{
		count_only: true
	}
	cw.write_regression_json(rep)!
	needed := cw.pos
	if dst.len < needed {
		return errors.new_literal(err_buffer_too_small, .invalid_input, 'destination buffer too small for regression JSON')
	}
	mut w := BufWriter{
		dst:        dst
		count_only: false
	}
	w.write_regression_json(rep)!
	return w.pos
}

// format_text_into renders b as a concise deterministic human-readable summary into dst without heap allocations.
pub fn format_text_into(b &Baseline, mut dst []u8) !int {
	if b == unsafe { nil } || !b.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'invalid or uninitialized baseline')
	}
	mut cw := BufWriter{
		count_only: true
	}
	cw.write_baseline_text(b)!
	needed := cw.pos
	if dst.len < needed {
		return errors.new_literal(err_buffer_too_small, .invalid_input, 'destination buffer too small for baseline text')
	}
	mut w := BufWriter{
		dst:        dst
		count_only: false
	}
	w.write_baseline_text(b)!
	return w.pos
}
