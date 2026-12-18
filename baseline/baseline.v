module baseline

import base.clock
import base.errors
import base.realtime
import bench
import bench.analysis
import kernels.bits
import kernels.cpu
import kernels.units
import math
import memory

#include "@DIR/baseline_io.h"

fn C.bench_baseline_pid() u64
fn C.bench_baseline_next_seq() u64
fn C.bench_baseline_mkdir_single(path &char) i32
fn C.bench_baseline_write_atomic(path &char, tmp_path &char, data &u8, len u64) i32
fn C.bench_baseline_read_file(path &char, dst &u8, cap u64, out_len &u64) i32
fn C.bench_baseline_remove_file(path &char) i32
fn C.bench_baseline_fmt_f64(v f64, buf &char, cap u32) i32

const bench_io_ok = i32(0)
const bench_io_too_large = i32(2)
const bench_io_exists = i32(3)

pub const wire_magic = 'RBNCH001'
pub const schema_version = u16(1)
pub const max_baseline_samples = 25_000
pub const max_baseline_frame_bytes = 4 * 1024 * 1024 // 4 MiB ceiling

// Local stable error codes for module bench.baseline (50300..50399).
pub const err_invalid_config = 50301
pub const err_uninitialized = 50302
pub const err_corrupt_baseline = 50303
pub const err_unsupported_version = 50304
pub const err_checksum_mismatch = 50305
pub const err_buffer_too_small = 50306
pub const err_io_failed = 50307
pub const err_limit_exceeded = 50308
pub const err_missing_samples = 50309

const wire_header_len = 18
const wire_trailer_len = 4
const wire_min_frame_len = wire_header_len + wire_trailer_len
const wire_summary_len = 179
const wire_valid_flags_mask = u32(0x1ffff)

const flag_has_samples = u32(1) << 0
const flag_has_alloc_summary = u32(1) << 1
const flag_has_alloc_samples = u32(1) << 2
const flag_has_overhead = u32(1) << 3
const flag_has_bytes = u32(1) << 4
const flag_physical_known = u32(1) << 5
const flag_uniform_known = u32(1) << 6
const flag_is_uniform = u32(1) << 7
const flag_cache_line_known = u32(1) << 8
const flag_l1d_known = u32(1) << 9
const flag_l2_known = u32(1) << 10
const flag_l3_known = u32(1) << 11
const flag_is_little_endian = u32(1) << 12
const flag_quality_checked = u32(1) << 13
const flag_quality_passed = u32(1) << 14
const flag_quality_has_digest = u32(1) << 15
const flag_quality_has_score = u32(1) << 16

const summary_flag_has_dispersion = u8(1) << 0
const summary_flag_cv_valid = u8(1) << 1
const summary_valid_flags_mask = u8(0x03)

pub enum StoragePolicy {
	unset
	summary_only
	summary_and_samples
}

pub struct Baseline {
pub:
	schema_ver                  u16
	storage_policy              StoragePolicy
	recorded_at                 clock.Timestamp
	case_name                   bench.Label
	env                         bench.Environment
	unit                        bench.FunctionalUnit
	protocol                    bench.RunProtocol
	warmup_iters_executed       u64
	calibrated_iters_per_sample u64
	overhead_per_sample_ns      u64
	has_overhead                bool
	total_elapsed_ns            u64
	ns_per_op_summary           analysis.DistributionSummary
	alloc_bytes_per_op_summary  analysis.DistributionSummary
	quality                     bench.QualityObservation
	work_sink                   u64
	valid                       bool
mut:
	ns_per_op_samples   []f64
	alloc_bytes_samples []f64
	has_alloc_samples   bool
}

// from_report constructs a single-owner Baseline snapshot from a live RunReport.
pub fn from_report(report &bench.RunReport, recorded_at clock.Timestamp, policy StoragePolicy) !Baseline {
	if report == unsafe { nil } || !report.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'invalid or uninitialized RunReport')
	}
	report.protocol.validate() or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid RunReport protocol')
	}
	if !recorded_at.is_valid() {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid recorded_at timestamp')
	}
	if policy !in [.summary_only, .summary_and_samples] {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid storage policy')
	}
	n := report.sample_count()
	if n < 1 || n > max_baseline_samples {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'sample count out of range')
	}
	if !report.ns_per_op_summary.valid || report.ns_per_op_summary.count != n {
		return errors.new_literal(err_uninitialized, .invalid_input, 'invalid ns_per_op_summary in RunReport')
	}

	has_alloc_summary := report.alloc_bytes_per_op_summary.valid
	mut ns_samples := []f64{}
	mut alloc_samples := []f64{}
	mut has_alloc_samples := false
	mut ok := false
	defer {
		if !ok {
			if ns_samples.len > 0 || ns_samples.cap > 0 {
				unsafe { ns_samples.free() }
			}
			if alloc_samples.len > 0 || alloc_samples.cap > 0 {
				unsafe { alloc_samples.free() }
			}
		}
	}

	if policy == .summary_and_samples {
		if !memory.check_array_metadata_cap(n, u64(sizeof(f64))) {
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'sample count exceeds array capacity')
		}
		ns_samples = []f64{len: n, cap: n}
		report.copy_ns_per_op_into(mut ns_samples)!
		if has_alloc_summary {
			alloc_samples = []f64{len: n, cap: n}
			report.copy_metric_into(.alloc_bytes_per_op, mut alloc_samples)!
			has_alloc_samples = true
		}
	}

	ok = true
	return Baseline{
		schema_ver:                  schema_version
		storage_policy:              policy
		recorded_at:                 recorded_at
		case_name:                   report.case_name
		env:                         report.env
		unit:                        report.unit
		protocol:                    report.protocol
		warmup_iters_executed:       report.warmup_iters_executed
		calibrated_iters_per_sample: report.calibrated_iters_per_sample
		overhead_per_sample_ns:      report.overhead_per_sample_ns
		has_overhead:                report.has_overhead
		total_elapsed_ns:            report.total_elapsed_ns
		ns_per_op_summary:           report.ns_per_op_summary
		alloc_bytes_per_op_summary:  report.alloc_bytes_per_op_summary
		quality:                     report.quality
		work_sink:                   report.work_sink
		valid:                       true
		ns_per_op_samples:           ns_samples
		alloc_bytes_samples:         alloc_samples
		has_alloc_samples:           has_alloc_samples
	}
}

// is_valid reports whether b is a live, valid Baseline.
pub fn (b &Baseline) is_valid() bool {
	if b == unsafe { nil } || !b.valid || b.schema_ver != schema_version
		|| b.storage_policy !in [.summary_only, .summary_and_samples]
		|| !b.recorded_at.is_valid() || b.case_name.is_empty()
		|| !b.env.is_valid() || !b.unit.is_valid() || !b.ns_per_op_summary.valid
		|| b.ns_per_op_summary.count < 1 || b.ns_per_op_summary.count > max_baseline_samples {
		return false
	}
	b.protocol.validate() or {
		errors.destroy_error(err)
		return false
	}
	if b.storage_policy == .summary_and_samples {
		if b.ns_per_op_samples.len != b.ns_per_op_summary.count {
			return false
		}
		if b.has_alloc_samples {
			if !b.alloc_bytes_per_op_summary.valid
				|| b.alloc_bytes_samples.len != b.ns_per_op_summary.count {
				return false
			}
		} else if b.alloc_bytes_samples.len != 0 {
			return false
		}
	} else {
		if b.ns_per_op_samples.len != 0 || b.has_alloc_samples || b.alloc_bytes_samples.len != 0 {
			return false
		}
	}
	return true
}

// has_samples reports whether b stores raw sample arrays.
pub fn (b &Baseline) has_samples() bool {
	return b.is_valid() && b.storage_policy == .summary_and_samples && b.ns_per_op_samples.len > 0
}

// sample_count returns the number of stored samples (0 when summary_only or invalid).
pub fn (b &Baseline) sample_count() int {
	if !b.has_samples() {
		return 0
	}
	return b.ns_per_op_samples.len
}

// ns_per_op_view returns a borrowed non-owning view of ns_per_op samples (never free).
pub fn (b &Baseline) ns_per_op_view() []f64 {
	if !b.has_samples() {
		return []f64{}
	}
	return b.ns_per_op_samples
}

// alloc_bytes_view returns a borrowed non-owning view of alloc_bytes_per_op samples (never free).
pub fn (b &Baseline) alloc_bytes_view() []f64 {
	if !b.has_samples() || !b.has_alloc_samples {
		return []f64{}
	}
	return b.alloc_bytes_samples
}

// destroy frees owned sample slices and zeroes b idempotently.
pub fn (mut b Baseline) destroy() {
	if b.ns_per_op_samples.len > 0 || b.ns_per_op_samples.cap > 0 {
		unsafe { b.ns_per_op_samples.free() }
	}
	if b.alloc_bytes_samples.len > 0 || b.alloc_bytes_samples.cap > 0 {
		unsafe { b.alloc_bytes_samples.free() }
	}
	b = Baseline{}
}

fn put_u16_le(mut dst []u8, pos int, v u16) {
	dst[pos] = u8(v & 0xff)
	dst[pos + 1] = u8((v >> 8) & 0xff)
}

fn put_u32_le(mut dst []u8, pos int, v u32) {
	dst[pos] = u8(v & 0xff)
	dst[pos + 1] = u8((v >> 8) & 0xff)
	dst[pos + 2] = u8((v >> 16) & 0xff)
	dst[pos + 3] = u8((v >> 24) & 0xff)
}

fn put_i32_le(mut dst []u8, pos int, v i32) {
	put_u32_le(mut dst, pos, u32(v))
}

fn put_u64_le(mut dst []u8, pos int, v u64) {
	dst[pos] = u8(v & 0xff)
	dst[pos + 1] = u8((v >> 8) & 0xff)
	dst[pos + 2] = u8((v >> 16) & 0xff)
	dst[pos + 3] = u8((v >> 24) & 0xff)
	dst[pos + 4] = u8((v >> 32) & 0xff)
	dst[pos + 5] = u8((v >> 40) & 0xff)
	dst[pos + 6] = u8((v >> 48) & 0xff)
	dst[pos + 7] = u8((v >> 56) & 0xff)
}

fn put_i64_le(mut dst []u8, pos int, v i64) {
	put_u64_le(mut dst, pos, u64(v))
}

fn put_f64_le(mut dst []u8, pos int, v f64) {
	put_u64_le(mut dst, pos, math.f64_bits(v))
}

fn get_u16_le(src []u8, pos int) u16 {
	return u16(src[pos]) | (u16(src[pos + 1]) << 8)
}

fn get_u32_le(src []u8, pos int) u32 {
	return u32(src[pos]) | (u32(src[pos + 1]) << 8) | (u32(src[pos + 2]) << 16) | (u32(src[pos + 3]) << 24)
}

fn get_i32_le(src []u8, pos int) i32 {
	return i32(get_u32_le(src, pos))
}

fn get_u64_le(src []u8, pos int) u64 {
	return u64(src[pos]) | (u64(src[pos + 1]) << 8) | (u64(src[pos + 2]) << 16) | (u64(src[pos + 3]) << 24) | (u64(src[pos + 4]) << 32) | (u64(src[pos + 5]) << 40) | (u64(src[pos + 6]) << 48) | (u64(src[pos + 7]) << 56)
}

fn get_i64_le(src []u8, pos int) i64 {
	return i64(get_u64_le(src, pos))
}

fn get_f64_le(src []u8, pos int) f64 {
	return math.f64_from_bits(get_u64_le(src, pos))
}

fn put_label(mut dst []u8, pos int, lbl bench.Label) !int {
	n := lbl.len()
	dst[pos] = u8(n)
	if n > 0 {
		_ = lbl.format_into(mut dst[pos + 1..pos + 1 + n])!
	}
	return pos + 1 + n
}

fn put_summary(mut dst []u8, pos int, s analysis.DistributionSummary) int {
	mut p := pos
	put_u32_le(mut dst, p, u32(s.count))
	p += 4
	dst[p] = u8(int(s.quantile_method))
	p++
	dst[p] = u8(int(s.outlier_policy))
	p++
	mut sflags := u8(0)
	if s.has_dispersion {
		sflags |= summary_flag_has_dispersion
	}
	if s.cv_valid {
		sflags |= summary_flag_cv_valid
	}
	dst[p] = sflags
	p++

	vals := [
		s.min,
		s.max,
		s.mean,
		s.variance,
		s.std_dev,
		s.std_err,
		s.trimmed_mean,
		s.trim_fraction,
		s.p05,
		s.p25,
		s.p50,
		s.p75,
		s.p90,
		s.p95,
		s.p99,
		s.p999,
		s.iqr,
		s.mad,
		s.cv,
	]!
	for v in vals {
		put_f64_le(mut dst, p, v)
		p += 8
	}
	put_u32_le(mut dst, p, u32(s.low_mild_outliers))
	p += 4
	put_u32_le(mut dst, p, u32(s.low_severe_outliers))
	p += 4
	put_u32_le(mut dst, p, u32(s.high_mild_outliers))
	p += 4
	put_u32_le(mut dst, p, u32(s.high_severe_outliers))
	p += 4
	put_u32_le(mut dst, p, u32(s.total_outliers))
	p += 4
	return p
}

fn compute_payload_len(b &Baseline) !int {
	mut n := u64(0)
	n += 19 // recorded_at
	n += u64(1 + b.case_name.len())
	n += 49 // Environment fixed fields
	n += u64(1 + b.env.os_label().len())
	n += u64(1 + b.env.toolchain_label().len())
	n += u64(1 + b.env.machine_tag().len())
	n += 6 // RunProtocol
	n += 40 // FunctionalUnit fixed fields
	n += u64(1 + b.unit.unit_label().len())
	n += 40 // Run counters
	n += 16 // QualityObservation
	n += u64(wire_summary_len) // ns_per_op_summary
	if b.alloc_bytes_per_op_summary.valid {
		n += u64(wire_summary_len)
	}
	if b.storage_policy == .summary_and_samples {
		n += 4
		n += u64(b.ns_per_op_samples.len) * 8
		if b.has_alloc_samples {
			n += u64(b.alloc_bytes_samples.len) * 8
		}
	}
	total := u64(wire_header_len) + n + u64(wire_trailer_len)
	if total > u64(max_baseline_frame_bytes) {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'baseline frame exceeds max_baseline_frame_bytes')
	}
	return int(n)
}

fn round_half_to_even_nonneg(x f64) f64 {
	f := math.floor(x)
	frac := x - f
	if frac > 0.5 {
		return f + 1.0
	}
	if frac < 0.5 {
		return f
	}
	return if math.mod(f, 2.0) == 0.0 { f } else { f + 1.0 }
}

struct SmallExactSum {
mut:
	partials [16]f64
	len      int
}

fn (mut es SmallExactSum) add(x_in f64) {
	mut x := x_in
	if x == 0.0 {
		return
	}
	mut i := 0
	for j := 0; j < es.len; j++ {
		mut y := es.partials[j]
		if math.abs(x) < math.abs(y) {
			tmp := x
			x = y
			y = tmp
		}
		hi := x + y
		lo := y - (hi - x)
		if lo != 0.0 {
			es.partials[i] = lo
			i++
		}
		x = hi
	}
	if i < 16 {
		es.partials[i] = x
		i++
	} else {
		es.partials[15] += x
	}
	es.len = i
}

fn (es SmallExactSum) total() f64 {
	if es.len == 0 {
		return 0.0
	}
	mut hi := es.partials[es.len - 1]
	for j := es.len - 2; j >= 0; j-- {
		yr := es.partials[j]
		x := hi
		hi = x + yr
		lo := yr - (hi - x)
		if lo != 0.0 {
			next_sign := if j > 0 { es.partials[j - 1] } else { 0.0 }
			if (lo < 0.0 && next_sign < 0.0) || (lo > 0.0 && next_sign > 0.0) {
				y := lo * 2.0
				adj := hi + y
				if y == adj - hi {
					hi = adj
				}
			}
			break
		}
	}
	return hi
}

// pair_current_dispersion mirrors analysis.summarize([a, b]) dispersion for 0 <= a < b < 2e-150
// using stack-only Shewchuk expansions with 0 heap allocations.
fn pair_current_dispersion(a f64, b f64) (f64, f64, f64) {
	scale_exp := if b > 0.0 && b < 1e-290 { 100 } else { 0 }
	xa := if scale_exp != 0 { math.ldexp(a, scale_exp) } else { a }
	xb := if scale_exp != 0 { math.ldexp(b, scale_exp) } else { b }
	mut es := SmallExactSum{}
	es.add(xa)
	es.add(xb)
	mean_hi := es.total() / 2.0
	m_hi := math.f64_from_bits(math.f64_bits(mean_hi) & u64(0xffff_ffff_f800_0000))
	m_lo := mean_hi - m_hi
	mut res := SmallExactSum{}
	for i := 0; i < es.len; i++ {
		res.add(es.partials[i])
	}
	res.add(-(m_hi * 2.0))
	res.add(-(m_lo * 2.0))
	mean_lo := res.total() / 2.0
	d0 := (xa - mean_hi) - mean_lo
	d1 := (xb - mean_hi) - mean_lo
	max_dev := math.max(math.abs(d0), math.abs(d1))
	if max_dev == 0.0 {
		return 0.0, 0.0, 0.0
	}
	u0 := d0 / max_dev
	u1 := d1 / max_dev
	mut ss := SmallExactSum{}
	ss.add(u0 * u0)
	ss.add(u1 * u1)
	inv_df := ss.total()
	sd_s := math.sqrt(inv_df) * max_dev
	sd := if scale_exp != 0 { math.ldexp(sd_s, -scale_exp) } else { sd_s }
	vv_s := inv_df * max_dev * max_dev
	vv := if scale_exp != 0 { math.ldexp(vv_s, -2 * scale_exp) } else { vv_s }
	se_s := sd_s / math.sqrt(2.0)
	se := if scale_exp != 0 { math.ldexp(se_s, -scale_exp) } else { se_s }
	return vv, sd, se
}

// triple_current_dispersion mirrors analysis.summarize([a, b, c]) dispersion for 0 <= a <= b <= c < 2e-150
// using stack-only Shewchuk expansions with 0 heap allocations.
fn triple_current_dispersion(a f64, b f64, c f64) (f64, f64, f64) {
	scale_exp := if c > 0.0 && c < 1e-290 { 100 } else { 0 }
	xa := if scale_exp != 0 { math.ldexp(a, scale_exp) } else { a }
	xb := if scale_exp != 0 { math.ldexp(b, scale_exp) } else { b }
	xc := if scale_exp != 0 { math.ldexp(c, scale_exp) } else { c }
	mut es := SmallExactSum{}
	es.add(xa)
	es.add(xb)
	es.add(xc)
	mean_hi := es.total() / 3.0
	m_hi := math.f64_from_bits(math.f64_bits(mean_hi) & u64(0xffff_ffff_f800_0000))
	m_lo := mean_hi - m_hi
	mut res := SmallExactSum{}
	for i := 0; i < es.len; i++ {
		res.add(es.partials[i])
	}
	res.add(-(m_hi * 3.0))
	res.add(-(m_lo * 3.0))
	mean_lo := res.total() / 3.0
	d0 := (xa - mean_hi) - mean_lo
	d1 := (xb - mean_hi) - mean_lo
	d2 := (xc - mean_hi) - mean_lo
	max_dev := math.max(math.abs(d0), math.max(math.abs(d1), math.abs(d2)))
	if max_dev == 0.0 {
		return 0.0, 0.0, 0.0
	}
	u0 := d0 / max_dev
	u1 := d1 / max_dev
	u2 := d2 / max_dev
	mut ss := SmallExactSum{}
	ss.add(u0 * u0)
	ss.add(u1 * u1)
	ss.add(u2 * u2)
	inv_df := ss.total() / 2.0
	sd_s := math.sqrt(inv_df) * max_dev
	sd := if scale_exp != 0 { math.ldexp(sd_s, -scale_exp) } else { sd_s }
	vv_s := inv_df * max_dev * max_dev
	vv := if scale_exp != 0 { math.ldexp(vv_s, -2 * scale_exp) } else { vv_s }
	se_s := sd_s / math.sqrt(3.0)
	se := if scale_exp != 0 { math.ldexp(se_s, -scale_exp) } else { se_s }
	return vv, sd, se
}

fn welford_triple_dispersions(x0 f64, x1 f64, x2 f64, sq3 f64) (f64, f64, f64, f64, f64, f64) {
	mut m := x0
	d1 := x1 - m
	m += d1 / 2.0
	m2_1 := d1 * (x1 - m)
	d2 := x2 - m
	m += d2 / 3.0
	d2_2 := x2 - m
	// Real compiler barrier (bench.black_box_f64) prevents FMA contraction under -O2 -mfma
	// for the unfused branch, while math.fma computes the exact contracted legacy accumulation.
	p2 := bench.black_box_f64(d2 * d2_2)
	v_u_raw := (m2_1 + p2) / 2.0
	v_u := if v_u_raw == 0.0 { 0.0 } else { v_u_raw }
	sd_u := math.sqrt(v_u)
	se_u := sd_u / sq3
	v_f_raw := math.fma(d2, d2_2, m2_1) / 2.0
	v_f := if v_f_raw == 0.0 { 0.0 } else { v_f_raw }
	sd_f := math.sqrt(v_f)
	se_f := sd_f / sq3
	return v_u, sd_u, se_u, v_f, sd_f, se_f
}

fn summary_wire_error(s analysis.DistributionSummary) string {
	if s.has_dispersion != (s.count >= 2) {
		return 'invalid summary dispersion flag'
	}
	vals := [s.min, s.max, s.mean, s.variance, s.std_dev, s.std_err, s.trimmed_mean, s.trim_fraction,
		s.p05, s.p25, s.p50, s.p75, s.p90, s.p95, s.p99, s.p999, s.iqr, s.mad, s.cv]!
	for v in vals {
		if !math.is_finite(v) {
			return 'non-finite summary value'
		}
	}
	if s.trim_fraction < 0.0 || s.trim_fraction >= 0.5 {
		return 'invalid summary trim_fraction'
	}
	if s.min < 0.0 || s.variance < 0.0 || s.std_dev < 0.0 || s.std_err < 0.0 || s.iqr < 0.0
		|| s.mad < 0.0 || s.cv < 0.0 {
		return 'negative non-negative summary field'
	}
	if s.min > s.p05 || s.p05 > s.p25 || s.p25 > s.p50 || s.p50 > s.p75 || s.p75 > s.p90
		|| s.p90 > s.p95 || s.p95 > s.p99 || s.p99 > s.p999 || s.p999 > s.max {
		return 'quantile monotonicity violation'
	}
	if s.mean < s.min || s.mean > s.max || s.trimmed_mean < s.min || s.trimmed_mean > s.max {
		return 'mean out of [min, max] bounds'
	}
	if s.cv_valid && (!s.has_dispersion || s.mean == 0.0) {
		return 'invalid cv_valid flag'
	}
	if !s.has_dispersion && (s.variance != 0.0 || s.std_dev != 0.0 || s.std_err != 0.0) {
		return 'non-zero dispersion without has_dispersion'
	}
	if s.has_dispersion {
		if s.variance >= 1e-300 {
			exp_sd := math.sqrt(s.variance)
			if math.abs(s.std_dev - exp_sd) > 1e-12 * exp_sd {
				return 'std_dev does not match sqrt(variance)'
			}
		} else {
			sd_z := math.ldexp(s.std_dev, 537)
			var_u := math.ldexp(s.variance, 1074)
			if !math.is_finite(sd_z)
				|| math.abs(sd_z * sd_z - var_u) > 0.5 + 4e-12 * math.max(1.0, var_u) {
				return 'std_dev does not match sqrt(variance)'
			}
		}
		min_norm := math.ldexp(1.0, -1022)
		sqn := math.sqrt(f64(s.count))
		exp_se := s.std_dev / sqn
		if exp_se >= 1e-300 {
			if math.abs(s.std_err - exp_se) > 1e-12 * exp_se {
				return 'std_err does not match std_dev / sqrt(count)'
			}
		} else if s.std_dev == 0.0 {
			if s.std_err != 0.0 {
				return 'std_err does not match std_dev / sqrt(count)'
			}
		} else if s.std_dev <= min_norm {
			// Exact IEEE-754 monotonicity bound on pre-rounding scaled sd_s in 2^100 coordinates,
			// intersected with the exact [min_spread, max_popoviciu] range of samples in [min, max].
			sd_100 := math.ldexp(s.std_dev, 100)
			half_u_100 := math.ldexp(0.5, -974)
			sd_odd := (math.f64_bits(s.std_dev) & u64(1)) == u64(1)
			mut sd_lo_100 := sd_100 - half_u_100
			mut sd_hi_100 := if s.std_dev == min_norm { sd_100 } else { sd_100 + half_u_100 }
			if sd_odd {
				sd_lo_100 = math.f64_from_bits(math.f64_bits(sd_lo_100) + 1)
				sd_hi_100 = math.f64_from_bits(math.f64_bits(sd_hi_100) - 1)
			}
			if s.min < s.max && (s.max - s.min) < 1e200 {
				r_100 := math.ldexp(s.max - s.min, 100)
				half_lo := f64(s.count / 2)
				half_hi := f64(s.count - s.count / 2)
				spread_lo_100 := (r_100 / math.sqrt(2.0 * f64(s.count - 1))) * (1.0 - 1e-12)
				spread_hi_100 := (r_100 * math.sqrt((half_lo * half_hi) / (f64(s.count) * f64(s.count - 1)))) * (1.0 + 1e-12)
				if spread_lo_100 > sd_lo_100 {
					sd_lo_100 = spread_lo_100
				}
				if spread_hi_100 < sd_hi_100 {
					sd_hi_100 = spread_hi_100
				}
			}
			if s.std_err != exp_se || s.max < 1e-290 {
				if sd_lo_100 > sd_hi_100 {
					return 'std_err does not match std_dev / sqrt(count)'
				}
				se_lo := if sd_lo_100 > 0.0 { math.ldexp(sd_lo_100 / sqn, -100) } else { 0.0 }
				se_hi := math.ldexp(sd_hi_100 / sqn, -100)
				if s.std_err < se_lo || s.std_err > se_hi {
					return 'std_err does not match std_dev / sqrt(count)'
				}
			}
		} else if exp_se <= min_norm || s.std_err < min_norm {
			// Strictly normal std_dev < 1e-290 is bijective under ldexp(..., 100); only the
			// scaled-producer value and direct legacy Welford quotient are attainable.
			se_cur := math.ldexp(math.ldexp(s.std_dev, 100) / sqn, -100)
			if s.std_err != se_cur && s.std_err != exp_se {
				return 'std_err does not match std_dev / sqrt(count)'
			}
		} else if math.abs(s.std_err - exp_se) > 1e-12 * exp_se {
			return 'std_err does not match std_dev / sqrt(count)'
		}
		if s.min < s.max {
			raw_range := s.max - s.min
			// Downward ULP at s.max (> 0 since s.min >= 0 and s.min < s.max) matches the
			// coarsest representable spacing inside [s.min, s.max]. Above 1 ULP, n == 2 uses
			// the exact closed-form Welford floor sqrt(0.5 * (1 - ulp/r)) * r; n > 2 uses
			// max(0.25, 1 - 3/sqrt(r/ulp)). In the subnormal variance regime (< 1e-300),
			// n == 2 checks exact (variance, std_dev, std_err) tuple membership across
			// {current summarize, legacy Welford [min, max], legacy Welford [max, min]};
			// n > 2 uses exact Popoviciu sum-of-squares with Welford drift, discrete
			// per-step product ceiling, and strict round_to_even(x) < 2*x ceiling.
			max_ulp := s.max - math.f64_from_bits(math.f64_bits(s.max) - 1)
			eps_u := if s.count == 2 { 0.5 } else { 1.0 }
			if raw_range > max_ulp {
				sd_lo := if s.count == 2 {
					raw_range * math.sqrt(0.5 * (1.0 - max_ulp / raw_range))
				} else {
					r_ulps := raw_range / max_ulp
					factor := math.max(0.25, 1.0 - 3.0 / math.sqrt(r_ulps))
					(raw_range * factor) / math.sqrt(2.0 * f64(s.count - 1))
				}
				mut sd_lo_min := sd_lo * 0.99
				if sd_lo_min < 1e-150 && (s.variance > 0.0 || s.std_dev == 0.0) {
					lo_z := math.ldexp(sd_lo_min, 537)
					lo_z2 := lo_z * lo_z - eps_u
					sd_lo_min = if lo_z2 > 0.0 { math.ldexp(math.sqrt(lo_z2), -537) } else { 0.0 }
				}
				if math.is_finite(sd_lo_min) && sd_lo_min > 0.0 && s.std_dev < sd_lo_min {
					return 'std_dev below minimum possible spread'
				}
			}
			mut sd_hi := if s.count == 2 {
				raw_range * math.sqrt(0.5 * (1.0 + max_ulp / raw_range)) * 1.01
			} else {
				half_lo := f64(s.count / 2)
				half_hi := f64(s.count - s.count / 2)
				exact_max_sd := raw_range * math.sqrt((half_lo * half_hi) / (f64(s.count) * f64(s.count - 1)))
				r_ulps := raw_range / max_ulp
				// Exact Popoviciu maximum with Welford drift allowance, capped at worst-case stagnated SD <= raw_range.
				math.min(raw_range * 1.005, exact_max_sd * (1.01 + 0.5 * f64(s.count) / r_ulps))
			}
			if s.count == 2 && sd_hi < 2e-150 {
				v_cur, sd_cur, se_cur := pair_current_dispersion(s.min, s.max)
				v1_raw := (s.max - s.min) * (s.max - (s.min + (s.max - s.min) / 2.0))
				v2_raw := (s.min - s.max) * (s.min - (s.max + (s.min - s.max) / 2.0))
				v1 := if v1_raw == 0.0 { 0.0 } else { v1_raw }
				v2 := if v2_raw == 0.0 { 0.0 } else { v2_raw }
				sd1 := math.sqrt(v1)
				sd2 := math.sqrt(v2)
				se1 := sd1 / sqn
				se2 := sd2 / sqn
				match_cur := s.variance == v_cur && s.std_dev == sd_cur && s.std_err == se_cur
				match_w1 := s.variance == v1 && s.std_dev == sd1 && s.std_err == se1
				match_w2 := s.variance == v2 && s.std_dev == sd2 && s.std_err == se2
				v_hi := math.max(v_cur, math.max(v1, v2))
				if s.variance > v_hi {
					return 'variance exceeds Popoviciu upper bound'
				}
				if !match_cur && !match_w1 && !match_w2 {
					return 'std_dev does not match sqrt(variance)'
				}
				sd_hi_q := math.max(sd_cur, math.max(sd1, sd2))
				if sd_hi_q > sd_hi {
					sd_hi = sd_hi_q
				}
			} else if s.count == 3 && sd_hi < 2e-150 {
				// For count == 3, both linear_r7 and nearest_rank set p50 == sorted[1],
				// uniquely determining the multiset (min, p50, max). Check exact
				// (variance, std_dev, std_err) membership across current summarize()
				// and all 6 legacy v0.4.0 Welford permutations (0 heap allocations).
				a := s.min
				b := s.p50
				c := s.max
				v_cur, sd_cur, se_cur := triple_current_dispersion(a, b, c)
				mut matched := s.variance == v_cur && s.std_dev == sd_cur && s.std_err == se_cur
				mut v_hi := v_cur
				mut sd_hi_q := sd_cur
				perms := [
					[a, b, c]!,
					[a, c, b]!,
					[b, a, c]!,
					[b, c, a]!,
					[c, a, b]!,
					[c, b, a]!,
				]!
				for p in perms {
					vu, sdu, seu, vf, sdf, sef := welford_triple_dispersions(p[0], p[1],
						p[2], sqn)
					if vu > v_hi {
						v_hi = vu
					}
					if vf > v_hi {
						v_hi = vf
					}
					if sdu > sd_hi_q {
						sd_hi_q = sdu
					}
					if sdf > sd_hi_q {
						sd_hi_q = sdf
					}
					if (s.variance == vu && s.std_dev == sdu && s.std_err == seu)
						|| (s.variance == vf && s.std_dev == sdf && s.std_err == sef) {
						matched = true
					}
				}
				if s.variance > v_hi {
					return 'variance exceeds Popoviciu upper bound'
				}
				if !matched {
					return 'std_dev does not match sqrt(variance)'
				}
				if sd_hi_q > sd_hi {
					sd_hi = sd_hi_q
				}
			} else if s.variance > 0.0 && sd_hi < 2e-150 {
				nf := f64(s.count)
				nf1 := f64(s.count - 1)
				half_lo := f64(s.count / 2)
				half_hi := f64(s.count - s.count / 2)
				r_z := math.ldexp(raw_range, 537)
				ulp_z := math.ldexp(max_ulp, 537)
				r_ulps := raw_range / max_ulp
				exact_ss_u := ((half_lo * half_hi) / nf) * (r_z * r_z)
				drift_mult := 1.0 + 0.5 * nf / r_ulps
				s_u := math.min(nf1 * (r_z * r_z) * (1.0 + 1e-12), exact_ss_u * drift_mult * drift_mult * (1.0 + 1e-12))
				two_s := 2.0 * s_u
				m2_from_2s := if two_s > 0.0 { math.ceil(two_s) - 1.0 } else { 0.0 }
				step_max_u := math.ldexp(raw_range * raw_range, 1074)
				mut m2_max := math.min(math.min(math.floor(s_u + 0.5 * nf1), m2_from_2s),
					nf1 * step_max_u)
				if r_z * ((nf1 / nf) * r_z + ulp_z) <= 0.5 {
					m2_max = 0.0
				}
				var_max_u := round_half_to_even_nonneg(m2_max / nf1)
				if s.variance > math.ldexp(var_max_u, -1074) {
					return 'variance exceeds Popoviciu upper bound'
				}
				sd_hi_q := if var_max_u > 0.0 {
					math.ldexp(math.sqrt(var_max_u), -537)
				} else {
					0.0
				}
				if sd_hi_q > sd_hi {
					sd_hi = sd_hi_q
				}
			}
			if math.is_finite(sd_hi) && sd_hi > 0.0 && s.std_dev > sd_hi {
				return 'std_dev exceeds Popoviciu upper bound'
			}
		}
		if s.mean != 0.0 {
			exp_cv := s.std_dev / math.abs(s.mean)
			if s.cv_valid {
				if !math.is_finite(exp_cv)
					|| (exp_cv == 0.0 && s.cv != 0.0)
					|| (exp_cv > 0.0 && math.abs(s.cv - exp_cv) > 1e-12 * exp_cv) {
					return 'cv does not match std_dev / |mean|'
				}
			} else if math.is_finite(exp_cv) {
				return 'missing cv_valid for finite cv'
			}
		}
	}
	if s.min == s.max && (s.variance != 0.0 || s.std_dev != 0.0 || s.std_err != 0.0
		|| s.iqr != 0.0 || s.mad != 0.0 || s.cv != 0.0 || s.total_outliers != 0) {
		return 'non-zero spread or outliers for constant summary'
	}
	if math.f64_bits(s.iqr) != math.f64_bits(s.p75 - s.p25) {
		return 'iqr does not match p75 - p25'
	}
	if !s.cv_valid && s.cv != 0.0 {
		return 'non-zero cv without cv_valid'
	}
	counts := [s.low_mild_outliers, s.low_severe_outliers, s.high_mild_outliers,
		s.high_severe_outliers]!
	mut sum := 0
	for n in counts {
		if n < 0 || n > s.count {
			return 'outlier count mismatch'
		}
		sum += n
	}
	if sum != s.total_outliers || sum > s.count {
		return 'outlier count mismatch'
	}
	if s.outlier_policy == .none && s.total_outliers != 0 {
		return 'outliers present with outlier_policy none'
	}
	return ''
}

fn summary_can_encode(s analysis.DistributionSummary) bool {
	return s.quantile_method in [.nearest_rank, .linear_r7]
		&& s.outlier_policy in [.none, .tukey_iqr, .modified_z_mad] && summary_wire_error(s) == ''
}

fn samples_match_summary(samples []f64, summary analysis.DistributionSummary) bool {
	mut observed_min := math.inf(1)
	mut observed_max := math.inf(-1)
	for v in samples {
		if !math.is_finite(v) || v < 0.0 {
			return false
		}
		if v < observed_min {
			observed_min = v
		}
		if v > observed_max {
			observed_max = v
		}
	}
	return math.f64_bits(observed_min) == math.f64_bits(summary.min)
		&& math.f64_bits(observed_max) == math.f64_bits(summary.max)
}

fn (b &Baseline) validate_for_encode() ! {
	if !b.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'invalid or uninitialized baseline')
	}
	if b.recorded_at.offset_kind() !in [.utc_z, .fixed_offset, .unknown_local]
		|| b.recorded_at.source() !in [.system_utc, .system_local, .manual]
		|| b.env.arch() !in [.unknown, .amd64, .arm64, .x86, .riscv64, .other]
		|| b.env.memory_mode() !in [.gc_default, .gc_none]
		|| b.env.build_profile() !in [.debug, .release_prod, .sanitizer]
		|| b.env.clock_kind() !in [.os_monotonic, .manual_virtual]
		|| b.env.logical_cores() > max_i32 || b.env.physical_cores() > max_i32 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'baseline timestamp or environment cannot be encoded')
	}
	if b.calibrated_iters_per_sample == 0
		|| (b.protocol.warmup_policy == .disabled && b.warmup_iters_executed != 0)
		|| (b.protocol.warmup_policy != .disabled && b.warmup_iters_executed == 0)
		|| b.has_overhead != (b.protocol.overhead_policy != .disabled)
		|| (!b.has_overhead && b.overhead_per_sample_ns != 0)
		|| b.alloc_bytes_per_op_summary.valid != (b.protocol.alloc_policy == .attach_tracker) {
		return errors.new_literal(err_invalid_config, .invalid_input, 'inconsistent baseline run metadata')
	}
	if (b.quality.passed && !b.quality.checked)
		|| (b.protocol.quality_policy == .require_pass && (!b.quality.checked || !b.quality.passed))
		|| !math.is_finite(b.quality.score)
		|| (!b.quality.has_score && b.quality.score != 0.0)
		|| (!b.quality.has_digest && b.quality.output_digest != 0) {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid baseline quality observation')
	}
	if !summary_can_encode(b.ns_per_op_summary)
		|| (b.alloc_bytes_per_op_summary.valid
			&& (b.alloc_bytes_per_op_summary.count != b.ns_per_op_summary.count
				|| !summary_can_encode(b.alloc_bytes_per_op_summary))) {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid baseline distribution summary')
	}
	if (b.storage_policy == .summary_and_samples
		&& !samples_match_summary(b.ns_per_op_samples, b.ns_per_op_summary))
		|| (b.has_alloc_samples && !samples_match_summary(b.alloc_bytes_samples,
			b.alloc_bytes_per_op_summary)) {
		return errors.new_literal(err_invalid_config, .invalid_input, 'baseline samples do not match summary')
	}
}

// encoded_size returns the exact byte length of b's encoded RBNCH001 frame.
pub fn (b &Baseline) encoded_size() !int {
	if !b.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'invalid or uninitialized baseline')
	}
	payload_len := compute_payload_len(b)!
	return wire_header_len + payload_len + wire_trailer_len
}

fn build_wire_flags(b &Baseline) u32 {
	mut flags := u32(0)
	if b.storage_policy == .summary_and_samples {
		flags |= flag_has_samples
	}
	if b.alloc_bytes_per_op_summary.valid {
		flags |= flag_has_alloc_summary
	}
	if b.has_alloc_samples {
		flags |= flag_has_alloc_samples
	}
	if b.has_overhead {
		flags |= flag_has_overhead
	}
	if b.unit.has_bytes() {
		flags |= flag_has_bytes
	}
	if b.env.physical_known() {
		flags |= flag_physical_known
	}
	if b.env.uniform_known() {
		flags |= flag_uniform_known
	}
	if b.env.is_uniform() {
		flags |= flag_is_uniform
	}
	if b.env.cache_line_known() {
		flags |= flag_cache_line_known
	}
	if b.env.l1d_known() {
		flags |= flag_l1d_known
	}
	if b.env.l2_known() {
		flags |= flag_l2_known
	}
	if b.env.l3_known() {
		flags |= flag_l3_known
	}
	if b.env.is_little_endian() {
		flags |= flag_is_little_endian
	}
	if b.quality.checked {
		flags |= flag_quality_checked
	}
	if b.quality.passed {
		flags |= flag_quality_passed
	}
	if b.quality.has_digest {
		flags |= flag_quality_has_digest
	}
	if b.quality.has_score {
		flags |= flag_quality_has_score
	}
	return flags
}

// encode_into validates b before serializing it into dst; invalid baselines leave dst untouched.
pub fn (b &Baseline) encode_into(mut dst []u8) !int {
	b.validate_for_encode()!
	payload_len := compute_payload_len(b)!
	total_len := wire_header_len + payload_len + wire_trailer_len
	if dst.len < total_len {
		return errors.new_literal(err_buffer_too_small, .invalid_input, 'destination buffer too small for encoded baseline')
	}

	// Header (18 bytes)
	for i := 0; i < 8; i++ {
		dst[i] = wire_magic[i]
	}
	put_u16_le(mut dst, 8, schema_version)
	put_u32_le(mut dst, 10, build_wire_flags(b))
	put_u32_le(mut dst, 14, u32(payload_len))

	mut p := wire_header_len
	// 1. recorded_at
	put_i64_le(mut dst, p, b.recorded_at.unix_seconds())
	p += 8
	put_i32_le(mut dst, p, i32(b.recorded_at.nanoseconds()))
	p += 4
	put_i32_le(mut dst, p, i32(b.recorded_at.offset_minutes()))
	p += 4
	dst[p] = u8(int(b.recorded_at.offset_kind()))
	p++
	dst[p] = b.recorded_at.frac_digits()
	p++
	dst[p] = u8(int(b.recorded_at.source()))
	p++

	// 2. case_name
	p = put_label(mut dst, p, b.case_name)!

	// 3. Environment
	dst[p] = u8(int(b.env.arch()))
	p++
	put_u64_le(mut dst, p, b.env.cpu_feature_bits())
	p += 8
	put_u32_le(mut dst, p, u32(b.env.logical_cores()))
	p += 4
	put_u32_le(mut dst, p, u32(b.env.physical_cores()))
	p += 4
	put_u32_le(mut dst, p, b.env.cache_line_bytes())
	p += 4
	put_u64_le(mut dst, p, b.env.l1d_bytes())
	p += 8
	put_u64_le(mut dst, p, b.env.l2_bytes())
	p += 8
	put_u64_le(mut dst, p, b.env.l3_bytes())
	p += 8
	dst[p] = u8(b.env.pointer_bits())
	p++
	dst[p] = u8(int(b.env.memory_mode()))
	p++
	dst[p] = u8(int(b.env.build_profile()))
	p++
	dst[p] = u8(int(b.env.clock_kind()))
	p++
	p = put_label(mut dst, p, b.env.os_label())!
	p = put_label(mut dst, p, b.env.toolchain_label())!
	p = put_label(mut dst, p, b.env.machine_tag())!

	// 4. RunProtocol
	dst[p] = u8(int(b.protocol.warmup_policy))
	p++
	dst[p] = u8(int(b.protocol.batch_policy))
	p++
	dst[p] = u8(int(b.protocol.overhead_policy))
	p++
	dst[p] = u8(int(b.protocol.quality_policy))
	p++
	dst[p] = u8(int(b.protocol.counter_policy))
	p++
	dst[p] = u8(int(b.protocol.alloc_policy))
	p++

	// 5. FunctionalUnit
	dim := b.unit.work_unit().dimension()
	put_u64_le(mut dst, p, b.unit.ops_per_iter())
	p += 8
	put_u64_le(mut dst, p, b.unit.bytes_per_iter())
	p += 8
	dst[p] = u8(dim.length)
	p++
	dst[p] = u8(dim.mass)
	p++
	dst[p] = u8(dim.time)
	p++
	dst[p] = u8(dim.current)
	p++
	dst[p] = u8(dim.temperature)
	p++
	dst[p] = u8(dim.amount)
	p++
	dst[p] = u8(dim.luminous)
	p++
	dst[p] = u8(dim.information)
	p++
	put_f64_le(mut dst, p, b.unit.work_unit().scale())
	p += 8
	put_f64_le(mut dst, p, b.unit.work_unit().offset())
	p += 8
	p = put_label(mut dst, p, b.unit.unit_label())!

	// 6. Run counters
	put_u64_le(mut dst, p, b.warmup_iters_executed)
	p += 8
	put_u64_le(mut dst, p, b.calibrated_iters_per_sample)
	p += 8
	put_u64_le(mut dst, p, b.overhead_per_sample_ns)
	p += 8
	put_u64_le(mut dst, p, b.total_elapsed_ns)
	p += 8
	put_u64_le(mut dst, p, b.work_sink)
	p += 8

	// 7. QualityObservation
	put_u64_le(mut dst, p, b.quality.output_digest)
	p += 8
	put_f64_le(mut dst, p, b.quality.score)
	p += 8

	// 8. ns_per_op_summary
	p = put_summary(mut dst, p, b.ns_per_op_summary)

	// 9. Optional alloc_bytes_per_op_summary
	if b.alloc_bytes_per_op_summary.valid {
		p = put_summary(mut dst, p, b.alloc_bytes_per_op_summary)
	}

	// 10. Optional sample arrays
	if b.storage_policy == .summary_and_samples {
		put_u32_le(mut dst, p, u32(b.ns_per_op_samples.len))
		p += 4
		for v in b.ns_per_op_samples {
			put_f64_le(mut dst, p, v)
			p += 8
		}
		if b.has_alloc_samples {
			for v in b.alloc_bytes_samples {
				put_f64_le(mut dst, p, v)
				p += 8
			}
		}
	}

	// Trailer: Castagnoli CRC32C LE
	crc := bits.crc32c(dst[..total_len - wire_trailer_len])
	put_u32_le(mut dst, p, crc)
	return total_len
}

fn decode_offset_kind(v u8) !clock.OffsetKind {
	return match v {
		0 { clock.OffsetKind.utc_z }
		1 { clock.OffsetKind.fixed_offset }
		2 { clock.OffsetKind.unknown_local }
		else { errors.new_literal(err_corrupt_baseline, .corrupt, 'invalid offset_kind') }
	}
}

fn decode_time_source(v u8) !clock.TimeSource {
	return match v {
		1 { clock.TimeSource.system_utc }
		2 { clock.TimeSource.system_local }
		3 { clock.TimeSource.manual }
		else { errors.new_literal(err_corrupt_baseline, .corrupt, 'invalid time_source') }
	}
}

fn decode_arch(v u8) !cpu.Arch {
	return match v {
		0 { cpu.Arch.unknown }
		1 { cpu.Arch.amd64 }
		2 { cpu.Arch.arm64 }
		3 { cpu.Arch.x86 }
		4 { cpu.Arch.riscv64 }
		5 { cpu.Arch.other }
		else { errors.new_literal(err_corrupt_baseline, .corrupt, 'invalid cpu arch') }
	}
}

fn decode_memory_mode(v u8) !realtime.MemoryMode {
	return match v {
		1 { realtime.MemoryMode.gc_default }
		2 { realtime.MemoryMode.gc_none }
		else { errors.new_literal(err_corrupt_baseline, .corrupt, 'invalid memory_mode') }
	}
}

fn decode_build_profile(v u8) !bench.BuildProfile {
	return match v {
		1 { bench.BuildProfile.debug }
		2 { bench.BuildProfile.release_prod }
		3 { bench.BuildProfile.sanitizer }
		else { errors.new_literal(err_corrupt_baseline, .corrupt, 'invalid build_profile') }
	}
}

fn decode_clock_kind(v u8) !bench.ClockKind {
	return match v {
		1 { bench.ClockKind.os_monotonic }
		2 { bench.ClockKind.manual_virtual }
		else { errors.new_literal(err_corrupt_baseline, .corrupt, 'invalid clock_kind') }
	}
}

fn decode_warmup_policy(v u8) !bench.WarmupPolicy {
	return match v {
		1 { bench.WarmupPolicy.disabled }
		2 { bench.WarmupPolicy.fixed_iters }
		3 { bench.WarmupPolicy.fixed_duration_ns }
		else { errors.new_literal(err_corrupt_baseline, .corrupt, 'invalid warmup_policy') }
	}
}

fn decode_batch_policy(v u8) !bench.BatchPolicy {
	return match v {
		1 { bench.BatchPolicy.fixed_iters }
		2 { bench.BatchPolicy.target_sample_ns }
		else { errors.new_literal(err_corrupt_baseline, .corrupt, 'invalid batch_policy') }
	}
}

fn decode_overhead_policy(v u8) !bench.OverheadPolicy {
	return match v {
		1 { bench.OverheadPolicy.disabled }
		2 { bench.OverheadPolicy.measure_only }
		3 { bench.OverheadPolicy.subtract_clamped }
		else { errors.new_literal(err_corrupt_baseline, .corrupt, 'invalid overhead_policy') }
	}
}

fn decode_quality_policy(v u8) !bench.QualityPolicy {
	return match v {
		1 { bench.QualityPolicy.disabled }
		2 { bench.QualityPolicy.record_only }
		3 { bench.QualityPolicy.require_pass }
		else { errors.new_literal(err_corrupt_baseline, .corrupt, 'invalid quality_policy') }
	}
}

fn decode_counter_policy(v u8) !bench.CounterUsagePolicy {
	return match v {
		1 { bench.CounterUsagePolicy.disabled }
		2 { bench.CounterUsagePolicy.attach_optional }
		3 { bench.CounterUsagePolicy.attach_required }
		else { errors.new_literal(err_corrupt_baseline, .corrupt, 'invalid counter_policy') }
	}
}

fn decode_alloc_policy(v u8) !bench.AllocUsagePolicy {
	return match v {
		1 { bench.AllocUsagePolicy.disabled }
		2 { bench.AllocUsagePolicy.attach_tracker }
		else { errors.new_literal(err_corrupt_baseline, .corrupt, 'invalid alloc_policy') }
	}
}

fn decode_quantile_method(v u8) !analysis.QuantileMethod {
	return match v {
		1 { analysis.QuantileMethod.nearest_rank }
		2 { analysis.QuantileMethod.linear_r7 }
		else { errors.new_literal(err_corrupt_baseline, .corrupt, 'invalid quantile_method') }
	}
}

fn decode_outlier_policy(v u8) !analysis.OutlierPolicy {
	return match v {
		1 { analysis.OutlierPolicy.none }
		2 { analysis.OutlierPolicy.tukey_iqr }
		3 { analysis.OutlierPolicy.modified_z_mad }
		else { errors.new_literal(err_corrupt_baseline, .corrupt, 'invalid outlier_policy') }
	}
}

fn decode_label_view(payload []u8, pos int, required bool) !(string, int) {
	if pos >= payload.len {
		return errors.new_literal(err_corrupt_baseline, .corrupt, 'truncated label length')
	}
	n := int(payload[pos])
	if n > bench.max_label_len || (required && n == 0) {
		return errors.new_literal(err_corrupt_baseline, .corrupt, 'invalid label length')
	}
	if payload.len - (pos + 1) < n {
		return errors.new_literal(err_corrupt_baseline, .corrupt, 'truncated label bytes')
	}
	if n == 0 {
		return '', pos + 1
	}
	view := unsafe { tos(&payload[pos + 1], n) }
	return view, pos + 1 + n
}

fn decode_summary(payload []u8, pos int) !(analysis.DistributionSummary, int) {
	if payload.len - pos < wire_summary_len {
		return errors.new_literal(err_corrupt_baseline, .corrupt, 'truncated distribution summary')
	}
	mut p := pos
	count_u32 := get_u32_le(payload, p)
	p += 4
	if count_u32 == 0 || count_u32 > u32(max_baseline_samples) {
		return errors.new_literal(err_corrupt_baseline, .corrupt, 'invalid summary count')
	}
	count := int(count_u32)
	q_method := decode_quantile_method(payload[p])!
	p++
	o_policy := decode_outlier_policy(payload[p])!
	p++
	sflags := payload[p]
	p++
	if (sflags & ~summary_valid_flags_mask) != 0 {
		return errors.new_literal(err_corrupt_baseline, .corrupt, 'unknown summary flag bits')
	}
	has_dispersion := (sflags & summary_flag_has_dispersion) != 0
	cv_valid := (sflags & summary_flag_cv_valid) != 0
	min_v := get_f64_le(payload, p)
	max_v := get_f64_le(payload, p + 8)
	mean_v := get_f64_le(payload, p + 16)
	var_v := get_f64_le(payload, p + 24)
	std_dev_v := get_f64_le(payload, p + 32)
	std_err_v := get_f64_le(payload, p + 40)
	trimmed_v := get_f64_le(payload, p + 48)
	trim_frac_v := get_f64_le(payload, p + 56)
	p05_v := get_f64_le(payload, p + 64)
	p25_v := get_f64_le(payload, p + 72)
	p50_v := get_f64_le(payload, p + 80)
	p75_v := get_f64_le(payload, p + 88)
	p90_v := get_f64_le(payload, p + 96)
	p95_v := get_f64_le(payload, p + 104)
	p99_v := get_f64_le(payload, p + 112)
	p999_v := get_f64_le(payload, p + 120)
	iqr_v := get_f64_le(payload, p + 128)
	mad_v := get_f64_le(payload, p + 136)
	cv_v := get_f64_le(payload, p + 144)
	p += 152

	lm := get_u32_le(payload, p)
	ls := get_u32_le(payload, p + 4)
	hm := get_u32_le(payload, p + 8)
	hs := get_u32_le(payload, p + 12)
	tot := get_u32_le(payload, p + 16)
	p += 20

	if lm > count_u32 || ls > count_u32 || hm > count_u32 || hs > count_u32 || tot > count_u32 {
		return errors.new_literal(err_corrupt_baseline, .corrupt, 'outlier count mismatch')
	}

	summary := analysis.DistributionSummary{
		count:                count
		min:                  min_v
		max:                  max_v
		mean:                 mean_v
		has_dispersion:       has_dispersion
		variance:             var_v
		std_dev:              std_dev_v
		std_err:              std_err_v
		trimmed_mean:         trimmed_v
		trim_fraction:        trim_frac_v
		p05:                  p05_v
		p25:                  p25_v
		p50:                  p50_v
		p75:                  p75_v
		p90:                  p90_v
		p95:                  p95_v
		p99:                  p99_v
		p999:                 p999_v
		iqr:                  iqr_v
		mad:                  mad_v
		cv:                   cv_v
		cv_valid:             cv_valid
		low_mild_outliers:    int(lm)
		low_severe_outliers:  int(ls)
		high_mild_outliers:   int(hm)
		high_severe_outliers: int(hs)
		total_outliers:       int(tot)
		quantile_method:      q_method
		outlier_policy:       o_policy
		valid:                true
	}
	msg := summary_wire_error(summary)
	if msg != '' {
		return errors.new_literal(err_corrupt_baseline, .corrupt, msg)
	}
	return summary, p
}

// decode parses and validates an RBNCH001 frame into an owned Baseline.
pub fn decode(data []u8) !Baseline {
	if data.len > max_baseline_frame_bytes {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'baseline frame exceeds max_baseline_frame_bytes')
	}
	if data.len < wire_min_frame_len {
		return errors.new_literal(err_corrupt_baseline, .corrupt, 'baseline frame too short')
	}
	for i := 0; i < 8; i++ {
		if data[i] != wire_magic[i] {
			return errors.new_literal(err_corrupt_baseline, .corrupt, 'invalid baseline magic')
		}
	}
	ver := get_u16_le(data, 8)
	if ver != schema_version {
		return errors.new_literal(err_unsupported_version, .unsupported, 'unsupported baseline schema version')
	}
	flags := get_u32_le(data, 10)
	payload_len := get_u32_le(data, 14)
	if u64(wire_header_len) + u64(payload_len) + u64(wire_trailer_len) != u64(data.len) {
		return errors.new_literal(err_corrupt_baseline, .corrupt, 'payload_len does not match frame length')
	}

	expected_crc := bits.crc32c(data[..data.len - wire_trailer_len])
	actual_crc := get_u32_le(data, data.len - wire_trailer_len)
	if expected_crc != actual_crc {
		return errors.new_literal(err_checksum_mismatch, .corrupt, 'baseline CRC32C checksum mismatch')
	}

	if (flags & ~wire_valid_flags_mask) != 0 {
		return errors.new_literal(err_corrupt_baseline, .corrupt, 'unknown baseline flag bits')
	}

	has_samples := (flags & flag_has_samples) != 0
	has_alloc_summary := (flags & flag_has_alloc_summary) != 0
	has_alloc_samples := (flags & flag_has_alloc_samples) != 0
	has_overhead := (flags & flag_has_overhead) != 0
	has_bytes := (flags & flag_has_bytes) != 0
	physical_known := (flags & flag_physical_known) != 0
	uniform_known := (flags & flag_uniform_known) != 0
	is_uniform := (flags & flag_is_uniform) != 0
	cache_line_known := (flags & flag_cache_line_known) != 0
	l1d_known := (flags & flag_l1d_known) != 0
	l2_known := (flags & flag_l2_known) != 0
	l3_known := (flags & flag_l3_known) != 0
	is_little_endian := (flags & flag_is_little_endian) != 0
	quality_checked := (flags & flag_quality_checked) != 0
	quality_passed := (flags & flag_quality_passed) != 0
	quality_has_digest := (flags & flag_quality_has_digest) != 0
	quality_has_score := (flags & flag_quality_has_score) != 0

	if has_alloc_samples && (!has_samples || !has_alloc_summary) {
		return errors.new_literal(err_corrupt_baseline, .corrupt, 'has_alloc_samples requires has_samples and has_alloc_summary')
	}
	if is_uniform && !uniform_known {
		return errors.new_literal(err_corrupt_baseline, .corrupt, 'is_uniform requires uniform_known')
	}
	if quality_passed && !quality_checked {
		return errors.new_literal(err_corrupt_baseline, .corrupt, 'quality_passed requires quality_checked')
	}

	payload := data[wire_header_len..data.len - wire_trailer_len]
	mut p := 0

	// 1. recorded_at (19 bytes)
	if payload.len - p < 19 {
		return errors.new_literal(err_corrupt_baseline, .corrupt, 'truncated recorded_at')
	}
	sec := get_i64_le(payload, p)
	nsec := get_i32_le(payload, p + 8)
	off_m := get_i32_le(payload, p + 12)
	off_k := decode_offset_kind(payload[p + 16])!
	fdig := payload[p + 17]
	src := decode_time_source(payload[p + 18])!
	p += 19
	recorded_at := clock.new_timestamp(sec, int(nsec), int(off_m), off_k, fdig, src) or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt_baseline, .corrupt, 'invalid recorded_at timestamp')
	}

	// 2. case_name
	case_str, p2 := decode_label_view(payload, p, true)!
	p = p2
	case_name := bench.new_label(case_str) or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt_baseline, .corrupt, 'invalid case_name label')
	}

	// 3. Environment (49 bytes fixed + 3 labels)
	if payload.len - p < 49 {
		return errors.new_literal(err_corrupt_baseline, .corrupt, 'truncated environment')
	}
	arch := decode_arch(payload[p])!
	cpu_feats := get_u64_le(payload, p + 1)
	logical_u32 := get_u32_le(payload, p + 9)
	physical_u32 := get_u32_le(payload, p + 13)
	cache_line_bytes := get_u32_le(payload, p + 17)
	l1d_bytes := get_u64_le(payload, p + 21)
	l2_bytes := get_u64_le(payload, p + 29)
	l3_bytes := get_u64_le(payload, p + 37)
	ptr_bits := int(payload[p + 45])
	mem_mode := decode_memory_mode(payload[p + 46])!
	build_prof := decode_build_profile(payload[p + 47])!
	clk_kind := decode_clock_kind(payload[p + 48])!
	p += 49

	if logical_u32 > u32(max_i32) || physical_u32 > u32(max_i32) {
		return errors.new_literal(err_corrupt_baseline, .corrupt, 'core count overflow')
	}
	os_str, p3 := decode_label_view(payload, p, true)!
	p = p3
	tc_str, p4 := decode_label_view(payload, p, true)!
	p = p4
	mach_str, p5 := decode_label_view(payload, p, false)!
	p = p5

	env := bench.synthetic_environment(bench.EnvironmentSpec{
		arch:             arch
		cpu_feature_bits: cpu_feats
		logical_cores:    int(logical_u32)
		physical_cores:   int(physical_u32)
		physical_known:   physical_known
		is_uniform:       is_uniform
		uniform_known:    uniform_known
		cache_line_bytes: cache_line_bytes
		cache_line_known: cache_line_known
		l1d_bytes:        l1d_bytes
		l1d_known:        l1d_known
		l2_bytes:         l2_bytes
		l2_known:         l2_known
		l3_bytes:         l3_bytes
		l3_known:         l3_known
		pointer_bits:     ptr_bits
		is_little_endian: is_little_endian
		os_label:         os_str
		toolchain_label:  tc_str
		memory_mode:      mem_mode
		build_profile:    build_prof
		clock_kind:       clk_kind
		machine_tag:      mach_str
	}) or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt_baseline, .corrupt, 'invalid environment fields')
	}

	// 4. RunProtocol (6 bytes)
	if payload.len - p < 6 {
		return errors.new_literal(err_corrupt_baseline, .corrupt, 'truncated protocol')
	}
	protocol := bench.RunProtocol{
		warmup_policy:   decode_warmup_policy(payload[p])!
		batch_policy:    decode_batch_policy(payload[p + 1])!
		overhead_policy: decode_overhead_policy(payload[p + 2])!
		quality_policy:  decode_quality_policy(payload[p + 3])!
		counter_policy:  decode_counter_policy(payload[p + 4])!
		alloc_policy:    decode_alloc_policy(payload[p + 5])!
	}
	p += 6

	// 5. FunctionalUnit (40 bytes + label)
	if payload.len - p < 40 {
		return errors.new_literal(err_corrupt_baseline, .corrupt, 'truncated functional unit')
	}
	ops_per_iter := get_u64_le(payload, p)
	bytes_per_iter := get_u64_le(payload, p + 8)
	dim := units.Dimension{
		length:      i8(payload[p + 16])
		mass:        i8(payload[p + 17])
		time:        i8(payload[p + 18])
		current:     i8(payload[p + 19])
		temperature: i8(payload[p + 20])
		amount:      i8(payload[p + 21])
		luminous:    i8(payload[p + 22])
		information: i8(payload[p + 23])
	}
	u_scale := get_f64_le(payload, p + 24)
	u_offset := get_f64_le(payload, p + 32)
	p += 40
	unit_str, p6 := decode_label_view(payload, p, true)!
	p = p6

	work_unit := units.new_unit(dim, u_scale, u_offset) or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt_baseline, .corrupt, 'invalid work unit')
	}
	unit := bench.new_dimensional_unit(ops_per_iter, bytes_per_iter, has_bytes, work_unit,
		unit_str) or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt_baseline, .corrupt, 'invalid functional unit')
	}

	// 6. Run counters (40 bytes)
	if payload.len - p < 40 {
		return errors.new_literal(err_corrupt_baseline, .corrupt, 'truncated run counters')
	}
	warmup_iters := get_u64_le(payload, p)
	calibrated_iters := get_u64_le(payload, p + 8)
	overhead_ns := get_u64_le(payload, p + 16)
	total_elapsed_ns := get_u64_le(payload, p + 24)
	work_sink := get_u64_le(payload, p + 32)
	p += 40
	if calibrated_iters == 0
		|| (protocol.warmup_policy == .disabled && warmup_iters != 0)
		|| (protocol.warmup_policy != .disabled && warmup_iters == 0)
		|| has_overhead != (protocol.overhead_policy != .disabled)
		|| (!has_overhead && overhead_ns != 0)
		|| has_alloc_summary != (protocol.alloc_policy == .attach_tracker) {
		return errors.new_literal(err_corrupt_baseline, .corrupt, 'inconsistent baseline run metadata')
	}

	// 7. QualityObservation (16 bytes)
	if payload.len - p < 16 {
		return errors.new_literal(err_corrupt_baseline, .corrupt, 'truncated quality observation')
	}
	q_digest := get_u64_le(payload, p)
	q_score := get_f64_le(payload, p + 8)
	p += 16
	if (protocol.quality_policy == .require_pass && (!quality_checked || !quality_passed))
		|| !math.is_finite(q_score) || (!quality_has_score && q_score != 0.0)
		|| (!quality_has_digest && q_digest != 0) {
		return errors.new_literal(err_corrupt_baseline, .corrupt, 'invalid quality observation payload')
	}
	quality := bench.QualityObservation{
		checked:       quality_checked
		passed:        quality_passed
		output_digest: q_digest
		has_digest:    quality_has_digest
		score:         q_score
		has_score:     quality_has_score
	}

	// 8. ns_per_op_summary
	ns_summary, p7 := decode_summary(payload, p)!
	p = p7

	// 9. Optional alloc_bytes_per_op_summary
	mut alloc_summary := analysis.DistributionSummary{}
	if has_alloc_summary {
		alloc_summary, p = decode_summary(payload, p)!
		if alloc_summary.count != ns_summary.count {
			return errors.new_literal(err_corrupt_baseline, .corrupt, 'alloc summary count mismatch')
		}
	}

	// 10. Optional sample arrays
	mut ns_samples := []f64{}
	mut alloc_samples := []f64{}
	mut ok := false
	defer {
		if !ok {
			if ns_samples.len > 0 || ns_samples.cap > 0 {
				unsafe { ns_samples.free() }
			}
			if alloc_samples.len > 0 || alloc_samples.cap > 0 {
				unsafe { alloc_samples.free() }
			}
		}
	}

	if has_samples {
		if payload.len - p < 4 {
			return errors.new_literal(err_corrupt_baseline, .corrupt, 'truncated sample_count')
		}
		sc_u32 := get_u32_le(payload, p)
		p += 4
		if sc_u32 == 0 || sc_u32 > u32(max_baseline_samples)
			|| int(sc_u32) != ns_summary.count {
			return errors.new_literal(err_corrupt_baseline, .corrupt, 'sample_count mismatch')
		}
		sc := int(sc_u32)
		if !memory.check_array_metadata_cap(sc, u64(sizeof(f64))) {
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'sample_count exceeds array capacity')
		}
		need_bytes := u64(sc) * 8 * (if has_alloc_samples { u64(2) } else { u64(1) })
		if u64(payload.len - p) < need_bytes {
			return errors.new_literal(err_corrupt_baseline, .corrupt, 'truncated sample array')
		}
		ns_samples = []f64{len: sc, cap: sc}
		for i := 0; i < sc; i++ {
			ns_samples[i] = get_f64_le(payload, p)
			p += 8
		}
		if !samples_match_summary(ns_samples, ns_summary) {
			return errors.new_literal(err_corrupt_baseline, .corrupt, 'invalid or inconsistent ns_per_op samples')
		}
		if has_alloc_samples {
			if alloc_summary.count != sc {
				return errors.new_literal(err_corrupt_baseline, .corrupt, 'alloc summary count mismatch')
			}
			alloc_samples = []f64{len: sc, cap: sc}
			for i := 0; i < sc; i++ {
				alloc_samples[i] = get_f64_le(payload, p)
				p += 8
			}
			if !samples_match_summary(alloc_samples, alloc_summary) {
				return errors.new_literal(err_corrupt_baseline, .corrupt, 'invalid or inconsistent alloc_bytes samples')
			}
		}
	}

	if p != payload.len {
		return errors.new_literal(err_corrupt_baseline, .corrupt, 'trailing unconsumed bytes in baseline payload')
	}

	ok = true
	return Baseline{
		schema_ver:                  schema_version
		storage_policy:              if has_samples {
			StoragePolicy.summary_and_samples
		} else {
			StoragePolicy.summary_only
		}
		recorded_at:                 recorded_at
		case_name:                   case_name
		env:                         env
		unit:                        unit
		protocol:                    protocol
		warmup_iters_executed:       warmup_iters
		calibrated_iters_per_sample: calibrated_iters
		overhead_per_sample_ns:      overhead_ns
		has_overhead:                has_overhead
		total_elapsed_ns:            total_elapsed_ns
		ns_per_op_summary:           ns_summary
		alloc_bytes_per_op_summary:  alloc_summary
		quality:                     quality
		work_sink:                   work_sink
		valid:                       true
		ns_per_op_samples:           ns_samples
		alloc_bytes_samples:         alloc_samples
		has_alloc_samples:           has_alloc_samples
	}
}

fn is_path_sep(b u8) bool {
	$if windows {
		return b == `/` || b == `\\`
	} $else {
		return b == `/`
	}
}

fn ensure_parent_dirs(path string) ! {
	mut last_sep := -1
	for i := 0; i < path.len; i++ {
		if is_path_sep(path[i]) {
			last_sep = i
		}
	}
	if last_sep <= 0 {
		return
	}

	mut dir_buf := []u8{len: last_sep + 1, cap: last_sep + 1}
	defer {
		unsafe { dir_buf.free() }
	}
	for i := 0; i < last_sep; i++ {
		dir_buf[i] = path[i]
	}

	for i := 1; i <= last_sep; i++ {
		is_sep := i == last_sep || is_path_sep(path[i])
		if !is_sep {
			continue
		}
		// Skip Windows drive root like "C:"
		if i == 2 && dir_buf[1] == `:` {
			continue
		}
		saved := dir_buf[i]
		dir_buf[i] = 0
		_ = unsafe { C.bench_baseline_mkdir_single(&char(&dir_buf[0])) }
		dir_buf[i] = saved
	}
}

fn alloc_c_path(path string) ![]u8 {
	if path == '' {
		return errors.new_literal(err_invalid_config, .invalid_input, 'path must not be empty')
	}
	for i := 0; i < path.len; i++ {
		if path[i] == 0 {
			return errors.new_literal(err_invalid_config, .invalid_input, 'path contains NUL byte')
		}
	}
	mut cpath := []u8{len: path.len + 1, cap: path.len + 1}
	for i := 0; i < path.len; i++ {
		cpath[i] = path[i]
	}
	cpath[path.len] = 0
	return cpath
}

fn format_u64_hex(val u64, mut out [16]u8) int {
	hex := '0123456789abcdef'
	if val == 0 {
		out[0] = `0`
		return 1
	}
	mut rev := [16]u8{}
	mut n := 0
	mut v := val
	for v > 0 {
		rev[n] = hex[int(v & 0x0f)]
		n++
		v >>= 4
	}
	for i := 0; i < n; i++ {
		out[i] = rev[n - 1 - i]
	}
	return n
}

fn parent_prefix_len(path string) int {
	mut last_sep := -1
	for i := 0; i < path.len; i++ {
		b := path[i]
		$if windows {
			if b == `/` || b == `\\` || (i == 1 && b == `:`) {
				last_sep = i
			}
		} $else {
			if b == `/` {
				last_sep = i
			}
		}
	}
	if last_sep < 0 {
		return 0
	}
	return last_sep + 1
}

const staging_prefix = '.rbnch-tmp.'

fn to_lower_ascii(b u8) u8 {
	if b >= `A` && b <= `Z` {
		return b + 32
	}
	return b
}

fn basename_has_staging_prefix(path string, dir_len int) bool {
	if path.len - dir_len < staging_prefix.len {
		return false
	}
	for i := 0; i < staging_prefix.len; i++ {
		if to_lower_ascii(path[dir_len + i]) != staging_prefix[i] {
			return false
		}
	}
	return true
}

// Writes "<parent_dir>.rbnch-tmp.<hex_pid>.<hex_seq>.<hex_attempt>\0" into dst.
// Keeping the staging basename short (<= 48 bytes including NUL) ensures NAME_MAX (255) safety even
// when basename(path) itself is up to 255 bytes, while staying in the same directory for atomic rename.
fn write_c_tmp_path(path string, dir_len int, pid u64, seq u64, attempt u64, mut dst []u8) {
	mut pid_buf := [16]u8{}
	pid_len := format_u64_hex(pid, mut pid_buf)
	mut seq_buf := [16]u8{}
	seq_len := format_u64_hex(seq, mut seq_buf)
	mut att_buf := [16]u8{}
	att_len := format_u64_hex(attempt, mut att_buf)
	mut p := 0
	for i := 0; i < dir_len; i++ {
		dst[p] = path[i]
		p++
	}
	for i := 0; i < staging_prefix.len; i++ {
		dst[p] = staging_prefix[i]
		p++
	}
	for i := 0; i < pid_len; i++ {
		dst[p] = pid_buf[i]
		p++
	}
	dst[p] = `.`
	p++
	for i := 0; i < seq_len; i++ {
		dst[p] = seq_buf[i]
		p++
	}
	dst[p] = `.`
	p++
	for i := 0; i < att_len; i++ {
		dst[p] = att_buf[i]
		p++
	}
	dst[p] = 0
}

// save_file encodes b and writes it atomically to path, creating missing parent directories.
pub fn save_file(path string, b &Baseline) ! {
	mut cpath := alloc_c_path(path)!
	defer {
		unsafe { cpath.free() }
	}
	dir_len := parent_prefix_len(path)
	if basename_has_staging_prefix(path, dir_len) {
		return errors.new_literal(err_invalid_config, .invalid_input, 'path basename uses reserved baseline staging prefix')
	}
	if b == unsafe { nil } || !b.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'invalid or uninitialized baseline')
	}

	sz := b.encoded_size()!
	mut buf := []u8{len: sz, cap: sz}
	defer {
		unsafe { buf.free() }
	}
	n := b.encode_into(mut buf)!

	ensure_parent_dirs(path)!

	// Max staging basename: ".rbnch-tmp." (11) + 16 + "." (1) + 16 + "." (1) + 2 + NUL (1) = 48 <= 64.
	tmp_cap := dir_len + 64
	mut ctmp := []u8{len: tmp_cap, cap: tmp_cap}
	defer {
		unsafe { ctmp.free() }
	}
	pid := C.bench_baseline_pid()
	for attempt := u64(0); attempt < 64; attempt++ {
		seq := C.bench_baseline_next_seq()
		write_c_tmp_path(path, dir_len, pid, seq, attempt, mut ctmp)
		rc := unsafe {
			C.bench_baseline_write_atomic(&char(&cpath[0]), &char(&ctmp[0]), &buf[0], u64(n))
		}
		if rc == bench_io_ok {
			return
		}
		if rc != bench_io_exists {
			return errors.new_literal(err_io_failed, .unavailable, 'failed to write baseline file')
		}
	}
	return errors.new_literal(err_io_failed, .unavailable, 'failed to create unique temp file for baseline')
}

// load_file reads a baseline file from path and decodes it with full validation.
pub fn load_file(path string) !Baseline {
	mut cpath := alloc_c_path(path)!
	defer {
		unsafe { cpath.free() }
	}

	mut buf := []u8{len: max_baseline_frame_bytes, cap: max_baseline_frame_bytes}
	defer {
		unsafe { buf.free() }
	}
	mut out_len := u64(0)
	rc := unsafe {
		C.bench_baseline_read_file(&char(&cpath[0]), &buf[0], u64(max_baseline_frame_bytes),
			&out_len)
	}
	if rc == bench_io_too_large {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'baseline file exceeds max_baseline_frame_bytes')
	}
	if rc != bench_io_ok {
		return errors.new_literal(err_io_failed, .unavailable, 'failed to open or read baseline file')
	}
	if out_len < u64(wire_min_frame_len) {
		return errors.new_literal(err_corrupt_baseline, .corrupt, 'baseline file too short')
	}
	return decode(buf[..int(out_len)])
}

// compare_against_baseline compares a live candidate RunReport against a persisted Baseline.
pub fn compare_against_baseline(base &Baseline, candidate &bench.RunReport, cfg bench.BenchCompareConfig) !bench.RegressionReport {
	if base == unsafe { nil } || !base.is_valid() || candidate == unsafe { nil }
		|| !candidate.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'invalid or uninitialized baseline or candidate')
	}
	if !base.has_samples() {
		return errors.new_literal(err_missing_samples, .unavailable, 'baseline has no stored samples')
	}
	if cfg.metric == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'unset metric kind')
	}

	base_n := base.sample_count()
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
	ns_view := base.ns_per_op_view()
	match cfg.metric {
		.ns_per_op {
			for i := 0; i < base_n; i++ {
				base_vals[i] = ns_view[i]
			}
		}
		.ops_per_sec {
			for i := 0; i < base_n; i++ {
				v := ns_view[i]
				if v <= 0.0 {
					base_avail = false
					break
				}
				r := 1e9 / v
				if !math.is_finite(r) {
					base_avail = false
					break
				}
				base_vals[i] = r
			}
		}
		.bytes_per_sec {
			if !base.unit.has_bytes() {
				base_avail = false
			} else {
				bpo := f64(base.unit.bytes_per_iter()) / f64(base.unit.ops_per_iter())
				for i := 0; i < base_n; i++ {
					v := ns_view[i]
					if v <= 0.0 {
						base_avail = false
						break
					}
					r := (1e9 / v) * bpo
					if !math.is_finite(r) {
						base_avail = false
						break
					}
					base_vals[i] = r
				}
			}
		}
		.alloc_bytes_per_op {
			if !base.has_alloc_samples {
				base_avail = false
			} else {
				alloc_view := base.alloc_bytes_view()
				for i := 0; i < base_n; i++ {
					base_vals[i] = alloc_view[i]
				}
			}
		}
		.allocs_per_op {
			base_avail = false
		}
		.unset {
			base_avail = false
		}
	}

	mut cand_avail := true
	candidate.copy_metric_into(cfg.metric, mut cand_vals) or {
		if err.code() != bench.err_metric_unavailable {
			return err
		}
		errors.destroy_error(err)
		cand_avail = false
	}

	return bench.compare_series(bench.CompareSeries{
		name:      base.case_name
		env:       base.env
		unit:      base.unit
		protocol:  base.protocol
		quality:   base.quality
		values:    base_vals
		available: base_avail
		valid:     true
	}, bench.CompareSeries{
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
