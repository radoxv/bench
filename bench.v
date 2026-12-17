module bench

import base.errors
import bench.analysis
import check.numerics
import math

pub const version = '0.4.1'
pub const max_label_len = 64
pub const max_run_samples = 25_000

// Local stable error codes for module bench (50000..50099).
pub const err_invalid_config = 50001
pub const err_uninitialized = 50002
pub const err_invalid_case = 50003
pub const err_invalid_environment = 50004
pub const err_invalid_unit = 50005
pub const err_invalid_sample = 50006
pub const err_workload_failed = 50007
pub const err_quality_failed = 50008
pub const err_environment_mismatch = 50009
pub const err_unit_mismatch = 50010
pub const err_quality_mismatch = 50011
pub const err_metric_unavailable = 50012
pub const err_budget_exceeded = 50013
pub const err_clock_regression = 50014
pub const err_overflow = 50015
pub const err_buffer_too_small = 50016
pub const err_timer_misuse = 50017
pub const err_protocol_mismatch = 50018

// Label stores 1..64 printable ASCII bytes (0x20..0x7e) inline in eight u64 words
// with 0 heap allocations and no fixed-array fields (preventing V 0.5.3 -gc none memdup promotion).
pub struct Label {
	w0  u64
	w1  u64
	w2  u64
	w3  u64
	w4  u64
	w5  u64
	w6  u64
	w7  u64
	len u8
}

fn is_printable_ascii(b u8) bool {
	return b >= 0x20 && b <= 0x7e
}

fn (l Label) raw_byte(index int) u8 {
	word := match index >> 3 {
		0 { l.w0 }
		1 { l.w1 }
		2 { l.w2 }
		3 { l.w3 }
		4 { l.w4 }
		5 { l.w5 }
		6 { l.w6 }
		else { l.w7 }
	}
	shift := u64((index & 7) * 8)
	return u8((word >> shift) & u64(0xff))
}

fn build_label(text string, allow_empty bool) !Label {
	if !allow_empty && text == '' {
		return errors.new_literal(err_invalid_config, .invalid_input, 'label must not be empty')
	}
	if text.len > max_label_len {
		return errors.new_literal(err_invalid_config, .invalid_input, 'label exceeds max_label_len')
	}
	mut w0 := u64(0)
	mut w1 := u64(0)
	mut w2 := u64(0)
	mut w3 := u64(0)
	mut w4 := u64(0)
	mut w5 := u64(0)
	mut w6 := u64(0)
	mut w7 := u64(0)
	for i := 0; i < text.len; i++ {
		b := text[i]
		if !is_printable_ascii(b) {
			return errors.new_literal(err_invalid_config, .invalid_input, 'label contains non-printable ASCII byte')
		}
		shifted := u64(b) << u64((i & 7) * 8)
		match i >> 3 {
			0 { w0 |= shifted }
			1 { w1 |= shifted }
			2 { w2 |= shifted }
			3 { w3 |= shifted }
			4 { w4 |= shifted }
			5 { w5 |= shifted }
			6 { w6 |= shifted }
			else { w7 |= shifted }
		}
	}
	return Label{
		w0:  w0
		w1:  w1
		w2:  w2
		w3:  w3
		w4:  w4
		w5:  w5
		w6:  w6
		w7:  w7
		len: u8(text.len)
	}
}

// new_label constructs a non-empty printable ASCII Label (1..64 bytes).
pub fn new_label(text string) !Label {
	return build_label(text, false)
}

// new_optional_label constructs a printable ASCII Label allowing empty string (0..64 bytes).
pub fn new_optional_label(text string) !Label {
	return build_label(text, true)
}

// is_empty reports whether l has zero length.
pub fn (l Label) is_empty() bool {
	return l.len == 0
}

// len returns the byte length of l.
pub fn (l Label) len() int {
	return int(l.len)
}

// byte_at returns the ASCII byte at index, failing if out of bounds.
pub fn (l Label) byte_at(index int) !u8 {
	if index < 0 || index >= int(l.len) {
		return errors.new_literal(err_invalid_config, .invalid_input, 'label index out of bounds')
	}
	return l.raw_byte(index)
}

// equals reports whether l and other contain identical bytes.
pub fn (l Label) equals(other Label) bool {
	return l.len == other.len && l.w0 == other.w0 && l.w1 == other.w1 && l.w2 == other.w2
		&& l.w3 == other.w3 && l.w4 == other.w4 && l.w5 == other.w5 && l.w6 == other.w6
		&& l.w7 == other.w7
}

// equals_str reports whether l matches text byte-for-byte.
pub fn (l Label) equals_str(text string) bool {
	if int(l.len) != text.len {
		return false
	}
	for i := 0; i < text.len; i++ {
		if l.raw_byte(i) != text[i] {
			return false
		}
	}
	return true
}

// format_into writes l into dst without allocating, failing if dst is too small.
pub fn (l Label) format_into(mut dst []u8) !int {
	n := int(l.len)
	if dst.len < n {
		return errors.new_literal(err_buffer_too_small, .invalid_input, 'destination buffer too small for label')
	}
	for i := 0; i < n; i++ {
		dst[i] = l.raw_byte(i)
	}
	return n
}

pub enum MetricKind {
	unset
	ns_per_op
	ops_per_sec
	bytes_per_sec
	alloc_bytes_per_op
	allocs_per_op
}

pub enum MismatchPolicy {
	unset
	fail_error
	mark_inconclusive
}

pub enum GateReason {
	none
	environment_mismatch
	protocol_mismatch
	unit_mismatch
	quality_mismatch
	metric_unavailable
}

pub struct CompareSeries {
pub:
	name      Label
	env       Environment
	unit      FunctionalUnit
	protocol  RunProtocol
	quality   QualityObservation
	values    []f64
	available bool
	valid     bool
}

pub struct BenchCompareConfig {
pub:
	metric          MetricKind
	analysis        analysis.CompareConfig
	env_policy      EnvCompatibilityPolicy
	quality_policy  QualityEquivalencePolicy
	quality_tol     numerics.Tolerance
	quality_mode    numerics.NumericMode
	mismatch_policy MismatchPolicy
}

pub struct RegressionReport {
pub:
	baseline_name       Label
	candidate_name      Label
	metric              MetricKind
	env_compat          EnvCompatibilityReport
	protocol_compatible bool
	unit_compatible     bool
	quality_equivalent  bool
	gate_reason         GateReason
	stats               analysis.ComparisonStats
	verdict             analysis.Verdict
	valid               bool
}

fn is_zero_tolerance(t numerics.Tolerance) bool {
	return t.rule == .unset && t.rel_scale == .unset && t.abs_tol == 0.0 && t.rel_tol == 0.0
		&& t.max_ulps == 0
}

fn is_zero_numeric_mode(m numerics.NumericMode) bool {
	return m.nan_policy == .unset && m.inf_policy == .unset && m.signed_zero == .unset
		&& m.subnormal_policy == .unset
}

fn validate_bench_compare_config(cfg BenchCompareConfig) ! {
	if cfg.metric == .unset || cfg.env_policy == .unset || cfg.quality_policy == .unset
		|| cfg.mismatch_policy == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'unset bench compare config field')
	}
	match cfg.metric {
		.ns_per_op, .alloc_bytes_per_op, .allocs_per_op {
			if cfg.analysis.direction != .lower_is_better {
				return errors.new_literal(err_invalid_config, .invalid_input, 'metric requires lower_is_better direction')
			}
		}
		.ops_per_sec, .bytes_per_sec {
			if cfg.analysis.direction != .higher_is_better {
				return errors.new_literal(err_invalid_config, .invalid_input, 'metric requires higher_is_better direction')
			}
		}
		.unset {
			return errors.new_literal(err_invalid_config, .invalid_input, 'unset metric')
		}
	}

	if cfg.quality_policy == .require_score_within_tol {
		cfg.quality_mode.validate() or {
			errors.destroy_error(err)
			return errors.new_literal(err_invalid_config, .invalid_input, 'invalid quality_mode')
		}
		if cfg.quality_mode.nan_policy == .equal_any_nan {
			return errors.new_literal(err_invalid_config, .invalid_input, 'equal_any_nan forbidden for quality_mode')
		}
		cfg.quality_tol.validate() or {
			errors.destroy_error(err)
			return errors.new_literal(err_invalid_config, .invalid_input, 'invalid quality_tol')
		}
	} else {
		if !is_zero_tolerance(cfg.quality_tol) || !is_zero_numeric_mode(cfg.quality_mode) {
			return errors.new_literal(err_invalid_config, .invalid_input, 'quality_tol and quality_mode must be zero unless require_score_within_tol')
		}
	}
	cfg.analysis.validate()!
}

fn check_quality_equivalence(base QualityObservation, cand QualityObservation, cfg BenchCompareConfig) bool {
	return match cfg.quality_policy {
		.require_both_passed {
			base.checked && base.passed && cand.checked && cand.passed
		}
		.require_digest_match {
			base.has_digest && cand.has_digest && base.output_digest == cand.output_digest
				&& (!base.checked || base.passed) && (!cand.checked || cand.passed)
		}
		.require_score_within_tol {
			if !base.has_score || !cand.has_score {
				false
			} else if !math.is_finite(base.score) || !math.is_finite(cand.score) {
				false
			} else {
				rep := numerics.compare(cand.score, base.score, cfg.quality_tol, cfg.quality_mode) or {
					errors.destroy_error(err)
					return false
				}
				rep.passed
			}
		}
		.unchecked_acknowledged {
			true
		}
		.unset {
			false
		}
	}
}

// compare compares two RunReports under explicit environment, protocol, unit, quality, and statistical gates.
pub fn compare(baseline &RunReport, candidate &RunReport, cfg BenchCompareConfig) !RegressionReport {
	validate_bench_compare_config(cfg)!
	if baseline == unsafe { nil } || !baseline.is_valid() || candidate == unsafe { nil }
		|| !candidate.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'invalid or uninitialized RunReport')
	}

	base_n := baseline.sample_count()
	cand_n := candidate.sample_count()
	mut base_vals := []f64{len: base_n, cap: base_n}
	defer {
		unsafe { base_vals.free() }
	}
	mut cand_vals := []f64{len: cand_n, cap: cand_n}
	defer {
		unsafe { cand_vals.free() }
	}

	mut base_avail := true
	baseline.copy_metric_into(cfg.metric, mut base_vals) or {
		if err.code() != err_metric_unavailable {
			return err
		}
		errors.destroy_error(err)
		base_avail = false
	}

	mut cand_avail := true
	candidate.copy_metric_into(cfg.metric, mut cand_vals) or {
		if err.code() != err_metric_unavailable {
			return err
		}
		errors.destroy_error(err)
		cand_avail = false
	}

	return compare_series(CompareSeries{
		name:      baseline.case_name
		env:       baseline.env
		unit:      baseline.unit
		protocol:  baseline.protocol
		quality:   baseline.quality
		values:    base_vals
		available: base_avail
		valid:     true
	}, CompareSeries{
		name:      candidate.case_name
		env:       candidate.env
		unit:      candidate.unit
		protocol:  candidate.protocol
		quality:   candidate.quality
		values:    cand_vals
		available: cand_avail
		valid:     true
	}, cfg)
}

// compare_series validates inputs before applying the unified 5-gate regression pipeline.
pub fn compare_series(baseline CompareSeries, candidate CompareSeries, cfg BenchCompareConfig) !RegressionReport {
	validate_bench_compare_config(cfg)!
	if !baseline.valid || !candidate.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'invalid CompareSeries')
	}
	baseline.protocol.validate()!
	candidate.protocol.validate()!
	if baseline.values.len == 0 || candidate.values.len == 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'CompareSeries must have samples')
	}

	env_compat := check_environment_compatibility(baseline.env, candidate.env, cfg.env_policy)!
	if !env_compat.compatible {
		if cfg.mismatch_policy == .fail_error {
			return errors.new_literal(err_environment_mismatch, .conflict, 'environment mismatch')
		}
		return RegressionReport{
			baseline_name:  baseline.name
			candidate_name: candidate.name
			metric:         cfg.metric
			env_compat:     env_compat
			gate_reason:    .environment_mismatch
			verdict:        .inconclusive
			valid:          true
		}
	}

	protocol_ok := cfg.env_policy == .allow_cross_machine
		|| baseline.protocol.overhead_policy == candidate.protocol.overhead_policy
	if !protocol_ok {
		if cfg.mismatch_policy == .fail_error {
			return errors.new_literal(err_protocol_mismatch, .conflict, 'protocol overhead policy mismatch')
		}
		return RegressionReport{
			baseline_name:       baseline.name
			candidate_name:      candidate.name
			metric:              cfg.metric
			env_compat:          env_compat
			protocol_compatible: false
			gate_reason:         .protocol_mismatch
			verdict:             .inconclusive
			valid:               true
		}
	}

	unit_ok := baseline.unit.compatible_with(candidate.unit)
	if !unit_ok {
		if cfg.mismatch_policy == .fail_error {
			return errors.new_literal(err_unit_mismatch, .conflict, 'functional unit mismatch')
		}
		return RegressionReport{
			baseline_name:       baseline.name
			candidate_name:      candidate.name
			metric:              cfg.metric
			env_compat:          env_compat
			protocol_compatible: true
			unit_compatible:     false
			gate_reason:         .unit_mismatch
			verdict:             .inconclusive
			valid:               true
		}
	}

	quality_ok := check_quality_equivalence(baseline.quality, candidate.quality, cfg)
	if !quality_ok {
		if cfg.mismatch_policy == .fail_error {
			return errors.new_literal(err_quality_mismatch, .conflict, 'quality equivalence failed')
		}
		return RegressionReport{
			baseline_name:       baseline.name
			candidate_name:      candidate.name
			metric:              cfg.metric
			env_compat:          env_compat
			protocol_compatible: true
			unit_compatible:     true
			quality_equivalent:  false
			gate_reason:         .quality_mismatch
			verdict:             .inconclusive
			valid:               true
		}
	}

	if !baseline.available || !candidate.available {
		if cfg.mismatch_policy == .fail_error {
			return errors.new_literal(err_metric_unavailable, .unavailable, 'metric unavailable')
		}
		return RegressionReport{
			baseline_name:       baseline.name
			candidate_name:      candidate.name
			metric:              cfg.metric
			env_compat:          env_compat
			protocol_compatible: true
			unit_compatible:     true
			quality_equivalent:  true
			gate_reason:         .metric_unavailable
			verdict:             .inconclusive
			valid:               true
		}
	}

	stats := analysis.compare_samples(baseline.values, candidate.values, cfg.analysis)!
	return RegressionReport{
		baseline_name:       baseline.name
		candidate_name:      candidate.name
		metric:              cfg.metric
		env_compat:          env_compat
		protocol_compatible: true
		unit_compatible:     true
		quality_equivalent:  true
		gate_reason:         .none
		stats:               stats
		verdict:             stats.verdict
		valid:               true
	}
}
