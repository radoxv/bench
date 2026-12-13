module counters

import base.errors
import check

fn expect_rss_err_code(err IError, expected_code int) {
	code := errors.code_of(err)
	errors.destroy_error(err)
	assert code == expected_code
}

struct MockStatusReader {
	data      string
	max_chunk int
	fail_at   int = -1
mut:
	offset int
	calls  int
}

fn mock_status_read(mut dst []u8, user_data voidptr) int {
	mut st := unsafe { &MockStatusReader(user_data) }
	st.calls++
	if st.fail_at >= 0 && st.calls == st.fail_at {
		return -1
	}
	if st.offset >= st.data.len {
		return 0
	}
	rem := st.data.len - st.offset
	mut n := if dst.len < rem { dst.len } else { rem }
	if st.max_chunk > 0 && n > st.max_chunk {
		n = st.max_chunk
	}
	for i := 0; i < n; i++ {
		dst[i] = st.data[st.offset + i]
	}
	st.offset += n
	return n
}

fn test_parse_linux_proc_status_valid_and_last_line_without_newline() {
	raw := 'Name:\tbench\nVmPeak:\t   9999 kB\nVmSize:\t  12345 kB\nVmHWM:\t   4096 kB\nVmRSS:\t   2048 kB'
	snap := parse_linux_proc_status(raw) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert snap.is_valid()
	assert snap.backend == .linux_proc_status
	assert snap.rss_avail == .available
	assert snap.peak_rss_avail == .available
	assert snap.virtual_avail == .available
	assert snap.rss_bytes == u64(2048) * 1024
	assert snap.peak_rss_bytes == u64(4096) * 1024
	assert snap.virtual_bytes == u64(12345) * 1024

	// CRLF and zero KiB reading are valid.
	raw_crlf := 'VmRSS: 0 kB\r\nVmHWM:\t 1 kB\r\nVmSize:\t2 kB\r\n'
	snap_crlf := parse_linux_proc_status(raw_crlf) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert snap_crlf.is_valid()
	assert snap_crlf.rss_avail == .available && snap_crlf.rss_bytes == 0
	assert snap_crlf.peak_rss_avail == .available && snap_crlf.peak_rss_bytes == 1024
	assert snap_crlf.virtual_avail == .available && snap_crlf.virtual_bytes == 2048
}

fn test_parse_linux_proc_status_partial_missing_never_fabricates_zero() {
	only_rss := 'Name:\ttest\nVmRSS:\t 512 kB\nThreads:\t1\n'
	s1 := parse_linux_proc_status(only_rss) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert s1.is_valid()
	assert s1.rss_avail == .available && s1.rss_bytes == u64(512) * 1024
	assert s1.peak_rss_avail == .unavailable && s1.peak_rss_bytes == 0
	assert s1.virtual_avail == .unavailable && s1.virtual_bytes == 0

	no_vm := 'Name:\tkthreadd\nState:\tS (sleeping)\n'
	s2 := parse_linux_proc_status(no_vm) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert s2.is_valid()
	assert s2.backend == .linux_proc_status
	assert s2.rss_avail == .unavailable
	assert s2.peak_rss_avail == .unavailable
	assert s2.virtual_avail == .unavailable
}

fn test_parse_linux_proc_status_rejects_duplicates_malformed_and_overflow() {
	// Duplicates for each metric
	if _ := parse_linux_proc_status('VmRSS:\t10 kB\nVmRSS:\t20 kB\n') {
		assert false
	} else {
		expect_rss_err_code(err, err_duplicate_proc_field)
	}
	if _ := parse_linux_proc_status('VmHWM:\t10 kB\nVmHWM:\t20 kB\n') {
		assert false
	} else {
		expect_rss_err_code(err, err_duplicate_proc_field)
	}
	if _ := parse_linux_proc_status('VmSize:\t10 kB\nVmSize:\t20 kB\n') {
		assert false
	} else {
		expect_rss_err_code(err, err_duplicate_proc_field)
	}

	// Malformed lines
	malformed := [
		'VmRSS:10 kB\n',
		'VmRSS:\tabc kB\n',
		'VmRSS:\t-5 kB\n',
		'VmRSS:\t10kB\n',
		'VmRSS:\t10 MB\n',
		'VmRSS:\t10 kb\n',
		'VmRSS:\t10\n',
		'VmRSS:\t10 kB extra\n',
		'VmHWM:\t   \n',
		'VmSize:\t10 kBytes\n',
	]!
	for bad in malformed {
		if _ := parse_linux_proc_status(bad) {
			assert false
		} else {
			expect_rss_err_code(err, err_malformed_proc_status)
		}
	}

	// Exact boundary: 2^54 - 1 = 18014398509481983 fits u64 after * 1024
	max_ok := parse_linux_proc_status('VmRSS:\t18014398509481983 kB\n') or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert max_ok.rss_avail == .available
	assert max_ok.rss_bytes == u64(18014398509481983) * 1024

	// Overflow: 2^54 = 18014398509481984 overflows * 1024
	if _ := parse_linux_proc_status('VmRSS:\t18014398509481984 kB\n') {
		assert false
	} else {
		expect_rss_err_code(err, err_proc_status_overflow)
	}
	// Overflow during decimal digit accumulation (> max_u64)
	if _ := parse_linux_proc_status('VmSize:\t99999999999999999999999 kB\n') {
		assert false
	} else {
		expect_rss_err_code(err, err_proc_status_overflow)
	}
}

fn test_read_proc_status_bounded_m_minus_1_m_m_plus_1_and_short_reads() {
	payload := 'VmSize:\t300 kB\nVmHWM:\t200 kB\nVmRSS:\t100 kB'
	m := payload.len

	// M - 1: payload length < cap (cap = m + 1) -> valid
	mut r_m_minus_1 := MockStatusReader{
		data:      payload
		max_chunk: 0
	}
	s_lt := read_proc_status_bounded(mock_status_read, voidptr(&r_m_minus_1), m + 1)
	assert s_lt.is_valid()
	assert s_lt.rss_avail == .available && s_lt.rss_bytes == u64(100) * 1024
	assert s_lt.peak_rss_avail == .available && s_lt.peak_rss_bytes == u64(200) * 1024
	assert s_lt.virtual_avail == .available && s_lt.virtual_bytes == u64(300) * 1024

	// Exact M: payload length == cap -> valid (M+1 buffer sees EOF at M)
	mut r_exact_m := MockStatusReader{
		data:      payload
		max_chunk: 0
	}
	s_eq := read_proc_status_bounded(mock_status_read, voidptr(&r_exact_m), m)
	assert s_eq.is_valid()
	assert s_eq.rss_avail == .available && s_eq.rss_bytes == u64(100) * 1024
	assert s_eq.peak_rss_avail == .available && s_eq.peak_rss_bytes == u64(200) * 1024
	assert s_eq.virtual_avail == .available && s_eq.virtual_bytes == u64(300) * 1024

	// M + 1: payload length == cap + 1 -> truncated, MUST fail closed as .unavailable (never partial data)
	mut r_m_plus_1 := MockStatusReader{
		data:      payload
		max_chunk: 0
	}
	s_gt := read_proc_status_bounded(mock_status_read, voidptr(&r_m_plus_1), m - 1)
	assert s_gt.is_valid()
	assert s_gt.backend == .linux_proc_status
	assert s_gt.rss_avail == .unavailable && s_gt.rss_bytes == 0
	assert s_gt.peak_rss_avail == .unavailable && s_gt.peak_rss_bytes == 0
	assert s_gt.virtual_avail == .unavailable && s_gt.virtual_bytes == 0

	// Short reads (3 bytes per read call) at exact M -> succeeds across multiple iterations
	mut r_short_ok := MockStatusReader{
		data:      payload
		max_chunk: 3
	}
	s_short := read_proc_status_bounded(mock_status_read, voidptr(&r_short_ok), m)
	assert r_short_ok.calls > 5
	assert s_short.is_valid()
	assert s_short.rss_avail == .available && s_short.rss_bytes == u64(100) * 1024

	// Short reads hitting M + 1 truncation -> .unavailable
	mut r_short_trunc := MockStatusReader{
		data:      payload
		max_chunk: 4
	}
	s_short_t := read_proc_status_bounded(mock_status_read, voidptr(&r_short_trunc), m - 1)
	assert s_short_t.is_valid()
	assert s_short_t.rss_avail == .unavailable
	assert s_short_t.peak_rss_avail == .unavailable
	assert s_short_t.virtual_avail == .unavailable

	// Mid-stream I/O error -> .unavailable
	mut r_io_err := MockStatusReader{
		data:      payload
		max_chunk: 5
		fail_at:   3
	}
	s_err := read_proc_status_bounded(mock_status_read, voidptr(&r_io_err), m + 16)
	assert s_err.is_valid()
	assert s_err.rss_avail == .unavailable
	assert s_err.peak_rss_avail == .unavailable
	assert s_err.virtual_avail == .unavailable

	// Nil reader or cap > max_proc_status_bytes -> fail closed as .unavailable
	s_nil := read_proc_status_bounded(unsafe { nil }, unsafe { nil }, 64)
	assert s_nil.is_valid() && s_nil.rss_avail == .unavailable
	mut r_over_cap := MockStatusReader{
		data: payload
	}
	s_over_cap := read_proc_status_bounded(mock_status_read, voidptr(&r_over_cap), max_proc_status_bytes + 1)
	assert s_over_cap.is_valid() && s_over_cap.rss_avail == .unavailable
}

fn test_read_process_memory_host_and_diff_validation() {
	snap := read_process_memory()
	assert snap.is_valid()
	$if linux {
		assert snap.backend == .linux_proc_status
		assert snap.rss_avail == .available && snap.rss_bytes > 0
		assert snap.peak_rss_avail == .available && snap.peak_rss_bytes >= snap.rss_bytes
		assert snap.virtual_avail == .available && snap.virtual_bytes >= snap.rss_bytes

		// Real /proc/self/status truncation and missing-file error paths fail closed with 0 leaks.
		s_trunc := read_linux_proc_status_path('/proc/self/status', 8)
		assert s_trunc.is_valid()
		assert s_trunc.backend == .linux_proc_status
		assert s_trunc.rss_avail == .unavailable
		assert s_trunc.peak_rss_avail == .unavailable
		assert s_trunc.virtual_avail == .unavailable

		s_missing := read_linux_proc_status_path('/proc/self/status_nonexistent_bench_test_xyz',
			max_proc_status_bytes)
		assert s_missing.is_valid()
		assert s_missing.backend == .linux_proc_status
		assert s_missing.rss_avail == .unavailable
		assert s_missing.peak_rss_avail == .unavailable
		assert s_missing.virtual_avail == .unavailable
	} $else {
		assert snap.backend == .unsupported
		assert snap.rss_avail == .unsupported
		assert snap.peak_rss_avail == .unsupported
		assert snap.virtual_avail == .unsupported
	}

	// Zero-value snapshots fail closed
	zero_snap := ProcessMemorySnapshot{}
	assert !zero_snap.is_valid()
	if _ := diff_process_memory(zero_snap, snap) {
		assert false
	} else {
		expect_rss_err_code(err, err_snapshot_mismatch)
	}
	if _ := diff_process_memory(snap, zero_snap) {
		assert false
	} else {
		expect_rss_err_code(err, err_snapshot_mismatch)
	}

	// Backend mismatch rejected
	s_linux := parse_linux_proc_status('VmRSS:\t10 kB\nVmHWM:\t20 kB\nVmSize:\t30 kB\n') or {
		errors.destroy_error(err)
		assert false
		return
	}
	s_unsup := unsupported_process_memory_snapshot()
	if _ := diff_process_memory(s_linux, s_unsup) {
		assert false
	} else {
		expect_rss_err_code(err, err_snapshot_mismatch)
	}

	// Unsupported-vs-unsupported returns valid unsupported delta (missing != 0)
	d_unsup := diff_process_memory(s_unsup, s_unsup) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert d_unsup.is_valid()
	assert d_unsup.backend == .unsupported
	assert d_unsup.rss_avail == .unsupported
	assert d_unsup.peak_rss_avail == .unsupported
	assert d_unsup.virtual_avail == .unsupported

	// Per-metric availability preserved independently in diff
	s_partial_a := parse_linux_proc_status('VmRSS:\t100 kB\nVmSize:\t500 kB\n') or {
		errors.destroy_error(err)
		assert false
		return
	}
	s_partial_b := parse_linux_proc_status('VmRSS:\t80 kB\nVmHWM:\t200 kB\nVmSize:\t600 kB\n') or {
		errors.destroy_error(err)
		assert false
		return
	}
	d_part := diff_process_memory(s_partial_a, s_partial_b) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert d_part.is_valid()
	assert d_part.rss_avail == .available && d_part.rss_delta == -i64(20 * 1024)
	assert d_part.end_rss_bytes == u64(80 * 1024)
	assert d_part.peak_rss_avail == .unavailable && d_part.peak_rss_delta == 0
	assert d_part.virtual_avail == .available && d_part.virtual_delta == i64(100 * 1024)
	assert d_part.end_virtual_bytes == u64(600 * 1024)

	// Signed i64 delta overflow rejected
	s_low := ProcessMemorySnapshot{
		valid:          true
		backend:        .linux_proc_status
		rss_avail:      .available
		peak_rss_avail: .unavailable
		virtual_avail:  .unavailable
		rss_bytes:      0
	}
	s_high := ProcessMemorySnapshot{
		valid:          true
		backend:        .linux_proc_status
		rss_avail:      .available
		peak_rss_avail: .unavailable
		virtual_avail:  .unavailable
		rss_bytes:      u64(max_i64) + 1
	}
	if _ := diff_process_memory(s_low, s_high) {
		assert false
	} else {
		expect_rss_err_code(err, err_counter_overflow)
	}

	// Exact min_i64 signed delta succeeds; magnitude 2^63 + 1 fails closed.
	d_min := diff_process_memory(s_high, s_low) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert d_min.is_valid() && d_min.rss_avail == .available && d_min.rss_delta == min_i64

	s_too_high := ProcessMemorySnapshot{
		valid:          true
		backend:        .linux_proc_status
		rss_avail:      .available
		peak_rss_avail: .unavailable
		virtual_avail:  .unavailable
		rss_bytes:      u64(max_i64) + 2
	}
	if _ := diff_process_memory(s_too_high, s_low) {
		assert false
	} else {
		expect_rss_err_code(err, err_counter_overflow)
	}
}

fn test_law_diff_process_memory_antisymmetry_and_zero_identity() {
	seed := check.new_seed(0x517cc1b727220a95, 0x94d049bb133111eb, .xoshiro256ss_v1) or {
		errors.destroy_error(err)
		assert false
		return
	}
	mut rng := seed.rng() or {
		errors.destroy_error(err)
		assert false
		return
	}

	for _ in 0 .. 100 {
		a_rss := (rng.next_u64_bounded(1000000) or {
			errors.destroy_error(err)
			assert false
			return
		}) * 1024
		b_rss := (rng.next_u64_bounded(1000000) or {
			errors.destroy_error(err)
			assert false
			return
		}) * 1024
		a_hwm := (rng.next_u64_bounded(1000000) or {
			errors.destroy_error(err)
			assert false
			return
		}) * 1024
		b_hwm := (rng.next_u64_bounded(1000000) or {
			errors.destroy_error(err)
			assert false
			return
		}) * 1024
		a_vsz := (rng.next_u64_bounded(1000000) or {
			errors.destroy_error(err)
			assert false
			return
		}) * 1024
		b_vsz := (rng.next_u64_bounded(1000000) or {
			errors.destroy_error(err)
			assert false
			return
		}) * 1024

		sa := ProcessMemorySnapshot{
			valid:          true
			backend:        .linux_proc_status
			rss_avail:      .available
			peak_rss_avail: .available
			virtual_avail:  .available
			rss_bytes:      a_rss
			peak_rss_bytes: a_hwm
			virtual_bytes:  a_vsz
		}
		sb := ProcessMemorySnapshot{
			valid:          true
			backend:        .linux_proc_status
			rss_avail:      .available
			peak_rss_avail: .available
			virtual_avail:  .available
			rss_bytes:      b_rss
			peak_rss_bytes: b_hwm
			virtual_bytes:  b_vsz
		}

		d_ab := diff_process_memory(sa, sb) or {
			errors.destroy_error(err)
			assert false
			return
		}
		d_ba := diff_process_memory(sb, sa) or {
			errors.destroy_error(err)
			assert false
			return
		}
		d_aa := diff_process_memory(sa, sa) or {
			errors.destroy_error(err)
			assert false
			return
		}
		assert d_ab.rss_delta == -d_ba.rss_delta
		assert d_ab.peak_rss_delta == -d_ba.peak_rss_delta
		assert d_ab.virtual_delta == -d_ba.virtual_delta
		assert d_aa.rss_delta == 0 && d_aa.peak_rss_delta == 0 && d_aa.virtual_delta == 0
	}
}
