module counters

import base.errors
import base.resources

fn expect_err_code(err IError, expected_code int) {
	code := errors.code_of(err)
	errors.destroy_error(err)
	assert code == expected_code
}

struct MockProviderState {
mut:
	open_calls        int
	close_calls       int
	read_calls        int
	fail_on_open_kind CounterKind         = .unset
	fail_open_avail   CounterAvailability = .unavailable
	start_raw         u64
	end_raw           u64
	start_enabled_ns  u64
	end_enabled_ns    u64
	start_running_ns  u64
	end_running_ns    u64
	start_avail       CounterAvailability = .available
	end_avail         CounterAvailability = .available
	phase             int
}

fn mock_open(kind CounterKind, user_data voidptr) CounterAvailability {
	mut st := unsafe { &MockProviderState(user_data) }
	st.open_calls++
	if st.fail_on_open_kind != .unset && kind == st.fail_on_open_kind {
		return st.fail_open_avail
	}
	return .available
}

fn mock_read(kind CounterKind, user_data voidptr) CounterReadRaw {
	mut st := unsafe { &MockProviderState(user_data) }
	st.read_calls++
	_ = kind
	if st.phase == 0 {
		return CounterReadRaw{
			raw_value:       st.start_raw
			time_enabled_ns: st.start_enabled_ns
			time_running_ns: st.start_running_ns
			availability:    st.start_avail
		}
	}
	return CounterReadRaw{
		raw_value:       st.end_raw
		time_enabled_ns: st.end_enabled_ns
		time_running_ns: st.end_running_ns
		availability:    st.end_avail
	}
}

fn mock_close(kind CounterKind, user_data voidptr) {
	mut st := unsafe { &MockProviderState(user_data) }
	_ = kind
	st.close_calls++
}

fn test_open_config_validation() {
	mut st := &MockProviderState{}
	defer {
		unsafe { free(st) }
	}
	valid_spec := CounterSpec{
		kind:        .cpu_cycles
		bit_width:   64
		wrap_policy: .single_wrap
	}
	mut one_spec := []CounterSpec{len: 1, cap: 1, init: valid_spec}
	defer {
		unsafe { one_spec.free() }
	}
	empty_specs := []CounterSpec{}

	if s := open(CounterSetConfig{
		backend:     .unset
		open_policy: .require_all
		specs:       one_spec
	})
	{
		mut owned := s
		owned.close()
		assert false
	} else {
		expect_err_code(err, err_invalid_config)
	}

	if s := open(CounterSetConfig{
		backend:     .custom_provider
		open_policy: .unset
		specs:       one_spec
		custom_open: mock_open
		custom_read: mock_read
		user_data:   voidptr(st)
	})
	{
		mut owned := s
		owned.close()
		assert false
	} else {
		expect_err_code(err, err_invalid_config)
	}

	if s := open(CounterSetConfig{
		backend:     .custom_provider
		open_policy: .require_all
		specs:       empty_specs
		custom_open: mock_open
		custom_read: mock_read
		user_data:   voidptr(st)
	})
	{
		mut owned := s
		owned.close()
		assert false
	} else {
		expect_err_code(err, err_invalid_config)
	}

	mut too_many := []CounterSpec{len: max_counters_per_set + 1, cap: max_counters_per_set + 1, init: valid_spec}
	if s := open(CounterSetConfig{
		backend:     .custom_provider
		open_policy: .require_all
		specs:       too_many
		custom_open: mock_open
		custom_read: mock_read
		user_data:   voidptr(st)
	})
	{
		mut owned := s
		owned.close()
		assert false
	} else {
		expect_err_code(err, err_limit_exceeded)
	}
	unsafe { too_many.free() }

	if s := open(CounterSetConfig{
		backend:     .os_perf
		open_policy: .require_all
		specs:       one_spec
		custom_open: mock_open
	})
	{
		mut owned := s
		owned.close()
		assert false
	} else {
		expect_err_code(err, err_invalid_config)
	}

	mut bad_width_spec := []CounterSpec{len: 1, cap: 1, init: CounterSpec{
		kind:        .cpu_cycles
		bit_width:   48
		wrap_policy: .single_wrap
	}}
	if s := open(CounterSetConfig{
		backend:     .os_perf
		open_policy: .require_all
		specs:       bad_width_spec
	})
	{
		mut owned := s
		owned.close()
		assert false
	} else {
		expect_err_code(err, err_invalid_counter)
	}
	unsafe { bad_width_spec.free() }

	if s := open(CounterSetConfig{
		backend:     .custom_provider
		open_policy: .require_all
		specs:       one_spec
		custom_open: mock_open
	})
	{
		mut owned := s
		owned.close()
		assert false
	} else {
		expect_err_code(err, err_invalid_config)
	}

	bad_specs := [
		CounterSpec{
			kind:        .unset
			bit_width:   64
			wrap_policy: .single_wrap
		},
		CounterSpec{
			kind:        .cpu_cycles
			bit_width:   0
			wrap_policy: .single_wrap
		},
		CounterSpec{
			kind:        .cpu_cycles
			bit_width:   65
			wrap_policy: .single_wrap
		},
		CounterSpec{
			kind:        .cpu_cycles
			bit_width:   64
			wrap_policy: .unset
		},
	]!
	mut single_bad := []CounterSpec{len: 1, cap: 1}
	for bad in bad_specs {
		single_bad[0] = bad
		if s := open(CounterSetConfig{
			backend:     .custom_provider
			open_policy: .require_all
			specs:       single_bad
			custom_open: mock_open
			custom_read: mock_read
			user_data:   voidptr(st)
		})
		{
			mut owned := s
			owned.close()
			assert false
		} else {
			expect_err_code(err, err_invalid_counter)
		}
	}
	unsafe { single_bad.free() }

	mut dup_specs := []CounterSpec{len: 2, cap: 2, init: valid_spec}
	if s := open(CounterSetConfig{
		backend:     .custom_provider
		open_policy: .require_all
		specs:       dup_specs
		custom_open: mock_open
		custom_read: mock_read
		user_data:   voidptr(st)
	})
	{
		mut owned := s
		owned.close()
		assert false
	} else {
		expect_err_code(err, err_duplicate_counter)
	}
	unsafe { dup_specs.free() }
}

fn test_os_perf_probe_best_effort_explicit() {
	mut specs := []CounterSpec{len: 5, cap: 5}
	specs[0] = CounterSpec{
		kind:        .cpu_cycles
		bit_width:   64
		wrap_policy: .single_wrap
	}
	specs[1] = CounterSpec{
		kind:        .instructions
		bit_width:   64
		wrap_policy: .single_wrap
	}
	specs[2] = CounterSpec{
		kind:        .task_clock_ns
		bit_width:   64
		wrap_policy: .single_wrap
	}
	specs[3] = CounterSpec{
		kind:        .page_faults
		bit_width:   64
		wrap_policy: .single_wrap
	}
	specs[4] = CounterSpec{
		kind:        .context_switches
		bit_width:   64
		wrap_policy: .single_wrap
	}

	mut set := &CounterSet{}
	unsafe {
		*set = open(CounterSetConfig{
			backend:     .os_perf
			open_policy: .best_effort_explicit
			specs:       specs
		}) or {
			specs.free()
			free(set)
			errors.destroy_error(err)
			assert false
			return
		}
	}
	unsafe { specs.free() }
	defer {
		set.destroy()
		unsafe { free(set) }
	}

	assert set.is_valid()
	assert !set.is_closed()
	assert set.len() == 5
	assert set.set_id() != 0

	start := set.read() or {
		set.destroy()
		errors.destroy_error(err)
		assert false
		return
	}
	mut acc := u64(0)
	for i in 0 .. 10000 {
		acc += u64(i) * 3 + 1
	}
	assert acc > 0
	end := set.read() or {
		set.destroy()
		errors.destroy_error(err)
		assert false
		return
	}

	d := diff(start, end) or {
		set.destroy()
		errors.destroy_error(err)
		assert false
		return
	}
	assert d.is_valid()
	assert d.len() == 5
	for i in 0 .. d.len() {
		entry := d.at(i) or {
			set.destroy()
			errors.destroy_error(err)
			assert false
			return
		}
		assert entry.availability != .unset
		if entry.has_value() {
			assert entry.value() != none
			assert entry.raw() != none
		} else {
			assert !entry.is_exact()
			assert entry.value() == none
			assert entry.raw() == none
		}
	}

	set.close()
	assert set.is_closed()
	assert !set.is_valid()
	set.close()
	set.destroy()
}

fn test_require_all_rollback_counts() {
	mut specs := []CounterSpec{len: 4, cap: 4}
	specs[0] = CounterSpec{
		kind:        .cpu_cycles
		bit_width:   64
		wrap_policy: .single_wrap
	}
	specs[1] = CounterSpec{
		kind:        .instructions
		bit_width:   64
		wrap_policy: .single_wrap
	}
	specs[2] = CounterSpec{
		kind:        .cache_misses
		bit_width:   64
		wrap_policy: .single_wrap
	}
	specs[3] = CounterSpec{
		kind:        .task_clock_ns
		bit_width:   64
		wrap_policy: .single_wrap
	}
	defer {
		unsafe { specs.free() }
	}

	fail_avails := [
		CounterAvailability.permission_denied,
		CounterAvailability.unsupported,
		CounterAvailability.unavailable,
	]!
	expected_codes := [err_permission_denied, err_counter_unsupported, err_counter_unavailable]!

	mut st := &MockProviderState{
		fail_on_open_kind: .task_clock_ns
	}
	defer {
		unsafe { free(st) }
	}

	for idx in 0 .. 3 {
		st.open_calls = 0
		st.close_calls = 0
		st.fail_open_avail = fail_avails[idx]
		if s := open(CounterSetConfig{
			backend:      .custom_provider
			open_policy:  .require_all
			specs:        specs
			custom_open:  mock_open
			custom_read:  mock_read
			custom_close: mock_close
			user_data:    voidptr(st)
		})
		{
			mut owned := s
			owned.close()
			assert false
		} else {
			expect_err_code(err, expected_codes[idx])
		}
		assert st.open_calls == 4
		assert st.close_calls == 3
	}
}

fn test_closed_and_uninitialized_counter_set() {
	mut zero := &CounterSet{}
	defer {
		unsafe { free(zero) }
	}
	assert !zero.is_valid()
	assert zero.is_closed()
	assert zero.len() == 0
	assert zero.availability(.cpu_cycles) == .unset
	if _ := zero.read() {
		assert false
	} else {
		expect_err_code(err, err_uninitialized)
	}
	zero.close()
	zero.destroy()

	mut st := &MockProviderState{}
	defer {
		unsafe { free(st) }
	}
	mut specs := []CounterSpec{len: 1, cap: 1, init: CounterSpec{
		kind:        .cpu_cycles
		bit_width:   64
		wrap_policy: .single_wrap
	}}
	mut set := &CounterSet{}
	unsafe {
		*set = open(CounterSetConfig{
			backend:      .custom_provider
			open_policy:  .require_all
			specs:        specs
			custom_open:  mock_open
			custom_read:  mock_read
			custom_close: mock_close
			user_data:    voidptr(st)
		}) or {
			specs.free()
			free(set)
			errors.destroy_error(err)
			assert false
			return
		}
	}
	unsafe { specs.free() }
	defer {
		set.destroy()
		unsafe { free(set) }
	}

	assert set.availability(.cpu_cycles) == .available
	assert set.availability(.instructions) == .unset

	set.close()
	assert set.is_closed()
	assert !set.is_valid()
	assert st.close_calls == 1
	set.close()
	set.destroy()
	assert st.close_calls == 1

	if _ := set.read() {
		assert false
	} else {
		expect_err_code(err, err_closed)
	}
}

fn test_snapshot_and_delta_accessors() {
	ed := empty_delta()
	assert ed.is_valid()
	assert ed.len() == 0
	assert ed.find(.cpu_cycles) == none
	if _ := ed.at(0) {
		assert false
	} else {
		expect_err_code(err, err_invalid_counter)
	}

	zero_snap := CounterSnapshot{}
	assert !zero_snap.is_valid()
	assert zero_snap.len() == 0
	assert zero_snap.find(.cpu_cycles) == none
	if _ := zero_snap.at(0) {
		assert false
	} else {
		expect_err_code(err, err_uninitialized)
	}

	zero_delta := CounterDelta{}
	assert !zero_delta.is_valid()
	assert zero_delta.len() == 0
	if _ := zero_delta.at(0) {
		assert false
	} else {
		expect_err_code(err, err_uninitialized)
	}
}

fn test_diff_enabled_running_edge_cases() {
	mut st := &MockProviderState{}
	defer {
		unsafe { free(st) }
	}
	mut specs := []CounterSpec{len: 1, cap: 1, init: CounterSpec{
		kind:        .cpu_cycles
		bit_width:   64
		wrap_policy: .single_wrap
	}}
	mut set := &CounterSet{}
	unsafe {
		*set = open(CounterSetConfig{
			backend:     .custom_provider
			open_policy: .require_all
			specs:       specs
			custom_open: mock_open
			custom_read: mock_read
			user_data:   voidptr(st)
		}) or {
			specs.free()
			free(set)
			errors.destroy_error(err)
			assert false
			return
		}
	}
	unsafe { specs.free() }
	defer {
		set.destroy()
		unsafe { free(set) }
	}

	// (0, 0) -> .unavailable
	st.phase = 0
	st.start_raw = 10
	st.start_enabled_ns = 100
	st.start_running_ns = 100
	s0 := set.read() or {
		errors.destroy_error(err)
		assert false
		return
	}
	st.phase = 1
	st.end_raw = 50
	st.end_enabled_ns = 100
	st.end_running_ns = 100
	e0 := set.read() or {
		errors.destroy_error(err)
		assert false
		return
	}
	d0 := diff(s0, e0) or {
		errors.destroy_error(err)
		assert false
		return
	}
	ent0 := d0.find(.cpu_cycles) or {
		assert false
		return
	}
	assert ent0.availability == .unavailable
	assert !ent0.has_value()
	assert !ent0.is_exact()
	assert ent0.value() == none
	assert ent0.raw() == none

	// (1, 0) -> .unavailable
	st.end_enabled_ns = 101
	st.end_running_ns = 100
	e10 := set.read() or {
		errors.destroy_error(err)
		assert false
		return
	}
	d10 := diff(s0, e10) or {
		errors.destroy_error(err)
		assert false
		return
	}
	ent10 := d10.at(0) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert ent10.availability == .unavailable
	assert !ent10.has_value()

	// (0, 1) -> err_clock_regression (run_d > en_d)
	st.end_enabled_ns = 100
	st.end_running_ns = 101
	e01 := set.read() or {
		errors.destroy_error(err)
		assert false
		return
	}
	if _ := diff(s0, e01) {
		assert false
	} else {
		expect_err_code(err, err_clock_regression)
	}

	// (1, 1) with raw = (1 << 53) + 1 -> exact raw_delta preserved
	big_raw := (u64(1) << 53) + 1
	st.end_raw = 10 + big_raw
	st.end_enabled_ns = 101
	st.end_running_ns = 101
	e11 := set.read() or {
		errors.destroy_error(err)
		assert false
		return
	}
	d11 := diff(s0, e11) or {
		errors.destroy_error(err)
		assert false
		return
	}
	ent11 := d11.at(0) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert ent11.availability == .available
	assert ent11.is_exact()
	assert ent11.raw() or { 0 } == big_raw

	// Near-max_u64 and f64-rounding-to-1.0 multiplexing check: en_d = max_u64, run_d = max_u64 - 1
	st.phase = 0
	st.start_raw = 0
	st.start_enabled_ns = 0
	st.start_running_ns = 0
	s_near := set.read() or {
		errors.destroy_error(err)
		assert false
		return
	}
	st.phase = 1
	st.end_raw = 1000
	st.end_enabled_ns = max_u64
	st.end_running_ns = max_u64 - 1
	e_near := set.read() or {
		errors.destroy_error(err)
		assert false
		return
	}
	d_near := diff(s_near, e_near) or {
		errors.destroy_error(err)
		assert false
		return
	}
	ent_near := d_near.at(0) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert ent_near.availability == .multiplexed
	assert !ent_near.is_exact()
	assert ent_near.has_value()

	// Available -> unavailable endpoint propagation
	st.phase = 1
	st.end_avail = .permission_denied
	e_perm := set.read() or {
		errors.destroy_error(err)
		assert false
		return
	}
	d_perm := diff(s0, e_perm) or {
		errors.destroy_error(err)
		assert false
		return
	}
	ent_perm := d_perm.at(0) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert ent_perm.availability == .permission_denied
	assert !ent_perm.has_value()

	// Enabled/running regression
	st.end_avail = .available
	st.end_enabled_ns = 99
	st.end_running_ns = 99
	e_reg := set.read() or {
		errors.destroy_error(err)
		assert false
		return
	}
	if _ := diff(s0, e_reg) {
		assert false
	} else {
		expect_err_code(err, err_clock_regression)
	}
}

fn test_diff_counter_width_boundaries() {
	if _, _ := diff_counter_width(0, 1, 0, .single_wrap) {
		assert false
	} else {
		expect_err_code(err, err_invalid_counter)
	}
	if _, _ := diff_counter_width(0, 1, 65, .single_wrap) {
		assert false
	} else {
		expect_err_code(err, err_invalid_counter)
	}
	if _, _ := diff_counter_width(0, 1, 8, .unset) {
		assert false
	} else {
		expect_err_code(err, err_invalid_config)
	}
	if _, _ := diff_counter_width(256, 0, 8, .single_wrap) {
		assert false
	} else {
		expect_err_code(err, err_counter_overflow)
	}
	if _, _ := diff_counter_width(10, 9, 64, .reject_backward) {
		assert false
	} else {
		expect_err_code(err, err_counter_overflow)
	}

	d1, w1 := diff_counter_width(max_u64, 0, 64, .single_wrap) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert d1 == 1 && w1

	d2, w2 := diff_counter_width(10, 5, 64, .single_wrap) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert d2 == max_u64 - 4 && w2

	d3, w3 := diff_counter_width(5, 5, 64, .single_wrap) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert d3 == 0 && !w3
}

fn test_alloc_tracker_lifecycle_and_errors() {
	mut zero := AllocTracker{}
	assert !zero.is_valid()
	if _ := zero.record_alloc(1) {
		assert false
	} else {
		expect_err_code(err, err_uninitialized)
	}
	if _ := zero.record_free(1) {
		assert false
	} else {
		expect_err_code(err, err_uninitialized)
	}
	if _ := zero.reset() {
		assert false
	} else {
		expect_err_code(err, err_uninitialized)
	}
	if _ := zero.snapshot() {
		assert false
	} else {
		expect_err_code(err, err_uninitialized)
	}

	mut t1 := new_alloc_tracker() or {
		errors.destroy_error(err)
		assert false
		return
	}
	mut t2 := new_alloc_tracker() or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert t1.is_valid()
	assert t1.tracker_id() != t2.tracker_id()
	assert t1.epoch() == 1

	t1.record_alloc(100) or {
		errors.destroy_error(err)
		assert false
		return
	}
	s_before := t1.snapshot() or {
		errors.destroy_error(err)
		assert false
		return
	}
	// Overflow must be error-atomic
	if _ := t1.record_alloc(max_u64) {
		assert false
	} else {
		expect_err_code(err, err_counter_overflow)
	}
	// Underflow must be error-atomic
	if _ := t1.record_free(101) {
		assert false
	} else {
		expect_err_code(err, err_counter_overflow)
	}
	s_after_err := t1.snapshot() or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert s_before == s_after_err

	// Reset rotates epoch and prevents cross-epoch diff
	t1.reset() or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert t1.epoch() == 2
	s_reset := t1.snapshot() or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert s_reset.live_bytes == 0 && s_reset.peak_live_bytes == 0
	if _ := diff_alloc(s_before, s_reset) {
		assert false
	} else {
		expect_err_code(err, err_snapshot_mismatch)
	}

	// Unavailable alloc snapshot/delta rules
	unavail := unavailable_alloc_snapshot()
	assert unavail.valid && !unavail.available
	d_unavail := diff_alloc(unavail, s_reset) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert d_unavail.valid && !d_unavail.available

	if _ := diff_alloc(AllocSnapshot{}, unavail) {
		assert false
	} else {
		expect_err_code(err, err_snapshot_mismatch)
	}

	// Signed i64 boundaries in diff_alloc
	s_zero := AllocSnapshot{
		available:  true
		tracker_id: 99
		epoch:      1
		valid:      true
	}
	s_max_pos := AllocSnapshot{
		available:       true
		tracker_id:      99
		epoch:           1
		alloc_count:     1
		bytes_allocated: u64(max_i64)
		live_bytes:      u64(max_i64)
		peak_live_bytes: u64(max_i64)
		valid:           true
	}
	d_pos := diff_alloc(s_zero, s_max_pos) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert d_pos.net_live_bytes_delta == max_i64

	s_over_pos := AllocSnapshot{
		available:       true
		tracker_id:      99
		epoch:           1
		alloc_count:     1
		bytes_allocated: u64(max_i64) + 1
		live_bytes:      u64(max_i64) + 1
		peak_live_bytes: u64(max_i64) + 1
		valid:           true
	}
	if _ := diff_alloc(s_zero, s_over_pos) {
		assert false
	} else {
		expect_err_code(err, err_counter_overflow)
	}

	min_mag := u64(1) << 63
	s_min_start := AllocSnapshot{
		available:       true
		tracker_id:      99
		epoch:           1
		alloc_count:     1
		bytes_allocated: min_mag
		live_bytes:      min_mag
		peak_live_bytes: min_mag
		valid:           true
	}
	s_min_end := AllocSnapshot{
		available:       true
		tracker_id:      99
		epoch:           1
		alloc_count:     1
		free_count:      1
		bytes_allocated: min_mag
		bytes_freed:     min_mag
		live_bytes:      0
		peak_live_bytes: min_mag
		valid:           true
	}
	d_neg := diff_alloc(s_min_start, s_min_end) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert d_neg.net_live_bytes_delta == min_i64

	// Cumulative peak_live_bytes regression within the same tracker/epoch fails closed.
	s_peak_hi := AllocSnapshot{
		available:       true
		tracker_id:      99
		epoch:           1
		alloc_count:     2
		free_count:      2
		bytes_allocated: 512
		bytes_freed:     512
		live_bytes:      0
		peak_live_bytes: 512
		valid:           true
	}
	s_peak_lo := AllocSnapshot{
		available:       true
		tracker_id:      99
		epoch:           1
		alloc_count:     2
		free_count:      2
		bytes_allocated: 512
		bytes_freed:     512
		live_bytes:      0
		peak_live_bytes: 256
		valid:           true
	}
	if _ := diff_alloc(s_peak_hi, s_peak_lo) {
		assert false
	} else {
		expect_err_code(err, err_counter_overflow)
	}

	// Impossible endpoint snapshots (live > peak or bytes_allocated - bytes_freed != live) fail closed.
	s_live_gt_peak := AllocSnapshot{
		available:       true
		tracker_id:      99
		epoch:           1
		alloc_count:     1
		bytes_allocated: 8
		live_bytes:      8
		peak_live_bytes: 4
		valid:           true
	}
	if _ := diff_alloc(s_zero, s_live_gt_peak) {
		assert false
	} else {
		expect_err_code(err, err_snapshot_mismatch)
	}
	s_bad_conserv := AllocSnapshot{
		available:       true
		tracker_id:      99
		epoch:           1
		alloc_count:     1
		bytes_allocated: 100
		bytes_freed:     20
		live_bytes:      50
		peak_live_bytes: 100
		valid:           true
	}
	if _ := diff_alloc(s_zero, s_bad_conserv) {
		assert false
	} else {
		expect_err_code(err, err_snapshot_mismatch)
	}
}

fn test_budget_gauge() {
	mut zero_budget := resources.Budget{}
	if _ := snapshot_budget_gauge(&zero_budget, 0, true) {
		assert false
	} else {
		expect_err_code(err, err_invalid_config)
	}
	if _ := snapshot_budget_gauge(&zero_budget, 1, true) {
		assert false
	} else {
		expect_err_code(err, err_closed)
	}

	opts := resources.BudgetOptions{
		limits:            resources.Limits{
			soft: resources.finite_limit(500)
			hard: resources.finite_limit(1000)
		}
		max_active_leases: 4
	}
	mut b := resources.new_budget(opts) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		b.destroy()
	}

	g0 := snapshot_budget_gauge(&b, 42, true) or {
		errors.destroy_error(err)
		assert false
		return
	}
	mut lease := b.acquire(250) or {
		errors.destroy_error(err)
		assert false
		return
	}
	g1 := snapshot_budget_gauge(&b, 42, true) or {
		lease.close()
		errors.destroy_error(err)
		assert false
		return
	}
	d_acq := diff_budget_gauge(g0, g1) or {
		lease.close()
		errors.destroy_error(err)
		assert false
		return
	}
	assert d_acq.start_used == 0 && d_acq.end_used == 250 && d_acq.net_delta == 250

	lease.close()
	g2 := snapshot_budget_gauge(&b, 42, true) or {
		errors.destroy_error(err)
		assert false
		return
	}
	d_rel := diff_budget_gauge(g1, g2) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert d_rel.start_used == 250 && d_rel.end_used == 0 && d_rel.net_delta == -250

	g_other := snapshot_budget_gauge(&b, 43, true) or {
		errors.destroy_error(err)
		assert false
		return
	}
	if _ := diff_budget_gauge(g1, g_other) {
		assert false
	} else {
		expect_err_code(err, err_snapshot_mismatch)
	}

	b.close()
	if _ := snapshot_budget_gauge(&b, 42, true) {
		assert false
	} else {
		expect_err_code(err, err_closed)
	}
}

const tsan_worker_count = 4
const tsan_iters_per_worker = 32

struct ConcurrentAtomicWorkerArg {
mut:
	set_ids     [tsan_iters_per_worker]u64
	tracker_ids [tsan_iters_per_worker]u64
	ok          bool
}

fn concurrent_atomic_counters_worker(arg_ptr voidptr) bool {
	mut arg := unsafe { &ConcurrentAtomicWorkerArg(arg_ptr) }
	mut st := &MockProviderState{
		start_raw:        10
		end_raw:          42
		start_enabled_ns: 100
		end_enabled_ns:   200
		start_running_ns: 100
		end_running_ns:   200
	}
	defer {
		unsafe { free(st) }
	}
	mut specs := []CounterSpec{len: 1, cap: 1, init: CounterSpec{
		kind:        .cpu_cycles
		bit_width:   64
		wrap_policy: .single_wrap
	}}
	defer {
		unsafe { specs.free() }
	}

	for i := 0; i < tsan_iters_per_worker; i++ {
		mut set := open(CounterSetConfig{
			backend:      .custom_provider
			open_policy:  .require_all
			specs:        specs
			custom_open:  mock_open
			custom_read:  mock_read
			custom_close: mock_close
			user_data:    voidptr(st)
		}) or {
			errors.destroy_error(err)
			return false
		}
		arg.set_ids[i] = set.set_id()
		st.phase = 0
		s0 := set.read() or {
			set.close()
			errors.destroy_error(err)
			return false
		}
		st.phase = 1
		s1 := set.read() or {
			set.close()
			errors.destroy_error(err)
			return false
		}
		d := diff(s0, s1) or {
			set.close()
			errors.destroy_error(err)
			return false
		}
		set.close()
		ent := d.at(0) or {
			errors.destroy_error(err)
			return false
		}
		if !ent.is_exact() || (ent.raw() or { 0 }) != 32 {
			return false
		}

		mut tr := new_alloc_tracker() or {
			errors.destroy_error(err)
			return false
		}
		arg.tracker_ids[i] = tr.tracker_id()
		a0 := tr.snapshot() or {
			errors.destroy_error(err)
			return false
		}
		tr.record_alloc(64) or {
			errors.destroy_error(err)
			return false
		}
		tr.record_free(64) or {
			errors.destroy_error(err)
			return false
		}
		a1 := tr.snapshot() or {
			errors.destroy_error(err)
			return false
		}
		ad := diff_alloc(a0, a1) or {
			errors.destroy_error(err)
			return false
		}
		if !ad.available || ad.allocs_delta != 1 || ad.frees_delta != 1
			|| ad.net_live_bytes_delta != 0 {
			return false
		}
	}
	arg.ok = true
	return true
}

fn test_concurrent_atomic_id_counters_tsan() {
	mut args := []ConcurrentAtomicWorkerArg{len: tsan_worker_count, cap: tsan_worker_count}
	defer {
		unsafe { args.free() }
	}
	mut threads := []thread bool{cap: tsan_worker_count}
	for i := 0; i < tsan_worker_count; i++ {
		threads << spawn concurrent_atomic_counters_worker(voidptr(unsafe { &args[i] }))
	}
	mut results := threads.wait()
	defer {
		unsafe {
			threads.free()
			results.free()
		}
	}
	assert results.len == tsan_worker_count
	total := tsan_worker_count * tsan_iters_per_worker
	mut all_set_ids := []u64{len: total, cap: total}
	mut all_tracker_ids := []u64{len: total, cap: total}
	defer {
		unsafe {
			all_set_ids.free()
			all_tracker_ids.free()
		}
	}
	mut idx := 0
	for w := 0; w < tsan_worker_count; w++ {
		assert results[w] && args[w].ok
		for k := 0; k < tsan_iters_per_worker; k++ {
			sid := args[w].set_ids[k]
			tid := args[w].tracker_ids[k]
			assert sid != 0 && tid != 0
			all_set_ids[idx] = sid
			all_tracker_ids[idx] = tid
			idx++
		}
	}
	for i := 0; i < total; i++ {
		for j := i + 1; j < total; j++ {
			assert all_set_ids[i] != all_set_ids[j]
			assert all_tracker_ids[i] != all_tracker_ids[j]
		}
	}
}
