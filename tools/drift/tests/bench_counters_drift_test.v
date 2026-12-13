module main

import base.errors
import base.resources
import bench.counters
import drift_v
import memory
import strconv
import x.json2

struct MockCounterState {
mut:
	read_calls  int
	close_calls int
	raw_val     u64
	en_ns       u64
	run_ns      u64
	mode        int
}

fn mock_counter_open(kind counters.CounterKind, ud voidptr) counters.CounterAvailability {
	st := unsafe { &MockCounterState(ud) }
	if st.mode == 1 {
		return if kind == .cpu_cycles {
			counters.CounterAvailability.available
		} else {
			counters.CounterAvailability.permission_denied
		}
	}
	if st.mode == 2 {
		return if kind == .cpu_cycles {
			counters.CounterAvailability.available
		} else {
			counters.CounterAvailability.unsupported
		}
	}
	return .available
}

fn mock_counter_read(_ counters.CounterKind, ud voidptr) counters.CounterReadRaw {
	mut st := unsafe { &MockCounterState(ud) }
	st.read_calls++
	if st.mode == 3 {
		if st.read_calls == 1 {
			return counters.CounterReadRaw{
				raw_value:       0
				time_enabled_ns: 0
				time_running_ns: 0
				availability:    .available
			}
		}
		return counters.CounterReadRaw{
			raw_value:       st.raw_val
			time_enabled_ns: st.en_ns
			time_running_ns: st.run_ns
			availability:    .multiplexed
		}
	}
	if st.mode == 4 {
		if st.read_calls == 1 {
			return counters.CounterReadRaw{
				raw_value:       100
				time_enabled_ns: 1000
				time_running_ns: 1000
				availability:    .available
			}
		}
		return counters.CounterReadRaw{
			raw_value:       200
			time_enabled_ns: 1000 + st.en_ns
			time_running_ns: 1000
			availability:    .available
		}
	}
	return counters.CounterReadRaw{
		raw_value:       0
		time_enabled_ns: 0
		time_running_ns: 0
		availability:    .available
	}
}

fn mock_counter_close(_ counters.CounterKind, ud voidptr) {
	mut st := unsafe { &MockCounterState(ud) }
	st.close_calls++
}

struct MockProcStatusReader {
	data      string
	max_chunk int
mut:
	offset int
	calls  int
}

fn mock_proc_status_read(mut dst []u8, ud voidptr) int {
	mut st := unsafe { &MockProcStatusReader(ud) }
	st.calls++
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

struct MockBackingAllocState {
mut:
	fail_next bool
}

fn mock_backing_alloc(ud voidptr, size u64) voidptr {
	st := unsafe { &MockBackingAllocState(ud) }
	if st.fail_next {
		return unsafe { nil }
	}
	return voidptr(unsafe { vcalloc(int(size)) })
}

fn mock_backing_free(_ voidptr, ptr voidptr) {
	unsafe { free(ptr) }
}

fn run_counters_case(mut ctx drift_v.DriftContext, case_id string) ! {
	op := ctx.when_str(case_id, 'operation')!
	mut ok := true
	mut err_code := ''
	mut category := ''
	mut status := ''
	mut int_out := i64(0)
	mut int_sec := i64(0)
	mut float_out := 0.0
	mut float_sec := 0.0
	mut bool_out := false
	mut bool_sec := false
	mut text_out := ''
	mut hex_out := ''
	mut observed_writes := []string{}

	match op {
		'diff_width_wrap32' {
			start := u64(ctx.when_int(case_id, 'int_input')!)
			end := u64(ctx.when_int(case_id, 'int_arg')!)
			width := u8(ctx.when_int(case_id, 'int_limit')!)
			delta, wrapped := counters.diff_counter_width(start, end, width, .single_wrap)!
			hex_out = '${delta:016x}'
			bool_out = wrapped
		}
		'diff_width_wrap64' {
			raw := ctx.when_str(case_id, 'text_arg')!
			start := strconv.parse_uint(raw, 16, 64)!
			end := u64(ctx.when_int(case_id, 'int_arg')!)
			delta, wrapped := counters.diff_counter_width(start, end, 64, .single_wrap)!
			hex_out = '${delta:016x}'
			bool_out = wrapped
		}
		'diff_width_backward' {
			start := u64(ctx.when_int(case_id, 'int_input')!)
			end := u64(ctx.when_int(case_id, 'int_arg')!)
			width := u8(ctx.when_int(case_id, 'int_limit')!)
			if _, _ := counters.diff_counter_width(start, end, width, .reject_backward) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'diff_multiplexed' {
			raw_val := u64(ctx.when_int(case_id, 'int_input')!)
			en_ns := u64(ctx.when_int(case_id, 'int_arg')!)
			run_ns := u64(ctx.when_int(case_id, 'int_limit')!)
			mut st := &MockCounterState{
				raw_val: raw_val
				en_ns:   en_ns
				run_ns:  run_ns
				mode:    3
			}
			defer {
				unsafe { free(st) }
			}
			specs := [
				counters.CounterSpec{
					kind:        .cpu_cycles
					bit_width:   64
					wrap_policy: .single_wrap
				},
			]
			defer {
				unsafe { specs.free() }
			}
			mut cs := counters.open(counters.CounterSetConfig{
				backend:      .custom_provider
				open_policy:  .require_all
				specs:        specs
				custom_open:  mock_counter_open
				custom_read:  mock_counter_read
				custom_close: mock_counter_close
				user_data:    voidptr(st)
			})!
			defer {
				cs.destroy()
			}
			s0 := cs.read()!
			s1 := cs.read()!
			d := counters.diff(s0, s1)!
			e := d.at(0)!
			status = e.availability.str()
			int_out = i64(e.raw_delta)
			float_out = e.scaled_delta
			float_sec = e.coverage_ratio
			observed_writes = ['state']
		}
		'diff_zero_running' {
			en_delta := u64(ctx.when_int(case_id, 'int_input')!)
			mut st := &MockCounterState{
				en_ns: en_delta
				mode:  4
			}
			defer {
				unsafe { free(st) }
			}
			specs := [
				counters.CounterSpec{
					kind:        .cpu_cycles
					bit_width:   64
					wrap_policy: .single_wrap
				},
			]
			defer {
				unsafe { specs.free() }
			}
			mut cs := counters.open(counters.CounterSetConfig{
				backend:      .custom_provider
				open_policy:  .require_all
				specs:        specs
				custom_open:  mock_counter_open
				custom_read:  mock_counter_read
				custom_close: mock_counter_close
				user_data:    voidptr(st)
			})!
			defer {
				cs.destroy()
			}
			s0 := cs.read()!
			s1 := cs.read()!
			d := counters.diff(s0, s1)!
			e := d.at(0)!
			status = e.availability.str()
			bool_out = e.has_value()
			bool_sec = e.value() != none
			observed_writes = ['state']
		}
		'diff_zero_both' {
			mut st := &MockCounterState{
				mode: 0
			}
			defer {
				unsafe { free(st) }
			}
			specs := [
				counters.CounterSpec{
					kind:        .cpu_cycles
					bit_width:   64
					wrap_policy: .single_wrap
				},
			]
			defer {
				unsafe { specs.free() }
			}
			mut cs := counters.open(counters.CounterSetConfig{
				backend:      .custom_provider
				open_policy:  .require_all
				specs:        specs
				custom_open:  mock_counter_open
				custom_read:  mock_counter_read
				custom_close: mock_counter_close
				user_data:    voidptr(st)
			})!
			defer {
				cs.destroy()
			}
			s0 := cs.read()!
			s1 := cs.read()!
			d := counters.diff(s0, s1)!
			e := d.at(0)!
			status = e.availability.str()
			bool_out = e.has_value()
			bool_sec = e.value() != none
			observed_writes = ['state']
		}
		'open_require_all_rollback' {
			mut st := &MockCounterState{
				mode: 1
			}
			defer {
				unsafe { free(st) }
			}
			specs := [
				counters.CounterSpec{
					kind:        .cpu_cycles
					bit_width:   64
					wrap_policy: .single_wrap
				},
				counters.CounterSpec{
					kind:        .instructions
					bit_width:   64
					wrap_policy: .single_wrap
				},
			]
			defer {
				unsafe { specs.free() }
			}
			if mut cs := counters.open(counters.CounterSetConfig{
				backend:      .custom_provider
				open_policy:  .require_all
				specs:        specs
				custom_open:  mock_counter_open
				custom_read:  mock_counter_read
				custom_close: mock_counter_close
				user_data:    voidptr(st)
			})
			{
				cs.destroy()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			int_out = i64(st.close_calls)
			observed_writes = ['state']
		}
		'open_best_effort_unsupported' {
			mut st := &MockCounterState{
				mode: 2
			}
			defer {
				unsafe { free(st) }
			}
			specs := [
				counters.CounterSpec{
					kind:        .cpu_cycles
					bit_width:   64
					wrap_policy: .single_wrap
				},
				counters.CounterSpec{
					kind:        .cache_misses
					bit_width:   64
					wrap_policy: .single_wrap
				},
			]
			defer {
				unsafe { specs.free() }
			}
			mut cs := counters.open(counters.CounterSetConfig{
				backend:      .custom_provider
				open_policy:  .best_effort_explicit
				specs:        specs
				custom_open:  mock_counter_open
				custom_read:  mock_counter_read
				custom_close: mock_counter_close
				user_data:    voidptr(st)
			})!
			defer {
				cs.destroy()
			}
			status = cs.availability(.cache_misses).str()
			s0 := cs.read()!
			s1 := cs.read()!
			d := counters.diff(s0, s1)!
			e1 := d.at(1)!
			bool_out = e1.has_value()
			int_out = i64(if cs.availability(.cpu_cycles) == .available { 1 } else { 0 })
			observed_writes = ['state']
		}
		'read_closed_set' {
			mut st := &MockCounterState{
				mode: 0
			}
			defer {
				unsafe { free(st) }
			}
			specs := [
				counters.CounterSpec{
					kind:        .cpu_cycles
					bit_width:   64
					wrap_policy: .single_wrap
				},
			]
			defer {
				unsafe { specs.free() }
			}
			mut cs := counters.open(counters.CounterSetConfig{
				backend:      .custom_provider
				open_policy:  .require_all
				specs:        specs
				custom_open:  mock_counter_open
				custom_read:  mock_counter_read
				custom_close: mock_counter_close
				user_data:    voidptr(st)
			})!
			cs.close()
			if _ := cs.read() {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			observed_writes = ['state']
		}
		'diff_set_mismatch' {
			mut st := &MockCounterState{
				mode: 0
			}
			defer {
				unsafe { free(st) }
			}
			specs := [
				counters.CounterSpec{
					kind:        .cpu_cycles
					bit_width:   64
					wrap_policy: .single_wrap
				},
			]
			defer {
				unsafe { specs.free() }
			}
			mut cs1 := counters.open(counters.CounterSetConfig{
				backend:      .custom_provider
				open_policy:  .require_all
				specs:        specs
				custom_open:  mock_counter_open
				custom_read:  mock_counter_read
				custom_close: mock_counter_close
				user_data:    voidptr(st)
			})!
			defer {
				cs1.destroy()
			}
			mut cs2 := counters.open(counters.CounterSetConfig{
				backend:      .custom_provider
				open_policy:  .require_all
				specs:        specs
				custom_open:  mock_counter_open
				custom_read:  mock_counter_read
				custom_close: mock_counter_close
				user_data:    voidptr(st)
			})!
			defer {
				cs2.destroy()
			}
			s1 := cs1.read()!
			s2 := cs2.read()!
			if _ := counters.diff(s1, s2) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			observed_writes = ['state']
		}
		'alloc_underflow_atomic' {
			alloc_b := u64(ctx.when_int(case_id, 'int_input')!)
			free1 := u64(ctx.when_int(case_id, 'int_arg')!)
			free2 := u64(ctx.when_int(case_id, 'int_limit')!)
			mut tr := counters.new_alloc_tracker()!
			tr.record_alloc(alloc_b)!
			tr.record_free(free1)!
			if _ := tr.record_free(free2) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			snap := tr.snapshot()!
			int_out = i64(snap.live_bytes)
			int_sec = i64(snap.bytes_allocated)
			tr.reset()!
			snap_after := tr.snapshot()!
			if snap_after.epoch == snap.epoch {
				return error('reset() did not rotate epoch')
			}
			if _ := counters.diff_alloc(snap, snap_after) {
				return error('expected err_snapshot_mismatch after reset()')
			} else {
				if errors.code_of(err) != counters.err_snapshot_mismatch {
					code := errors.code_of(err)
					errors.destroy_error(err)
					return error('unexpected error code after reset(): ${code}')
				}
				errors.destroy_error(err)
			}
			observed_writes = ['state']
		}
		'budget_gauge_delta' {
			hard_lim := u64(ctx.when_int(case_id, 'int_input')!)
			acq_total := u64(ctx.when_int(case_id, 'int_arg')!)
			acq_rel := u64(ctx.when_int(case_id, 'int_limit')!)
			mut b := resources.new_budget(resources.BudgetOptions{
				limits:            resources.Limits{
					soft: resources.finite_limit(hard_lim)
					hard: resources.finite_limit(hard_lim)
				}
				max_active_leases: 4
			})!
			defer {
				b.close()
			}
			mut l1 := b.acquire(acq_total - acq_rel)!
			mut l2 := b.acquire(acq_rel)!
			g1 := counters.snapshot_budget_gauge(&b, 1, true)!
			l2.close()
			g2 := counters.snapshot_budget_gauge(&b, 1, true)!
			d := counters.diff_budget_gauge(g1, g2)!
			l1.close()
			int_out = i64(d.end_used)
			int_sec = d.net_delta
			bool_out = d.unit_is_bytes
			observed_writes = ['state']
		}
		'rss_parse_valid_partial' {
			raw := ctx.when_str(case_id, 'text_arg')!
			snap := counters.parse_linux_proc_status(raw)!
			status = snap.peak_rss_avail.str()
			int_out = i64(snap.rss_bytes)
			int_sec = i64(snap.virtual_bytes)
			bool_out = snap.is_valid() && snap.backend == .linux_proc_status
				&& snap.rss_avail == .available && snap.virtual_avail == .available
			bool_sec = snap.peak_rss_bytes == 0
		}
		'rss_parse_duplicate' {
			raw := ctx.when_str(case_id, 'text_arg')!
			if _ := counters.parse_linux_proc_status(raw) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'rss_parse_malformed' {
			raw := ctx.when_str(case_id, 'text_arg')!
			if _ := counters.parse_linux_proc_status(raw) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'rss_parse_overflow' {
			raw := ctx.when_str(case_id, 'text_arg')!
			if _ := counters.parse_linux_proc_status(raw) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'rss_bounded_m_vs_m_plus_1' {
			raw := ctx.when_str(case_id, 'text_arg')!
			chunk := int(ctx.when_int(case_id, 'int_arg')!)
			m := raw.len
			mut r_exact := &MockProcStatusReader{
				data:      raw
				max_chunk: chunk
			}
			defer {
				unsafe { free(r_exact) }
			}
			s_exact := counters.read_proc_status_bounded(mock_proc_status_read, voidptr(r_exact),
				m)
			mut r_trunc := &MockProcStatusReader{
				data:      raw
				max_chunk: chunk
			}
			defer {
				unsafe { free(r_trunc) }
			}
			s_trunc := counters.read_proc_status_bounded(mock_proc_status_read, voidptr(r_trunc),
				m - 1)
			status = s_trunc.rss_avail.str()
			int_out = i64(s_exact.rss_bytes)
			int_sec = i64(s_trunc.rss_bytes)
			bool_out = s_exact.is_valid() && s_exact.rss_avail == .available
				&& s_exact.peak_rss_avail == .available && s_exact.virtual_avail == .available
				&& s_exact.peak_rss_bytes == u64(200) * 1024
				&& s_exact.virtual_bytes == u64(300) * 1024 && r_exact.calls > 1
			bool_sec = s_trunc.rss_avail == .available || s_trunc.peak_rss_avail == .available
				|| s_trunc.virtual_avail == .available || !s_trunc.is_valid()
			observed_writes = ['state']
		}
		'rss_diff_min_i64_and_unavailable' {
			raw0 := ctx.when_str(case_id, 'text_arg')!
			raw1 := ctx.when_str(case_id, 'text_secondary')!
			s0 := counters.parse_linux_proc_status(raw0)!
			s1 := counters.parse_linux_proc_status(raw1)!
			d := counters.diff_process_memory(s0, s1)!
			status = d.peak_rss_avail.str()
			text_out = '${d.rss_delta}'
			hex_out = '${u64(d.rss_delta):016x}'
			int_sec = d.virtual_delta
			bool_out = d.is_valid() && d.rss_avail == .available && d.rss_delta == min_i64
				&& d.virtual_avail == .available && d.end_virtual_bytes == u64(600) * 1024
			bool_sec = d.peak_rss_avail == .available
		}
		'rss_diff_overflow' {
			raw0 := ctx.when_str(case_id, 'text_arg')!
			raw1 := ctx.when_str(case_id, 'text_secondary')!
			s0 := counters.parse_linux_proc_status(raw0)!
			s1 := counters.parse_linux_proc_status(raw1)!
			if _ := counters.diff_process_memory(s0, s1) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'rss_diff_invalid_snapshot' {
			s0 := counters.ProcessMemorySnapshot{}
			s1 := counters.parse_linux_proc_status('VmRSS:\t10 kB\n')!
			if _ := counters.diff_process_memory(s0, s1) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'allocator_telemetry_lifecycle' {
			sz1 := u64(ctx.when_int(case_id, 'int_input')!)
			sz2 := u64(ctx.when_int(case_id, 'int_arg')!)
			mut a := memory.new_heap_allocator(memory.AllocatorConfig{
				max_bytes:       8192
				max_alignment:   64
				max_allocations: 8
			})!
			defer {
				a.destroy()
			}
			s0 := counters.snapshot_allocator(&a)!
			mut b1 := a.alloc(sz1, 32)!
			mut b2 := a.alloc(sz2, 64) or {
				b1.close()
				return err
			}
			defer {
				b2.close()
			}
			s1 := counters.snapshot_allocator(&a) or {
				b1.close()
				return err
			}
			d01 := counters.diff_allocator(s0, s1) or {
				b1.close()
				return err
			}
			a.release(mut b1) or {
				b1.close()
				return err
			}
			s2 := counters.snapshot_allocator(&a)!
			d12 := counters.diff_allocator(s1, s2)!
			status = d01.availability.str()
			int_out = i64(d01.payload_bytes_allocated_delta)
			int_sec = d12.net_live_bytes_delta
			bool_out = d01.is_valid() && d12.is_valid() && d01.allocs_delta == 2
				&& d01.backing_bytes_allocated_delta == (sz1 + 31) + (sz2 + 63)
				&& d12.frees_delta == 1 && d12.backing_bytes_freed_delta == sz1 + 31
				&& d12.end_live_bytes == sz2 && d12.lifetime_peak_live_bytes == sz1 + sz2
			bool_sec = d01.counters_overflowed || d12.counters_overflowed
			observed_writes = ['state']
		}
		'allocator_telemetry_rollback_zero_delta' {
			live_sz := u64(ctx.when_int(case_id, 'int_input')!)
			fail_sz := u64(ctx.when_int(case_id, 'int_arg')!)
			max_b := u64(ctx.when_int(case_id, 'int_limit')!)
			mut backing := &MockBackingAllocState{}
			defer {
				unsafe { free(backing) }
			}
			mut a := memory.new_custom_allocator(memory.AllocatorConfig{
				max_bytes:       max_b
				max_alignment:   64
				max_allocations: 2
			}, memory.AllocatorVTable{
				alloc_fn:  mock_backing_alloc
				free_fn:   mock_backing_free
				user_data: voidptr(backing)
			})!
			defer {
				a.destroy()
			}
			mut live := a.alloc(live_sz, 16)!
			defer {
				live.close()
			}
			before := counters.snapshot_allocator(&a)!
			backing.fail_next = true
			if mut blk := a.alloc(fail_sz, 16) {
				blk.close()
				return error('expected backing allocation failure')
			} else {
				errors.destroy_error(err)
			}
			backing.fail_next = false
			if mut blk := a.alloc(max_b * 8, 16) {
				blk.close()
				return error('expected max_bytes failure')
			} else {
				errors.destroy_error(err)
			}
			if mut blk := a.alloc(32, 3) {
				blk.close()
				return error('expected invalid alignment failure')
			} else {
				errors.destroy_error(err)
			}
			after := counters.snapshot_allocator(&a)!
			d := counters.diff_allocator(before, after)!
			status = d.availability.str()
			int_out = i64(d.allocs_delta + d.frees_delta + d.payload_bytes_allocated_delta +
				d.backing_bytes_allocated_delta)
			int_sec = i64(d.end_live_bytes)
			bool_out = d.is_valid() && d.allocs_delta == 0 && d.frees_delta == 0
				&& d.payload_bytes_freed_delta == 0 && d.backing_bytes_freed_delta == 0
				&& d.net_live_bytes_delta == 0 && d.net_reserved_bytes_delta == 0
				&& d.net_live_allocations_delta == 0 && d.lifetime_peak_live_bytes == live_sz
			bool_sec = d.counters_overflowed
			observed_writes = ['state']
		}
		'allocator_telemetry_overflow_propagates' {
			alloc_id := u64(ctx.when_int(case_id, 'int_input')!)
			start_allocs := u64(ctx.when_int(case_id, 'int_arg')!)
			s0 := counters.allocator_snapshot_from_stats(memory.AllocatorStats{
				allocator_id:                  alloc_id
				epoch:                         1
				live_bytes:                    100
				reserved_bytes:                115
				live_allocations:              1
				total_allocations:             start_allocs
				total_frees:                   start_allocs - 1
				total_payload_bytes_allocated: 1000
				total_payload_bytes_freed:     900
				total_backing_bytes_allocated: 1150
				total_backing_bytes_freed:     1035
				peak_live_bytes:               400
			})!
			s1 := counters.allocator_snapshot_from_stats(memory.AllocatorStats{
				allocator_id:                  alloc_id
				epoch:                         1
				live_bytes:                    200
				reserved_bytes:                230
				live_allocations:              2
				total_allocations:             max_u64
				total_frees:                   start_allocs - 1
				total_payload_bytes_allocated: max_u64
				total_payload_bytes_freed:     900
				total_backing_bytes_allocated: max_u64
				total_backing_bytes_freed:     1035
				peak_live_bytes:               400
				counters_overflowed:           true
			})!
			d := counters.diff_allocator(s0, s1)!
			status = d.availability.str()
			int_out = i64(d.allocs_delta)
			bool_out = s1.is_valid() && s1.availability == .unavailable && s1.counters_overflowed
				&& d.is_valid() && d.counters_overflowed
			bool_sec = d.availability == .available
		}
		'allocator_snapshot_closed' {
			mut a := memory.new_heap_allocator(memory.AllocatorConfig{
				max_bytes:       1024
				max_alignment:   64
				max_allocations: 4
			})!
			defer {
				a.destroy()
			}
			a.close()
			if _ := counters.snapshot_allocator(&a) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			observed_writes = ['state']
		}
		'allocator_diff_regression' {
			start_allocs := u64(ctx.when_int(case_id, 'int_input')!)
			end_allocs := u64(ctx.when_int(case_id, 'int_arg')!)
			s0 := counters.allocator_snapshot_from_stats(memory.AllocatorStats{
				allocator_id:      42
				epoch:             1
				total_allocations: start_allocs
			})!
			s1 := counters.allocator_snapshot_from_stats(memory.AllocatorStats{
				allocator_id:      42
				epoch:             1
				total_allocations: end_allocs
			})!
			if _ := counters.diff_allocator(s0, s1) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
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
	obs_map['int_secondary'] = json2.Any(int_sec)
	obs_map['float_output'] = json2.Any(float_out)
	obs_map['float_secondary'] = json2.Any(float_sec)
	obs_map['bool_output'] = json2.Any(bool_out)
	obs_map['bool_secondary'] = json2.Any(bool_sec)
	obs_map['text_output'] = json2.Any(text_out)
	obs_map['hex_output'] = json2.Any(hex_out)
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
			if hex_out != '' {
				hex_out.free()
			}
		}
	}
	ctx.check_projection(case_id, obs)!
	if !ctx.in_mutation {
		payload := json2.decode[json2.Any](obs)!
		ctx.record_observation_with_writes(case_id, payload, observed_writes)
	}
}

fn test_bench_counters_contract() ! {
	cases := [
		'diff-counter-width-32bit-single-wrap',
		'diff-counter-width-64bit-single-wrap',
		'diff-counter-reject-backward-fails-closed',
		'diff-multiplexed-scales-and-tracks-coverage',
		'diff-zero-running-time-marks-unavailable-not-zero',
		'diff-zero-enabled-and-running-marks-unavailable',
		'open-require-all-rolls-back-on-permission-denied',
		'open-best-effort-preserves-unsupported-honestly',
		'closed-counter-set-read-fails-closed',
		'diff-mismatched-set-ids-rejected',
		'alloc-tracker-underflow-atomic-and-reset-rotates-epoch',
		'budget-gauge-live-delta-without-fabricating-allocs',
		'proc-status-parse-valid-and-missing-unavailable',
		'proc-status-parse-duplicate-field-fails-closed',
		'proc-status-parse-malformed-unit-fails-closed',
		'proc-status-parse-kib-overflow-fails-closed',
		'proc-status-bounded-read-exact-m-succeeds-m-plus-1-unavailable',
		'diff-process-memory-min-i64-and-unavailable-preserved',
		'diff-process-memory-signed-overflow-fails-closed',
		'diff-process-memory-invalid-snapshot-rejected',
		'allocator-telemetry-snapshot-and-diff-tracks-alloc-and-release',
		'allocator-telemetry-error-rollback-leaves-counters-unchanged',
		'allocator-telemetry-counters-overflowed-marks-unavailable',
		'allocator-telemetry-closed-snapshot-fails-closed',
		'allocator-telemetry-regression-fails-closed',
	]
	outcome := drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'bench-counters'
		test:     'tools.drift.tests.bench_counters_drift_test#test_bench_counters_contract'
		cases:    cases
	}, fn (mut ctx drift_v.DriftContext) ! {
		for cid in ctx.cases {
			run_counters_case(mut ctx, cid)!
		}
	})!
	assert outcome == 'passed'
}
