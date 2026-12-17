// Explicit opt-in allocation accounting (without global malloc hooking),
// allocator-scoped telemetry over memory.Allocator, and live reservation
// gauges over base.resources.Budget.
module counters

import base.errors
import base.resources
import memory
import sync.stdatomic

struct AllocTrackerIdCounter {
mut:
	next u64 = 1
}

const alloc_tracker_id_counter = AllocTrackerIdCounter{}

fn next_alloc_tracker_id() !u64 {
	ptr := unsafe { &u64(&alloc_tracker_id_counter.next) }
	for {
		cur := stdatomic.load_u64(ptr)
		if cur == max_u64 {
			return errors.new_literal(err_counter_overflow, .invalid_input, 'alloc tracker id overflow')
		}
		if stdatomic.compare_and_swap_u64(ptr, cur, cur + 1) {
			return cur
		}
	}
	return 0
}

// AllocTracker is a single-owner explicit allocation counter with epoch rotation on reset().
pub struct AllocTracker {
	id u64
mut:
	ep              u64
	alloc_count     u64
	free_count      u64
	bytes_allocated u64
	bytes_freed     u64
	live_bytes      u64
	peak_live_bytes u64
	valid           bool
}

pub struct AllocSnapshot {
pub:
	available       bool
	tracker_id      u64
	epoch           u64
	alloc_count     u64
	free_count      u64
	bytes_allocated u64
	bytes_freed     u64
	live_bytes      u64
	peak_live_bytes u64
	valid           bool
}

pub struct AllocDelta {
pub:
	available                bool
	allocs_delta             u64
	frees_delta              u64
	bytes_allocated_delta    u64
	bytes_freed_delta        u64
	net_live_bytes_delta     i64
	end_live_bytes           u64
	lifetime_peak_live_bytes u64
	valid                    bool
}

pub struct BudgetGaugeSnapshot {
pub:
	scope_id      u64
	used_amount   u64
	unit_is_bytes bool
	valid         bool
}

pub struct BudgetGaugeDelta {
pub:
	scope_id      u64
	start_used    u64
	end_used      u64
	net_delta     i64
	unit_is_bytes bool
	valid         bool
}

// new_alloc_tracker creates a valid AllocTracker with a unique tracker_id and epoch 1.
pub fn new_alloc_tracker() !AllocTracker {
	id := next_alloc_tracker_id()!
	return AllocTracker{
		id:    id
		ep:    1
		valid: true
	}
}

// is_valid reports whether t is initialized.
pub fn (t AllocTracker) is_valid() bool {
	return t.valid && t.id != 0 && t.ep != 0
}

// tracker_id returns the unique tracker identifier.
pub fn (t AllocTracker) tracker_id() u64 {
	return t.id
}

// epoch returns the current epoch (incremented on each reset()).
pub fn (t AllocTracker) epoch() u64 {
	return t.ep
}

// record_alloc records an allocation of bytes (error-atomic on u64 overflow).
pub fn (mut t AllocTracker) record_alloc(bytes u64) ! {
	if !t.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized alloc tracker')
	}
	if t.alloc_count == max_u64 {
		return errors.new_literal(err_counter_overflow, .invalid_input, 'alloc count overflow')
	}
	if bytes > max_u64 - t.bytes_allocated {
		return errors.new_literal(err_counter_overflow, .invalid_input, 'bytes allocated overflow')
	}
	if bytes > max_u64 - t.live_bytes {
		return errors.new_literal(err_counter_overflow, .invalid_input, 'live bytes overflow')
	}
	t.alloc_count++
	t.bytes_allocated += bytes
	t.live_bytes += bytes
	if t.live_bytes > t.peak_live_bytes {
		t.peak_live_bytes = t.live_bytes
	}
}

// record_free records a deallocation of bytes (error-atomic on underflow or overflow).
pub fn (mut t AllocTracker) record_free(bytes u64) ! {
	if !t.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized alloc tracker')
	}
	if t.free_count == max_u64 {
		return errors.new_literal(err_counter_overflow, .invalid_input, 'free count overflow')
	}
	if bytes > t.live_bytes {
		return errors.new_literal(err_counter_overflow, .invalid_input, 'free bytes exceed live bytes')
	}
	if bytes > max_u64 - t.bytes_freed {
		return errors.new_literal(err_counter_overflow, .invalid_input, 'bytes freed overflow')
	}
	t.free_count++
	t.bytes_freed += bytes
	t.live_bytes -= bytes
}

// reset zeroes all allocation counters and rotates the tracker epoch.
pub fn (mut t AllocTracker) reset() ! {
	if !t.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized alloc tracker')
	}
	if t.ep == max_u64 {
		return errors.new_literal(err_counter_overflow, .invalid_input, 'alloc tracker epoch overflow')
	}
	t.ep++
	t.alloc_count = 0
	t.free_count = 0
	t.bytes_allocated = 0
	t.bytes_freed = 0
	t.live_bytes = 0
	t.peak_live_bytes = 0
}

// snapshot captures the current AllocTracker state as an immutable AllocSnapshot.
pub fn (t AllocTracker) snapshot() !AllocSnapshot {
	if !t.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized alloc tracker')
	}
	return AllocSnapshot{
		available:       true
		tracker_id:      t.id
		epoch:           t.ep
		alloc_count:     t.alloc_count
		free_count:      t.free_count
		bytes_allocated: t.bytes_allocated
		bytes_freed:     t.bytes_freed
		live_bytes:      t.live_bytes
		peak_live_bytes: t.peak_live_bytes
		valid:           true
	}
}

// unavailable_alloc_snapshot returns a valid AllocSnapshot marked unavailable.
pub fn unavailable_alloc_snapshot() AllocSnapshot {
	return AllocSnapshot{
		available: false
		valid:     true
	}
}

// unavailable_alloc_delta returns a valid AllocDelta marked unavailable.
pub fn unavailable_alloc_delta() AllocDelta {
	return AllocDelta{
		available: false
		valid:     true
	}
}

fn checked_signed_u64_delta(start u64, end u64) !i64 {
	if end >= start {
		d := end - start
		if d > u64(max_i64) {
			return errors.new_literal(err_counter_overflow, .invalid_input, 'signed delta overflow')
		}
		return i64(d)
	}
	d := start - end
	min_mag := u64(1) << 63
	if d > min_mag {
		return errors.new_literal(err_counter_overflow, .invalid_input, 'signed delta underflow')
	}
	if d == min_mag {
		return min_i64
	}
	return -i64(d)
}

fn alloc_snapshot_consistent(s AllocSnapshot) bool {
	return s.bytes_allocated >= s.bytes_freed
		&& (s.bytes_allocated - s.bytes_freed) == s.live_bytes
		&& s.peak_live_bytes >= s.live_bytes
}

// diff_alloc computes an AllocDelta from start and end AllocSnapshots.
pub fn diff_alloc(start AllocSnapshot, end AllocSnapshot) !AllocDelta {
	if !start.valid || !end.valid {
		return errors.new_literal(err_snapshot_mismatch, .conflict, 'invalid alloc snapshot')
	}
	if !start.available || !end.available {
		return unavailable_alloc_delta()
	}
	if start.tracker_id == 0 || start.epoch == 0 || start.tracker_id != end.tracker_id
		|| start.epoch != end.epoch {
		return errors.new_literal(err_snapshot_mismatch, .conflict, 'alloc snapshot tracker or epoch mismatch')
	}
	if !alloc_snapshot_consistent(start) || !alloc_snapshot_consistent(end) {
		return errors.new_literal(err_snapshot_mismatch, .conflict, 'inconsistent alloc snapshot state')
	}
	if end.alloc_count < start.alloc_count || end.free_count < start.free_count
		|| end.bytes_allocated < start.bytes_allocated || end.bytes_freed < start.bytes_freed
		|| end.peak_live_bytes < start.peak_live_bytes {
		return errors.new_literal(err_counter_overflow, .invalid_input, 'alloc snapshot cumulative counter regression')
	}
	net := checked_signed_u64_delta(start.live_bytes, end.live_bytes)!
	return AllocDelta{
		available:                true
		allocs_delta:             end.alloc_count - start.alloc_count
		frees_delta:              end.free_count - start.free_count
		bytes_allocated_delta:    end.bytes_allocated - start.bytes_allocated
		bytes_freed_delta:        end.bytes_freed - start.bytes_freed
		net_live_bytes_delta:     net
		end_live_bytes:           end.live_bytes
		lifetime_peak_live_bytes: end.peak_live_bytes
		valid:                    true
	}
}

// snapshot_budget_gauge reads the current live reservation of budget without fabricating alloc/free counts.
pub fn snapshot_budget_gauge(budget &resources.Budget, scope_id u64, unit_is_bytes bool) !BudgetGaugeSnapshot {
	if scope_id == 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'budget gauge scope_id must be non-zero')
	}
	if budget == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized budget')
	}
	if budget.is_closed() {
		return errors.new_literal(err_closed, .closed, 'budget is closed or uninitialized')
	}
	return BudgetGaugeSnapshot{
		scope_id:      scope_id
		used_amount:   budget.used()
		unit_is_bytes: unit_is_bytes
		valid:         true
	}
}

// diff_budget_gauge computes the checked signed live reservation delta between two BudgetGaugeSnapshots.
pub fn diff_budget_gauge(start BudgetGaugeSnapshot, end BudgetGaugeSnapshot) !BudgetGaugeDelta {
	if !start.valid || !end.valid || start.scope_id == 0 || end.scope_id == 0 {
		return errors.new_literal(err_snapshot_mismatch, .conflict, 'invalid budget gauge snapshot')
	}
	if start.scope_id != end.scope_id || start.unit_is_bytes != end.unit_is_bytes {
		return errors.new_literal(err_snapshot_mismatch, .conflict, 'budget gauge snapshot scope or unit mismatch')
	}
	net := checked_signed_u64_delta(start.used_amount, end.used_amount)!
	return BudgetGaugeDelta{
		scope_id:      start.scope_id
		start_used:    start.used_amount
		end_used:      end.used_amount
		net_delta:     net
		unit_is_bytes: start.unit_is_bytes
		valid:         true
	}
}

// AllocatorTelemetrySnapshot captures a single-lock atomic telemetry snapshot from a
// memory.Allocator. Distinct from manual AllocSnapshot and live-only BudgetGaugeSnapshot.
// Coverage is strictly allocator-scoped: it tracks only allocations issued through that
// memory.Allocator and does not observe direct memory.Buffer[T], memory.AlignedBuffer[T],
// or vcalloc allocations.
pub struct AllocatorTelemetrySnapshot {
	valid bool
pub:
	availability                  CounterAvailability
	allocator_id                  u64
	epoch                         u64
	live_bytes                    u64
	reserved_bytes                u64
	live_allocations              u64
	total_allocations             u64
	total_frees                   u64
	total_payload_bytes_allocated u64
	total_payload_bytes_freed     u64
	total_backing_bytes_allocated u64
	total_backing_bytes_freed     u64
	peak_live_bytes               u64
	counters_overflowed           bool
}

// AllocatorTelemetryDelta captures checked deltas between two AllocatorTelemetrySnapshots
// from the same memory.Allocator and epoch. Coverage is strictly allocator-scoped (does not
// observe direct memory.Buffer[T], memory.AlignedBuffer[T], or vcalloc allocations).
// When cumulative counters saturated (counters_overflowed), availability is .unavailable
// rather than fabricating truncated or zero deltas.
pub struct AllocatorTelemetryDelta {
	valid bool
pub:
	availability                  CounterAvailability
	allocator_id                  u64
	epoch                         u64
	allocs_delta                  u64
	frees_delta                   u64
	payload_bytes_allocated_delta u64
	payload_bytes_freed_delta     u64
	backing_bytes_allocated_delta u64
	backing_bytes_freed_delta     u64
	net_live_bytes_delta          i64
	net_reserved_bytes_delta      i64
	net_live_allocations_delta    i64
	end_live_bytes                u64
	end_reserved_bytes            u64
	end_live_allocations          u64
	lifetime_peak_live_bytes      u64
	counters_overflowed           bool
}

// is_valid reports whether s was constructed from a valid memory.Allocator snapshot.
pub fn (s AllocatorTelemetrySnapshot) is_valid() bool {
	return s.valid && s.allocator_id != 0 && s.epoch != 0 && s.availability != .unset
}

// is_valid reports whether d was constructed by diff_allocator.
pub fn (d AllocatorTelemetryDelta) is_valid() bool {
	return d.valid && d.allocator_id != 0 && d.epoch != 0 && d.availability != .unset
}

// allocator_snapshot_from_stats constructs a validated AllocatorTelemetrySnapshot from an
// atomic memory.AllocatorStats value. Rejects uninitialized (allocator_id == 0 || epoch == 0)
// and closed allocators; maps counters_overflowed == true to availability == .unavailable.
pub fn allocator_snapshot_from_stats(st memory.AllocatorStats) !AllocatorTelemetrySnapshot {
	if st.allocator_id == 0 || st.epoch == 0 {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized allocator')
	}
	if st.closed {
		return errors.new_literal(err_closed, .closed, 'allocator is closed')
	}
	avail := if st.counters_overflowed {
		CounterAvailability.unavailable
	} else {
		CounterAvailability.available
	}
	return AllocatorTelemetrySnapshot{
		valid:                         true
		availability:                  avail
		allocator_id:                  st.allocator_id
		epoch:                         st.epoch
		live_bytes:                    st.live_bytes
		reserved_bytes:                st.reserved_bytes
		live_allocations:              st.live_allocations
		total_allocations:             st.total_allocations
		total_frees:                   st.total_frees
		total_payload_bytes_allocated: st.total_payload_bytes_allocated
		total_payload_bytes_freed:     st.total_payload_bytes_freed
		total_backing_bytes_allocated: st.total_backing_bytes_allocated
		total_backing_bytes_freed:     st.total_backing_bytes_freed
		peak_live_bytes:               st.peak_live_bytes
		counters_overflowed:           st.counters_overflowed
	}
}

// snapshot_allocator captures an atomic telemetry snapshot from a using a.stats().
// Coverage is allocator-scoped (does not observe direct memory.Buffer[T] or vcalloc calls).
// Rejects nil/uninitialized (err_uninitialized) and closed (err_closed) allocators.
pub fn snapshot_allocator(a &memory.Allocator) !AllocatorTelemetrySnapshot {
	if a == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized allocator')
	}
	return allocator_snapshot_from_stats(a.stats())
}

// diff_allocator computes checked deltas between two AllocatorTelemetrySnapshots from the
// same memory.Allocator and epoch. Coverage is allocator-scoped (does not observe direct
// memory.Buffer[T] or vcalloc calls). Rejects invalid/mismatched snapshots (err_snapshot_mismatch),
// cumulative counter regressions (err_counter_overflow), and i64 live-gauge overflows
// (err_counter_overflow). If counters_overflowed is set on either endpoint, returns a valid
// delta with availability == .unavailable and counters_overflowed == true (missing != 0).
pub fn diff_allocator(start AllocatorTelemetrySnapshot, end AllocatorTelemetrySnapshot) !AllocatorTelemetryDelta {
	if !start.is_valid() || !end.is_valid() {
		return errors.new_literal(err_snapshot_mismatch, .conflict, 'invalid allocator telemetry snapshot')
	}
	if start.allocator_id != end.allocator_id || start.epoch != end.epoch {
		return errors.new_literal(err_snapshot_mismatch, .conflict, 'allocator telemetry snapshot id or epoch mismatch')
	}
	if end.total_allocations < start.total_allocations || end.total_frees < start.total_frees
		|| end.total_payload_bytes_allocated < start.total_payload_bytes_allocated
		|| end.total_payload_bytes_freed < start.total_payload_bytes_freed
		|| end.total_backing_bytes_allocated < start.total_backing_bytes_allocated
		|| end.total_backing_bytes_freed < start.total_backing_bytes_freed
		|| end.peak_live_bytes < start.peak_live_bytes {
		return errors.new_literal(err_counter_overflow, .invalid_input, 'allocator telemetry cumulative counter regression')
	}
	overflowed := start.counters_overflowed || end.counters_overflowed
	if overflowed || start.availability != .available || end.availability != .available {
		avail := if overflowed {
			CounterAvailability.unavailable
		} else {
			combine_memory_unavailability(start.availability, end.availability)
		}
		return AllocatorTelemetryDelta{
			valid:               true
			availability:        avail
			allocator_id:        start.allocator_id
			epoch:               start.epoch
			counters_overflowed: overflowed
		}
	}
	net_live := checked_signed_u64_delta(start.live_bytes, end.live_bytes)!
	net_reserved := checked_signed_u64_delta(start.reserved_bytes, end.reserved_bytes)!
	net_live_allocs := checked_signed_u64_delta(start.live_allocations, end.live_allocations)!
	return AllocatorTelemetryDelta{
		valid:                         true
		availability:                  .available
		allocator_id:                  start.allocator_id
		epoch:                         start.epoch
		allocs_delta:                  end.total_allocations - start.total_allocations
		frees_delta:                   end.total_frees - start.total_frees
		payload_bytes_allocated_delta: end.total_payload_bytes_allocated - start.total_payload_bytes_allocated
		payload_bytes_freed_delta:     end.total_payload_bytes_freed - start.total_payload_bytes_freed
		backing_bytes_allocated_delta: end.total_backing_bytes_allocated - start.total_backing_bytes_allocated
		backing_bytes_freed_delta:     end.total_backing_bytes_freed - start.total_backing_bytes_freed
		net_live_bytes_delta:          net_live
		net_reserved_bytes_delta:      net_reserved
		net_live_allocations_delta:    net_live_allocs
		end_live_bytes:                end.live_bytes
		end_reserved_bytes:            end.reserved_bytes
		end_live_allocations:          end.live_allocations
		lifetime_peak_live_bytes:      end.peak_live_bytes
		counters_overflowed:           false
	}
}
