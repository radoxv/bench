module counters

import base.errors
import check
import memory

fn expect_alloc_tel_err(err IError, expected_code int) {
	code := errors.code_of(err)
	errors.destroy_error(err)
	assert code == expected_code
}

struct FailingBackingState {
mut:
	fail_next bool
	allocs    int
	frees     int
}

fn mock_backing_alloc(ud voidptr, size u64) voidptr {
	mut st := unsafe { &FailingBackingState(ud) }
	if st.fail_next {
		return unsafe { nil }
	}
	st.allocs++
	return voidptr(unsafe { vcalloc(int(size)) })
}

fn mock_backing_free(ud voidptr, ptr voidptr) {
	mut st := unsafe { &FailingBackingState(ud) }
	st.frees++
	unsafe { free(ptr) }
}

fn test_snapshot_and_diff_allocator_lifecycle() {
	// Nil and uninitialized allocators fail closed with err_uninitialized.
	if _ := snapshot_allocator(unsafe { nil }) {
		assert false
	} else {
		expect_alloc_tel_err(err, err_uninitialized)
	}
	uninit := memory.Allocator{}
	if _ := snapshot_allocator(&uninit) {
		assert false
	} else {
		expect_alloc_tel_err(err, err_uninitialized)
	}

	mut a := memory.new_heap_allocator(memory.AllocatorConfig{
		max_bytes:       8192
		max_alignment:   64
		max_allocations: 8
	}) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		a.destroy()
	}

	s0 := snapshot_allocator(&a) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert s0.is_valid()
	assert s0.availability == .available
	assert s0.allocator_id != 0
	assert s0.epoch == 1
	assert s0.total_allocations == 0 && s0.total_frees == 0

	mut b1 := a.alloc(128, 32) or {
		errors.destroy_error(err)
		assert false
		return
	}
	mut b2 := a.alloc(256, 64) or {
		b1.close()
		errors.destroy_error(err)
		assert false
		return
	}
	s1 := snapshot_allocator(&a) or {
		b1.close()
		b2.close()
		errors.destroy_error(err)
		assert false
		return
	}
	d01 := diff_allocator(s0, s1) or {
		b1.close()
		b2.close()
		errors.destroy_error(err)
		assert false
		return
	}
	assert d01.is_valid() && d01.availability == .available
	assert d01.allocs_delta == 2 && d01.frees_delta == 0
	assert d01.payload_bytes_allocated_delta == 384 && d01.payload_bytes_freed_delta == 0
	assert d01.backing_bytes_allocated_delta == (128 + 31) + (256 + 63)
	assert d01.backing_bytes_freed_delta == 0
	assert d01.net_live_bytes_delta == 384
	assert d01.net_reserved_bytes_delta == i64((128 + 31) + (256 + 63))
	assert d01.net_live_allocations_delta == 2
	assert d01.end_live_bytes == 384
	assert d01.lifetime_peak_live_bytes == 384
	assert !d01.counters_overflowed

	a.release(mut b1) or {
		b1.close()
		b2.close()
		errors.destroy_error(err)
		assert false
		return
	}
	s2 := snapshot_allocator(&a) or {
		b2.close()
		errors.destroy_error(err)
		assert false
		return
	}
	d12 := diff_allocator(s1, s2) or {
		b2.close()
		errors.destroy_error(err)
		assert false
		return
	}
	assert d12.is_valid() && d12.availability == .available
	assert d12.allocs_delta == 0 && d12.frees_delta == 1
	assert d12.payload_bytes_freed_delta == 128
	assert d12.backing_bytes_freed_delta == 128 + 31
	assert d12.net_live_bytes_delta == -128
	assert d12.net_reserved_bytes_delta == -i64(128 + 31)
	assert d12.net_live_allocations_delta == -1
	assert d12.end_live_bytes == 256
	assert d12.lifetime_peak_live_bytes == 384

	b2.close()
	a.close()
	if _ := snapshot_allocator(&a) {
		assert false
	} else {
		expect_alloc_tel_err(err, err_closed)
	}
}

fn test_allocator_rollback_leaves_telemetry_delta_zero() {
	mut backing := &FailingBackingState{}
	defer {
		unsafe { free(backing) }
	}
	mut a := memory.new_custom_allocator(memory.AllocatorConfig{
		max_bytes:       512
		max_alignment:   64
		max_allocations: 2
	}, memory.AllocatorVTable{
		alloc_fn:  mock_backing_alloc
		free_fn:   mock_backing_free
		user_data: voidptr(backing)
	}) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		a.destroy()
	}

	mut live := a.alloc(100, 16) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		live.close()
	}

	before := snapshot_allocator(&a) or {
		errors.destroy_error(err)
		assert false
		return
	}

	// 1. Backing allocator failure (nil return) triggers rollback_alloc_slot.
	backing.fail_next = true
	if mut blk := a.alloc(64, 16) {
		blk.close()
		assert false
	} else {
		errors.destroy_error(err)
	}
	backing.fail_next = false

	// 2. Limit exceeded (max_bytes) fails atomically before slot commit.
	if mut blk := a.alloc(4096, 16) {
		blk.close()
		assert false
	} else {
		errors.destroy_error(err)
	}

	// 3. Invalid alignment fails before lock/mutation.
	if mut blk := a.alloc(32, 3) {
		blk.close()
		assert false
	} else {
		errors.destroy_error(err)
	}

	after := snapshot_allocator(&a) or {
		errors.destroy_error(err)
		assert false
		return
	}
	d := diff_allocator(before, after) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert d.is_valid() && d.availability == .available
	assert d.allocs_delta == 0 && d.frees_delta == 0
	assert d.payload_bytes_allocated_delta == 0 && d.payload_bytes_freed_delta == 0
	assert d.backing_bytes_allocated_delta == 0 && d.backing_bytes_freed_delta == 0
	assert d.net_live_bytes_delta == 0 && d.net_reserved_bytes_delta == 0
	assert d.net_live_allocations_delta == 0
	assert d.end_live_bytes == 100
	assert d.lifetime_peak_live_bytes == 100
}

fn test_diff_allocator_overflow_mismatch_and_regression() {
	// Zero-value snapshots fail closed.
	zero := AllocatorTelemetrySnapshot{}
	assert !zero.is_valid()
	ok_start := allocator_snapshot_from_stats(memory.AllocatorStats{
		allocator_id:                  42
		epoch:                         1
		live_bytes:                    100
		reserved_bytes:                115
		live_allocations:              1
		total_allocations:             10
		total_frees:                   9
		total_payload_bytes_allocated: 1000
		total_payload_bytes_freed:     900
		total_backing_bytes_allocated: 1150
		total_backing_bytes_freed:     1035
		peak_live_bytes:               400
	}) or {
		errors.destroy_error(err)
		assert false
		return
	}
	if _ := diff_allocator(zero, ok_start) {
		assert false
	} else {
		expect_alloc_tel_err(err, err_snapshot_mismatch)
	}
	if _ := diff_allocator(ok_start, zero) {
		assert false
	} else {
		expect_alloc_tel_err(err, err_snapshot_mismatch)
	}

	// Different allocator_id or epoch rejected.
	other_id := allocator_snapshot_from_stats(memory.AllocatorStats{
		allocator_id: 43
		epoch:        1
	}) or {
		errors.destroy_error(err)
		assert false
		return
	}
	if _ := diff_allocator(ok_start, other_id) {
		assert false
	} else {
		expect_alloc_tel_err(err, err_snapshot_mismatch)
	}
	other_epoch := allocator_snapshot_from_stats(memory.AllocatorStats{
		allocator_id: 42
		epoch:        2
	}) or {
		errors.destroy_error(err)
		assert false
		return
	}
	if _ := diff_allocator(ok_start, other_epoch) {
		assert false
	} else {
		expect_alloc_tel_err(err, err_snapshot_mismatch)
	}

	// counters_overflowed == true marks delta .unavailable (never fabricates truncated values).
	ov_end := allocator_snapshot_from_stats(memory.AllocatorStats{
		allocator_id:                  42
		epoch:                         1
		live_bytes:                    200
		reserved_bytes:                230
		live_allocations:              2
		total_allocations:             max_u64
		total_frees:                   9
		total_payload_bytes_allocated: max_u64
		total_payload_bytes_freed:     900
		total_backing_bytes_allocated: max_u64
		total_backing_bytes_freed:     1035
		peak_live_bytes:               400
		counters_overflowed:           true
	}) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert ov_end.is_valid()
	assert ov_end.availability == .unavailable
	assert ov_end.counters_overflowed

	d_ov := diff_allocator(ok_start, ov_end) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert d_ov.is_valid()
	assert d_ov.availability == .unavailable
	assert d_ov.counters_overflowed
	assert d_ov.allocs_delta == 0

	// Swapped (ov_end, ok_start) regresses cumulative counters -> rejected with err_counter_overflow.
	if _ := diff_allocator(ov_end, ok_start) {
		assert false
	} else {
		expect_alloc_tel_err(err, err_counter_overflow)
	}

	// Individual cumulative counter regressions rejected.
	regressions := [
		memory.AllocatorStats{
			allocator_id:                  42
			epoch:                         1
			total_allocations:             9
			total_frees:                   9
			total_payload_bytes_allocated: 1000
			total_payload_bytes_freed:     900
			total_backing_bytes_allocated: 1150
			total_backing_bytes_freed:     1035
			peak_live_bytes:               400
		},
		memory.AllocatorStats{
			allocator_id:                  42
			epoch:                         1
			total_allocations:             10
			total_frees:                   8
			total_payload_bytes_allocated: 1000
			total_payload_bytes_freed:     900
			total_backing_bytes_allocated: 1150
			total_backing_bytes_freed:     1035
			peak_live_bytes:               400
		},
		memory.AllocatorStats{
			allocator_id:                  42
			epoch:                         1
			total_allocations:             10
			total_frees:                   9
			total_payload_bytes_allocated: 999
			total_payload_bytes_freed:     900
			total_backing_bytes_allocated: 1150
			total_backing_bytes_freed:     1035
			peak_live_bytes:               400
		},
		memory.AllocatorStats{
			allocator_id:                  42
			epoch:                         1
			total_allocations:             10
			total_frees:                   9
			total_payload_bytes_allocated: 1000
			total_payload_bytes_freed:     899
			total_backing_bytes_allocated: 1150
			total_backing_bytes_freed:     1035
			peak_live_bytes:               400
		},
		memory.AllocatorStats{
			allocator_id:                  42
			epoch:                         1
			total_allocations:             10
			total_frees:                   9
			total_payload_bytes_allocated: 1000
			total_payload_bytes_freed:     900
			total_backing_bytes_allocated: 1149
			total_backing_bytes_freed:     1035
			peak_live_bytes:               400
		},
		memory.AllocatorStats{
			allocator_id:                  42
			epoch:                         1
			total_allocations:             10
			total_frees:                   9
			total_payload_bytes_allocated: 1000
			total_payload_bytes_freed:     900
			total_backing_bytes_allocated: 1150
			total_backing_bytes_freed:     1034
			peak_live_bytes:               400
		},
		memory.AllocatorStats{
			allocator_id:                  42
			epoch:                         1
			total_allocations:             10
			total_frees:                   9
			total_payload_bytes_allocated: 1000
			total_payload_bytes_freed:     900
			total_backing_bytes_allocated: 1150
			total_backing_bytes_freed:     1035
			peak_live_bytes:               399
		},
	]!
	for reg in regressions {
		bad_end := allocator_snapshot_from_stats(reg) or {
			errors.destroy_error(err)
			assert false
			return
		}
		if _ := diff_allocator(ok_start, bad_end) {
			assert false
		} else {
			expect_alloc_tel_err(err, err_counter_overflow)
		}
	}

	// Signed i64 overflow in live_bytes delta rejected.
	huge_end := allocator_snapshot_from_stats(memory.AllocatorStats{
		allocator_id:                  42
		epoch:                         1
		live_bytes:                    u64(max_i64) + 200
		reserved_bytes:                115
		live_allocations:              1
		total_allocations:             11
		total_frees:                   9
		total_payload_bytes_allocated: max_u64
		total_payload_bytes_freed:     900
		total_backing_bytes_allocated: 1150
		total_backing_bytes_freed:     1035
		peak_live_bytes:               u64(max_i64) + 200
	}) or {
		errors.destroy_error(err)
		assert false
		return
	}
	if _ := diff_allocator(ok_start, huge_end) {
		assert false
	} else {
		expect_alloc_tel_err(err, err_counter_overflow)
	}
}

fn test_law_allocator_telemetry_conservation_oracle() {
	seed := check.new_seed(0x0ddc0ffeebadf00d, 0x13579bdf2468ace0, .xoshiro256ss_v1) or {
		errors.destroy_error(err)
		assert false
		return
	}
	mut rng := seed.rng() or {
		errors.destroy_error(err)
		assert false
		return
	}

	mut a := memory.new_heap_allocator(memory.AllocatorConfig{
		max_bytes:       65536
		max_alignment:   64
		max_allocations: 16
	}) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		a.destroy()
	}

	mut slots := [16]memory.Allocation{}
	mut slot_sizes := [16]u64{}
	mut slot_backing := [16]u64{}
	mut slot_active := [16]bool{}
	mut oracle_allocs := u64(0)
	mut oracle_frees := u64(0)
	mut oracle_payload_alloc := u64(0)
	mut oracle_payload_free := u64(0)
	mut oracle_backing_alloc := u64(0)
	mut oracle_backing_free := u64(0)
	mut oracle_live := u64(0)
	mut oracle_peak := u64(0)

	s0 := snapshot_allocator(&a) or {
		errors.destroy_error(err)
		assert false
		return
	}

	aligns := [u64(1), 8, 16, 32, 64]!
	for _ in 0 .. 120 {
		idx := int(rng.next_u64_bounded(16) or {
			errors.destroy_error(err)
			assert false
			return
		})
		if slot_active[idx] {
			a.release(mut slots[idx]) or {
				errors.destroy_error(err)
				assert false
				return
			}
			oracle_frees++
			oracle_payload_free += slot_sizes[idx]
			oracle_backing_free += slot_backing[idx]
			oracle_live -= slot_sizes[idx]
			slot_active[idx] = false
		} else {
			sz := (rng.next_u64_bounded(512) or {
				errors.destroy_error(err)
				assert false
				return
			}) + 1
			al_idx := int(rng.next_u64_bounded(5) or {
				errors.destroy_error(err)
				assert false
				return
			})
			al := aligns[al_idx]
			blk := a.alloc(sz, al) or {
				errors.destroy_error(err)
				assert false
				return
			}
			slots[idx] = blk
			slot_sizes[idx] = sz
			slot_backing[idx] = sz + al - 1
			slot_active[idx] = true
			oracle_allocs++
			oracle_payload_alloc += sz
			oracle_backing_alloc += sz + al - 1
			oracle_live += sz
			if oracle_live > oracle_peak {
				oracle_peak = oracle_live
			}
		}
	}

	s1 := snapshot_allocator(&a) or {
		errors.destroy_error(err)
		assert false
		return
	}
	d := diff_allocator(s0, s1) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert d.is_valid() && d.availability == .available
	assert d.allocs_delta == oracle_allocs
	assert d.frees_delta == oracle_frees
	assert d.payload_bytes_allocated_delta == oracle_payload_alloc
	assert d.payload_bytes_freed_delta == oracle_payload_free
	assert d.backing_bytes_allocated_delta == oracle_backing_alloc
	assert d.backing_bytes_freed_delta == oracle_backing_free
	assert d.net_live_bytes_delta == i64(oracle_live)
	assert d.end_live_bytes == oracle_live
	assert d.lifetime_peak_live_bytes == oracle_peak

	for i := 0; i < 16; i++ {
		if slot_active[i] {
			slots[i].close()
			slot_active[i] = false
		}
	}
}
