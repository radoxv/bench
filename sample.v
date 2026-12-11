module bench

import base.errors
import bench.analysis
import bench.counters
import kernels.units
import math
import time

pub struct FunctionalUnit {
	ops           u64
	bytes         u64
	has_bytes_val bool
	unit_val      units.Unit
	lbl           Label
	valid         bool
}

// new_functional_unit constructs a dimensionless scalar FunctionalUnit.
pub fn new_functional_unit(ops_per_iter u64, unit_label string) !FunctionalUnit {
	return new_dimensional_unit(ops_per_iter, 0, false, units.unit_scalar(), unit_label)
}

// new_byte_functional_unit constructs a byte-throughput FunctionalUnit.
pub fn new_byte_functional_unit(ops_per_iter u64, bytes_per_iter u64, unit_label string) !FunctionalUnit {
	return new_dimensional_unit(ops_per_iter, bytes_per_iter, true, units.unit_byte(),
		unit_label)
}

// new_dimensional_unit constructs a validated FunctionalUnit rejecting affine units.
pub fn new_dimensional_unit(ops_per_iter u64, bytes_per_iter u64, has_bytes bool, work_unit units.Unit, unit_label string) !FunctionalUnit {
	if ops_per_iter == 0 {
		return errors.new_literal(err_invalid_unit, .invalid_input, 'ops_per_iter must be > 0')
	}
	if has_bytes && bytes_per_iter == 0 {
		return errors.new_literal(err_invalid_unit, .invalid_input, 'bytes_per_iter must be > 0 when has_bytes is true')
	}
	if !has_bytes && bytes_per_iter != 0 {
		return errors.new_literal(err_invalid_unit, .invalid_input, 'bytes_per_iter must be 0 when has_bytes is false')
	}
	if !work_unit.is_valid() || work_unit.is_affine() {
		return errors.new_literal(err_invalid_unit, .invalid_input, 'work_unit must be valid and non-affine')
	}
	lbl := new_label(unit_label) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_unit, .invalid_input, 'invalid unit_label')
	}
	return FunctionalUnit{
		ops:           ops_per_iter
		bytes:         bytes_per_iter
		has_bytes_val: has_bytes
		unit_val:      work_unit
		lbl:           lbl
		valid:         true
	}
}

// is_valid reports whether u is a validly constructed FunctionalUnit.
pub fn (u FunctionalUnit) is_valid() bool {
	return u.valid && u.ops > 0 && (!u.has_bytes_val || u.bytes > 0)
		&& (u.has_bytes_val || u.bytes == 0) && u.unit_val.is_valid() && !u.unit_val.is_affine()
		&& !u.lbl.is_empty()
}

// ops_per_iter returns the operations per iteration.
pub fn (u FunctionalUnit) ops_per_iter() u64 {
	return u.ops
}

// bytes_per_iter returns the bytes per iteration (0 when has_bytes is false).
pub fn (u FunctionalUnit) bytes_per_iter() u64 {
	return u.bytes
}

// has_bytes reports whether u tracks byte throughput.
pub fn (u FunctionalUnit) has_bytes() bool {
	return u.has_bytes_val
}

// work_unit returns the dimensional unit of work.
pub fn (u FunctionalUnit) work_unit() units.Unit {
	return u.unit_val
}

// unit_label returns the unit label.
pub fn (u FunctionalUnit) unit_label() Label {
	return u.lbl
}

// compatible_with reports whether u and other are dimensionally and label-compatible.
pub fn (u FunctionalUnit) compatible_with(other FunctionalUnit) bool {
	if !u.is_valid() || !other.is_valid() {
		return false
	}
	if !u.unit_val.dimension().equals(other.unit_val.dimension()) {
		return false
	}
	if math.f64_bits(u.unit_val.scale()) != math.f64_bits(other.unit_val.scale()) {
		return false
	}
	if !u.lbl.equals(other.lbl) {
		return false
	}
	return u.has_bytes_val == other.has_bytes_val
}

pub struct QualityObservation {
pub:
	checked       bool
	passed        bool
	output_digest u64
	has_digest    bool
	score         f64
	has_score     bool
}

pub enum QualityEquivalencePolicy {
	unset
	require_both_passed
	require_digest_match
	require_score_within_tol
	unchecked_acknowledged
}

pub struct Sample {
pub:
	sample_index         int
	iters                u64
	raw_elapsed_ns       u64
	overhead_ns          u64
	has_overhead         bool
	effective_elapsed_ns u64
	ops_per_iter         u64
	bytes_per_iter       u64
	has_bytes            bool
	alloc                counters.AllocDelta
	quality              QualityObservation
	outlier              analysis.OutlierSeverity
	valid                bool
}

// is_valid reports whether s is a validly populated Sample.
pub fn (s Sample) is_valid() bool {
	return s.valid && s.sample_index >= 0 && s.iters > 0 && s.ops_per_iter > 0
		&& (!s.has_bytes || s.bytes_per_iter > 0) && (s.has_bytes || s.bytes_per_iter == 0)
}

// total_ops returns iters * ops_per_iter with overflow checking.
pub fn (s Sample) total_ops() !u64 {
	if !s.is_valid() {
		return errors.new_literal(err_invalid_sample, .invalid_input, 'invalid sample')
	}
	if s.iters > max_u64 / s.ops_per_iter {
		return errors.new_literal(err_overflow, .invalid_input, 'total_ops overflow')
	}
	return s.iters * s.ops_per_iter
}

// total_bytes returns iters * bytes_per_iter when has_bytes is true.
pub fn (s Sample) total_bytes() !u64 {
	if !s.is_valid() {
		return errors.new_literal(err_invalid_sample, .invalid_input, 'invalid sample')
	}
	if !s.has_bytes {
		return errors.new_literal(err_metric_unavailable, .unavailable, 'sample has no byte unit')
	}
	if s.iters > max_u64 / s.bytes_per_iter {
		return errors.new_literal(err_overflow, .invalid_input, 'total_bytes overflow')
	}
	return s.iters * s.bytes_per_iter
}

// ns_per_op returns effective_elapsed_ns divided by total_ops.
pub fn (s Sample) ns_per_op() !f64 {
	ops := s.total_ops()!
	val := f64(s.effective_elapsed_ns) / f64(ops)
	if !math.is_finite(val) {
		return errors.new_literal(err_overflow, .invalid_input, 'ns_per_op overflow')
	}
	return val
}

// ns_per_iter returns effective_elapsed_ns divided by iters.
pub fn (s Sample) ns_per_iter() !f64 {
	if !s.is_valid() {
		return errors.new_literal(err_invalid_sample, .invalid_input, 'invalid sample')
	}
	val := f64(s.effective_elapsed_ns) / f64(s.iters)
	if !math.is_finite(val) {
		return errors.new_literal(err_overflow, .invalid_input, 'ns_per_iter overflow')
	}
	return val
}

// ops_per_sec returns 1e9 / ns_per_op, failing when effective_elapsed_ns == 0.
pub fn (s Sample) ops_per_sec() !f64 {
	ns_op := s.ns_per_op()!
	if s.effective_elapsed_ns == 0 || ns_op <= 0.0 {
		return errors.new_literal(err_metric_unavailable, .unavailable, 'ops_per_sec unavailable for zero elapsed time')
	}
	val := 1e9 / ns_op
	if !math.is_finite(val) {
		return errors.new_literal(err_overflow, .invalid_input, 'ops_per_sec overflow')
	}
	return val
}

// bytes_per_op returns bytes_per_iter / ops_per_iter when has_bytes is true.
pub fn (s Sample) bytes_per_op() !f64 {
	if !s.is_valid() {
		return errors.new_literal(err_invalid_sample, .invalid_input, 'invalid sample')
	}
	if !s.has_bytes {
		return errors.new_literal(err_metric_unavailable, .unavailable, 'bytes_per_op unavailable')
	}
	val := f64(s.bytes_per_iter) / f64(s.ops_per_iter)
	if !math.is_finite(val) {
		return errors.new_literal(err_overflow, .invalid_input, 'bytes_per_op overflow')
	}
	return val
}

// bytes_per_sec returns ops_per_sec * bytes_per_op when has_bytes and elapsed > 0.
pub fn (s Sample) bytes_per_sec() !f64 {
	bop := s.bytes_per_op()!
	ops_s := s.ops_per_sec()!
	val := ops_s * bop
	if !math.is_finite(val) {
		return errors.new_literal(err_overflow, .invalid_input, 'bytes_per_sec overflow')
	}
	return val
}

// ns_per_op_quantity returns ns_per_op as a kernels.units.Quantity.
pub fn (s Sample) ns_per_op_quantity() !units.Quantity {
	ns_op := s.ns_per_op()!
	return units.new_quantity(ns_op, units.unit_nanosecond())
}

// throughput_rate returns total_ops over effective_elapsed_ns as a kernels.units.Rate.
pub fn (s Sample) throughput_rate() !units.Rate {
	ops := s.total_ops()!
	if s.effective_elapsed_ns == 0 {
		return errors.new_literal(err_metric_unavailable, .unavailable, 'throughput_rate unavailable for zero elapsed time')
	}
	if s.effective_elapsed_ns > u64(max_i64) {
		return errors.new_literal(err_overflow, .invalid_input, 'elapsed_ns exceeds time.Duration range')
	}
	return units.new_rate(f64(ops), time.Duration(i64(s.effective_elapsed_ns)))
}

// allocs_per_op returns allocations per operation when allocation tracking is available.
pub fn (s Sample) allocs_per_op() !f64 {
	ops := s.total_ops()!
	if !s.alloc.valid || !s.alloc.available {
		return errors.new_literal(err_metric_unavailable, .unavailable, 'allocs_per_op unavailable')
	}
	val := f64(s.alloc.allocs_delta) / f64(ops)
	if !math.is_finite(val) {
		return errors.new_literal(err_overflow, .invalid_input, 'allocs_per_op overflow')
	}
	return val
}

// alloc_bytes_per_op returns allocated bytes per operation when allocation tracking is available.
pub fn (s Sample) alloc_bytes_per_op() !f64 {
	ops := s.total_ops()!
	if !s.alloc.valid || !s.alloc.available {
		return errors.new_literal(err_metric_unavailable, .unavailable, 'alloc_bytes_per_op unavailable')
	}
	val := f64(s.alloc.bytes_allocated_delta) / f64(ops)
	if !math.is_finite(val) {
		return errors.new_literal(err_overflow, .invalid_input, 'alloc_bytes_per_op overflow')
	}
	return val
}
