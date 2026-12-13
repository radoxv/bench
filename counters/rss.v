// Pure-V Linux /proc/self/status process memory telemetry (RSS, peak RSS / VmHWM,
// and virtual size) with bounded M+1 reads, zero-allocation parsing on the success
// path, per-metric availability, and explicit non-Linux unsupported honesty.
module counters

import base.errors
import memory
import os

// Maximum accepted /proc/self/status payload in bytes before failing closed as truncated.
pub const max_proc_status_bytes = 65536

// Additional local stable error codes for module counters (50100..50199, disjoint from 50101..50112).
pub const err_malformed_proc_status = 50113
pub const err_duplicate_proc_field = 50114
pub const err_proc_status_overflow = 50115

pub enum MemoryBackendKind {
	unset
	linux_proc_status
	unsupported
}

// ProcessMemorySnapshot captures per-metric process memory readings.
// Missing, truncated, unreadable, or unsupported metrics carry explicit
// CounterAvailability != .available instead of fabricating 0.
pub struct ProcessMemorySnapshot {
	valid bool
pub:
	backend        MemoryBackendKind
	rss_avail      CounterAvailability
	peak_rss_avail CounterAvailability
	virtual_avail  CounterAvailability
	rss_bytes      u64
	peak_rss_bytes u64
	virtual_bytes  u64
}

// ProcessMemoryDelta captures checked signed deltas between two ProcessMemorySnapshots.
// Note: peak_rss_delta reflects the cumulative process-lifetime high-water mark (VmHWM);
// A/B comparisons of VmHWM require isolated processes because VmHWM never resets within a process.
pub struct ProcessMemoryDelta {
	valid bool
pub:
	backend            MemoryBackendKind
	rss_avail          CounterAvailability
	peak_rss_avail     CounterAvailability
	virtual_avail      CounterAvailability
	rss_delta          i64
	peak_rss_delta     i64
	virtual_delta      i64
	end_rss_bytes      u64
	end_peak_rss_bytes u64
	end_virtual_bytes  u64
}

pub type ProcStatusReadFn = fn (mut dst []u8, user_data voidptr) int

// is_valid reports whether s was constructed by a valid reader or parser.
pub fn (s ProcessMemorySnapshot) is_valid() bool {
	return s.valid && s.backend != .unset && s.rss_avail != .unset
		&& s.peak_rss_avail != .unset && s.virtual_avail != .unset
}

// is_valid reports whether d was constructed by diff_process_memory.
pub fn (d ProcessMemoryDelta) is_valid() bool {
	return d.valid && d.backend != .unset && d.rss_avail != .unset
		&& d.peak_rss_avail != .unset && d.virtual_avail != .unset
}

fn unavailable_linux_proc_status_snapshot() ProcessMemorySnapshot {
	return ProcessMemorySnapshot{
		valid:          true
		backend:        .linux_proc_status
		rss_avail:      .unavailable
		peak_rss_avail: .unavailable
		virtual_avail:  .unavailable
	}
}

fn unsupported_process_memory_snapshot() ProcessMemorySnapshot {
	return ProcessMemorySnapshot{
		valid:          true
		backend:        .unsupported
		rss_avail:      .unsupported
		peak_rss_avail: .unsupported
		virtual_avail:  .unsupported
	}
}

fn match_proc_prefix(raw string, start int, line_end int, prefix string) bool {
	if line_end - start < prefix.len {
		return false
	}
	for i := 0; i < prefix.len; i++ {
		if raw[start + i] != prefix[i] {
			return false
		}
	}
	return true
}

fn parse_proc_kib_field(raw string, value_start int, line_end int) !u64 {
	mut pos := value_start
	if pos >= line_end || (raw[pos] != ` ` && raw[pos] != `\t`) {
		return errors.new_literal(err_malformed_proc_status, .invalid_input, 'malformed proc status separator')
	}
	for pos < line_end && (raw[pos] == ` ` || raw[pos] == `\t`) {
		pos++
	}
	first_digit := pos
	mut kib := u64(0)
	for pos < line_end && raw[pos] >= `0` && raw[pos] <= `9` {
		digit := u64(raw[pos] - `0`)
		kib = memory.checked_mul_u64(kib, 10) or {
			errors.destroy_error(err)
			return errors.new_literal(err_proc_status_overflow, .invalid_input, 'proc status KiB value overflow')
		}
		kib = memory.checked_add_u64(kib, digit) or {
			errors.destroy_error(err)
			return errors.new_literal(err_proc_status_overflow, .invalid_input, 'proc status KiB value overflow')
		}
		pos++
	}
	if pos == first_digit || pos >= line_end || (raw[pos] != ` ` && raw[pos] != `\t`) {
		return errors.new_literal(err_malformed_proc_status, .invalid_input, 'malformed proc status KiB value')
	}
	for pos < line_end && (raw[pos] == ` ` || raw[pos] == `\t`) {
		pos++
	}
	if line_end - pos < 2 || raw[pos] != `k` || raw[pos + 1] != `B` {
		return errors.new_literal(err_malformed_proc_status, .invalid_input, 'malformed proc status unit')
	}
	pos += 2
	for pos < line_end && (raw[pos] == ` ` || raw[pos] == `\t`) {
		pos++
	}
	if pos != line_end {
		return errors.new_literal(err_malformed_proc_status, .invalid_input, 'trailing characters in proc status field')
	}
	return memory.checked_mul_u64(kib, 1024) or {
		errors.destroy_error(err)
		return errors.new_literal(err_proc_status_overflow, .invalid_input, 'proc status byte conversion overflow')
	}
}

// parse_linux_proc_status extracts VmRSS, VmHWM, and VmSize from a Linux /proc/*/status
// payload with zero heap allocations on the success path. Duplicate, malformed, or
// overflowing fields fail closed; absent individual metrics are reported as .unavailable.
pub fn parse_linux_proc_status(raw string) !ProcessMemorySnapshot {
	mut rss_avail := CounterAvailability.unavailable
	mut peak_rss_avail := CounterAvailability.unavailable
	mut virtual_avail := CounterAvailability.unavailable
	mut rss_bytes := u64(0)
	mut peak_rss_bytes := u64(0)
	mut virtual_bytes := u64(0)

	mut start := 0
	for start < raw.len {
		mut end := start
		for end < raw.len && raw[end] != `\n` {
			end++
		}
		mut line_end := end
		if line_end > start && raw[line_end - 1] == `\r` {
			line_end--
		}
		if match_proc_prefix(raw, start, line_end, 'VmRSS:') {
			if rss_avail == .available {
				return errors.new_literal(err_duplicate_proc_field, .conflict, 'duplicate VmRSS field')
			}
			rss_bytes = parse_proc_kib_field(raw, start + 6, line_end)!
			rss_avail = .available
		} else if match_proc_prefix(raw, start, line_end, 'VmHWM:') {
			if peak_rss_avail == .available {
				return errors.new_literal(err_duplicate_proc_field, .conflict, 'duplicate VmHWM field')
			}
			peak_rss_bytes = parse_proc_kib_field(raw, start + 6, line_end)!
			peak_rss_avail = .available
		} else if match_proc_prefix(raw, start, line_end, 'VmSize:') {
			if virtual_avail == .available {
				return errors.new_literal(err_duplicate_proc_field, .conflict, 'duplicate VmSize field')
			}
			virtual_bytes = parse_proc_kib_field(raw, start + 7, line_end)!
			virtual_avail = .available
		}
		start = end + 1
	}

	return ProcessMemorySnapshot{
		valid:          true
		backend:        .linux_proc_status
		rss_avail:      rss_avail
		peak_rss_avail: peak_rss_avail
		virtual_avail:  virtual_avail
		rss_bytes:      rss_bytes
		peak_rss_bytes: peak_rss_bytes
		virtual_bytes:  virtual_bytes
	}
}

struct OsFileStatusReader {
mut:
	file os.File
}

fn os_file_read_chunk(mut dst []u8, user_data voidptr) int {
	mut r := unsafe { &OsFileStatusReader(user_data) }
	n := r.file.read(mut dst) or {
		if err is os.Eof {
			errors.destroy_error(err)
			return 0
		}
		msg := err.msg()
		unsafe { msg.free() }
		errors.destroy_error(err)
		return -1
	}
	if n <= 0 {
		return 0
	}
	return n
}

// read_proc_status_bounded reads a Linux /proc/*/status stream via read_fn into a fixed
// (max_bytes + 1) buffer without os.stat so exact-M EOF is distinguished from M+1 truncation.
// Nil reader, invalid cap, I/O failure, truncation (> max_bytes), or parse error fail closed
// with all metrics marked .unavailable (never partial data).
pub fn read_proc_status_bounded(read_fn ProcStatusReadFn, user_data voidptr, max_bytes int) ProcessMemorySnapshot {
	if read_fn == unsafe { nil } || max_bytes <= 0 || max_bytes > max_proc_status_bytes {
		return unavailable_linux_proc_status_snapshot()
	}
	buf_len := max_bytes + 1
	mut buf := []u8{len: buf_len, cap: buf_len}
	mut total := 0
	mut read_err := false
	for total < buf_len {
		mut dst := unsafe { buf[total..buf_len] }
		n := read_fn(mut dst, user_data)
		if n == 0 {
			break
		}
		if n < 0 || n > dst.len {
			read_err = true
			break
		}
		total += n
	}
	if read_err || total > max_bytes {
		unsafe { buf.free() }
		return unavailable_linux_proc_status_snapshot()
	}
	raw := unsafe { tos(buf.data, total) }
	snap := parse_linux_proc_status(raw) or {
		errors.destroy_error(err)
		unsafe { buf.free() }
		return unavailable_linux_proc_status_snapshot()
	}
	unsafe { buf.free() }
	return snap
}

fn read_linux_proc_status_path(path string, max_bytes int) ProcessMemorySnapshot {
	f := os.open(path) or {
		msg := err.msg()
		unsafe { msg.free() }
		errors.destroy_error(err)
		return unavailable_linux_proc_status_snapshot()
	}
	mut reader := &OsFileStatusReader{
		file: f
	}
	snap := read_proc_status_bounded(os_file_read_chunk, voidptr(reader), max_bytes)
	reader.file.close()
	unsafe { free(reader) }
	return snap
}

// read_process_memory reads the current process memory snapshot.
// On Linux, reads /proc/self/status into a fixed (max_proc_status_bytes + 1) buffer
// without os.stat; truncated or unreadable payloads return .unavailable (never partial data).
// On non-Linux hosts, returns backend: .unsupported with all metrics .unsupported.
pub fn read_process_memory() ProcessMemorySnapshot {
	$if linux {
		return read_linux_proc_status_path('/proc/self/status', max_proc_status_bytes)
	} $else {
		return unsupported_process_memory_snapshot()
	}
}

fn combine_memory_unavailability(a CounterAvailability, b CounterAvailability) CounterAvailability {
	if a == .available {
		return normalize_non_measurable(b)
	}
	if b == .available {
		return normalize_non_measurable(a)
	}
	return worst_unavailable(normalize_non_measurable(a), normalize_non_measurable(b))
}

// diff_process_memory computes checked signed deltas between start and end snapshots.
// Requires valid snapshots from the same backend; unavailable/unsupported metrics
// remain explicitly marked without fabricating 0 deltas.
// Note: peak_rss_delta tracks the cumulative process-lifetime VmHWM; isolate processes
// for A/B peak RSS comparisons.
pub fn diff_process_memory(start ProcessMemorySnapshot, end ProcessMemorySnapshot) !ProcessMemoryDelta {
	if !start.is_valid() || !end.is_valid() {
		return errors.new_literal(err_snapshot_mismatch, .conflict, 'invalid process memory snapshot')
	}
	if start.backend != end.backend {
		return errors.new_literal(err_snapshot_mismatch, .conflict, 'process memory snapshot backend mismatch')
	}

	mut rss_avail := CounterAvailability.unavailable
	mut rss_delta := i64(0)
	mut end_rss := u64(0)
	if start.rss_avail == .available && end.rss_avail == .available {
		rss_delta = checked_signed_u64_delta(start.rss_bytes, end.rss_bytes)!
		rss_avail = .available
		end_rss = end.rss_bytes
	} else {
		rss_avail = combine_memory_unavailability(start.rss_avail, end.rss_avail)
	}

	mut peak_rss_avail := CounterAvailability.unavailable
	mut peak_rss_delta := i64(0)
	mut end_peak_rss := u64(0)
	if start.peak_rss_avail == .available && end.peak_rss_avail == .available {
		peak_rss_delta = checked_signed_u64_delta(start.peak_rss_bytes, end.peak_rss_bytes)!
		peak_rss_avail = .available
		end_peak_rss = end.peak_rss_bytes
	} else {
		peak_rss_avail = combine_memory_unavailability(start.peak_rss_avail, end.peak_rss_avail)
	}

	mut virtual_avail := CounterAvailability.unavailable
	mut virtual_delta := i64(0)
	mut end_virtual := u64(0)
	if start.virtual_avail == .available && end.virtual_avail == .available {
		virtual_delta = checked_signed_u64_delta(start.virtual_bytes, end.virtual_bytes)!
		virtual_avail = .available
		end_virtual = end.virtual_bytes
	} else {
		virtual_avail = combine_memory_unavailability(start.virtual_avail, end.virtual_avail)
	}

	return ProcessMemoryDelta{
		valid:              true
		backend:            start.backend
		rss_avail:          rss_avail
		peak_rss_avail:     peak_rss_avail
		virtual_avail:      virtual_avail
		rss_delta:          rss_delta
		peak_rss_delta:     peak_rss_delta
		virtual_delta:      virtual_delta
		end_rss_bytes:      end_rss
		end_peak_rss_bytes: end_peak_rss
		end_virtual_bytes:  end_virtual
	}
}
