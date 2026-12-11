// Module counters provides bounded hardware/OS performance counter sets,
// deterministic custom providers, width-aware wraparound arithmetic, and
// multiplex-aware delta computation with zero heap allocations.
module counters

import base.errors
import sync.stdatomic

#include "@DIR/counters_perf.h"

fn C.bench_perf_open(kind_id u32, out_fd &i32) i32
fn C.bench_perf_read(fd i32, out_value &u64, out_enabled_ns &u64, out_running_ns &u64) i32
fn C.bench_perf_close(fd i32)

pub const max_counters_per_set = 16

// Local stable error codes for module counters (50100..50199).
pub const err_invalid_config = 50101
pub const err_uninitialized = 50102
pub const err_closed = 50103
pub const err_invalid_counter = 50104
pub const err_duplicate_counter = 50105
pub const err_limit_exceeded = 50106
pub const err_counter_unsupported = 50107
pub const err_permission_denied = 50108
pub const err_counter_unavailable = 50109
pub const err_counter_overflow = 50110
pub const err_snapshot_mismatch = 50111
pub const err_clock_regression = 50112

const perf_status_ok = i32(0)
const perf_status_permission_denied = i32(1)
const perf_status_unsupported = i32(2)

struct CounterSetIdCounter {
mut:
	next u64 = 1
}

const counter_set_id_counter = CounterSetIdCounter{}

fn next_counter_set_id() !u64 {
	ptr := unsafe { &u64(&counter_set_id_counter.next) }
	for {
		cur := stdatomic.load_u64(ptr)
		if cur == max_u64 {
			return errors.new_literal(err_counter_overflow, .invalid_input, 'counter set id overflow')
		}
		if stdatomic.compare_and_swap_u64(ptr, cur, cur + 1) {
			return cur
		}
	}
	return 0
}

pub enum CounterKind {
	unset
	cpu_cycles
	instructions
	cache_references
	cache_misses
	branch_instructions
	branch_misses
	task_clock_ns
	page_faults
	context_switches
}

pub enum CounterAvailability {
	unset
	available
	multiplexed
	permission_denied
	unsupported
	unavailable
}

pub enum OpenPolicy {
	unset
	require_all
	best_effort_explicit
}

pub enum WrapPolicy {
	unset
	reject_backward
	single_wrap
}

pub enum BackendKind {
	unset
	os_perf
	custom_provider
}

pub struct CounterSpec {
pub:
	kind        CounterKind
	bit_width   u8 // 1..64
	wrap_policy WrapPolicy
}

pub struct CounterReadRaw {
pub:
	raw_value       u64
	time_enabled_ns u64
	time_running_ns u64
	availability    CounterAvailability
}

pub type CustomOpenFn = fn (kind CounterKind, user_data voidptr) CounterAvailability

pub type CustomReadFn = fn (kind CounterKind, user_data voidptr) CounterReadRaw

pub type CustomCloseFn = fn (kind CounterKind, user_data voidptr)

pub struct CounterSetConfig {
pub:
	backend      BackendKind
	open_policy  OpenPolicy
	specs        []CounterSpec
	custom_open  CustomOpenFn  = unsafe { nil }
	custom_read  CustomReadFn  = unsafe { nil }
	custom_close CustomCloseFn = unsafe { nil }
	user_data    voidptr
}

struct CounterSlot {
mut:
	spec         CounterSpec
	fd           i32 = -1
	availability CounterAvailability
	opened       bool
}

// CounterSet is a single-owner handle managing up to 16 counter slots.
// Call close() or destroy() idempotently under -gc none.
pub struct CounterSet {
	id           u64
	backend      BackendKind
	open_policy  OpenPolicy
	count        int
	custom_read  CustomReadFn  = unsafe { nil }
	custom_close CustomCloseFn = unsafe { nil }
	user_data    voidptr
mut:
	slots  []CounterSlot
	closed bool
	valid  bool
}

pub struct CounterEntry {
pub:
	kind            CounterKind
	bit_width       u8
	wrap_policy     WrapPolicy
	availability    CounterAvailability
	raw_value       u64
	time_enabled_ns u64
	time_running_ns u64
}

pub struct CounterSnapshot {
	id      u64
	count   int
	entries [max_counters_per_set]CounterEntry
	valid   bool
}

pub struct CounterDeltaEntry {
pub:
	kind                  CounterKind
	availability          CounterAvailability
	raw_delta             u64
	scaled_delta          f64
	time_enabled_delta_ns u64
	time_running_delta_ns u64
	coverage_ratio        f64
	wrapped               bool
}

pub struct CounterDelta {
	count   int
	entries [max_counters_per_set]CounterDeltaEntry
	valid   bool
}

fn perf_kind_id(kind CounterKind) u32 {
	return match kind {
		.cpu_cycles { u32(1) }
		.instructions { u32(2) }
		.cache_references { u32(3) }
		.cache_misses { u32(4) }
		.branch_instructions { u32(5) }
		.branch_misses { u32(6) }
		.task_clock_ns { u32(7) }
		.page_faults { u32(8) }
		.context_switches { u32(9) }
		.unset { u32(0) }
	}
}

fn map_perf_status(status i32) CounterAvailability {
	return match status {
		perf_status_ok { .available }
		perf_status_permission_denied { .permission_denied }
		perf_status_unsupported { .unsupported }
		else { .unavailable }
	}
}

fn open_failure_error(avail CounterAvailability) IError {
	return match avail {
		.permission_denied {
			errors.new_literal(err_permission_denied, .unavailable, 'counter permission denied')
		}
		.unsupported {
			errors.new_literal(err_counter_unsupported, .unsupported, 'counter unsupported')
		}
		else {
			errors.new_literal(err_counter_unavailable, .unavailable, 'counter unavailable')
		}
	}
}

fn is_measurable_availability(avail CounterAvailability) bool {
	return avail == .available || avail == .multiplexed
}

fn normalize_non_measurable(avail CounterAvailability) CounterAvailability {
	return match avail {
		.permission_denied { .permission_denied }
		.unsupported { .unsupported }
		else { .unavailable }
	}
}

fn worst_unavailable(a CounterAvailability, b CounterAvailability) CounterAvailability {
	if a == .permission_denied || b == .permission_denied {
		return .permission_denied
	}
	if a == .unsupported || b == .unsupported {
		return .unsupported
	}
	return .unavailable
}

// open validates cfg and opens all configured counters according to cfg.open_policy.
pub fn open(cfg CounterSetConfig) !CounterSet {
	if cfg.backend == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'unset counter backend')
	}
	if cfg.open_policy == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'unset counter open policy')
	}
	if cfg.specs.len == 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'empty counter specs')
	}
	if cfg.specs.len > max_counters_per_set {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'too many counter specs')
	}
	if cfg.backend == .os_perf {
		if cfg.custom_open != unsafe { nil } || cfg.custom_read != unsafe { nil }
			|| cfg.custom_close != unsafe { nil } {
			return errors.new_literal(err_invalid_config, .invalid_input, 'os_perf backend forbids custom callbacks')
		}
	} else {
		if cfg.custom_open == unsafe { nil } || cfg.custom_read == unsafe { nil } {
			return errors.new_literal(err_invalid_config, .invalid_input, 'custom_provider requires custom_open and custom_read')
		}
	}

	for i in 0 .. cfg.specs.len {
		spec := cfg.specs[i]
		if spec.kind == .unset {
			return errors.new_literal(err_invalid_counter, .invalid_input, 'unset counter kind')
		}
		if spec.bit_width == 0 || spec.bit_width > 64 {
			return errors.new_literal(err_invalid_counter, .invalid_input, 'invalid counter bit width')
		}
		if spec.wrap_policy == .unset {
			return errors.new_literal(err_invalid_counter, .invalid_input, 'unset wrap policy')
		}
		if cfg.backend == .os_perf && spec.bit_width != 64 {
			return errors.new_literal(err_invalid_counter, .invalid_input, 'os_perf requires 64-bit counter width')
		}
		for j in 0 .. i {
			if cfg.specs[j].kind == spec.kind {
				return errors.new_literal(err_duplicate_counter, .conflict, 'duplicate counter kind')
			}
		}
	}

	id := next_counter_set_id()!
	mut slots := []CounterSlot{len: cfg.specs.len, cap: cfg.specs.len}
	mut ok := false
	defer {
		if !ok {
			if slots.len > 0 || slots.cap > 0 {
				unsafe { slots.free() }
			}
		}
	}
	mut set := CounterSet{
		id:           id
		backend:      cfg.backend
		open_policy:  cfg.open_policy
		count:        cfg.specs.len
		custom_read:  cfg.custom_read
		custom_close: cfg.custom_close
		user_data:    cfg.user_data
		slots:        slots
		closed:       false
		valid:        true
	}

	for i in 0 .. cfg.specs.len {
		spec := cfg.specs[i]
		set.slots[i].spec = spec
		set.slots[i].fd = -1
		if cfg.backend == .os_perf {
			mut fd := i32(-1)
			st := C.bench_perf_open(perf_kind_id(spec.kind), &fd)
			avail := map_perf_status(st)
			set.slots[i].availability = avail
			if avail == .available && fd >= 0 {
				set.slots[i].fd = fd
				set.slots[i].opened = true
			} else {
				if fd >= 0 {
					C.bench_perf_close(fd)
				}
				set.slots[i].opened = false
			}
		} else {
			avail := cfg.custom_open(spec.kind, cfg.user_data)
			if is_measurable_availability(avail) {
				set.slots[i].availability = avail
				set.slots[i].opened = true
			} else {
				set.slots[i].availability = normalize_non_measurable(avail)
				set.slots[i].opened = false
			}
		}

		if !set.slots[i].opened && cfg.open_policy == .require_all {
			fail_avail := set.slots[i].availability
			for j := i - 1; j >= 0; j-- {
				if cfg.backend == .os_perf {
					if set.slots[j].fd >= 0 {
						C.bench_perf_close(set.slots[j].fd)
						set.slots[j].fd = -1
					}
				} else if set.slots[j].opened && cfg.custom_close != unsafe { nil } {
					cfg.custom_close(set.slots[j].spec.kind, cfg.user_data)
				}
				set.slots[j].opened = false
			}
			return open_failure_error(fail_avail)
		}
	}

	ok = true
	return set
}

// is_valid reports whether c is initialized and not closed.
pub fn (c &CounterSet) is_valid() bool {
	return c.valid && !c.closed && c.id != 0 && c.count > 0 && c.count <= max_counters_per_set
}

// is_closed reports whether c is uninitialized or closed.
pub fn (c &CounterSet) is_closed() bool {
	return !c.valid || c.closed
}

// len returns the number of configured counter slots in c (0 when uninitialized).
pub fn (c &CounterSet) len() int {
	if !c.valid {
		return 0
	}
	return c.count
}

// set_id returns the unique non-zero identifier for c.
pub fn (c &CounterSet) set_id() u64 {
	return c.id
}

// availability returns the open-time availability of kind in c, or .unset if absent/closed.
pub fn (c &CounterSet) availability(kind CounterKind) CounterAvailability {
	if !c.is_valid() || kind == .unset {
		return .unset
	}
	for i in 0 .. c.count {
		if c.slots[i].spec.kind == kind {
			return c.slots[i].availability
		}
	}
	return .unset
}

// read captures a point-in-time CounterSnapshot across all configured slots.
pub fn (mut c CounterSet) read() !CounterSnapshot {
	if !c.valid || c.id == 0 || c.count <= 0 || c.count > max_counters_per_set {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized counter set')
	}
	if c.closed {
		return errors.new_literal(err_closed, .closed, 'counter set is closed')
	}

	mut entries := [max_counters_per_set]CounterEntry{}
	for i in 0 .. c.count {
		slot := c.slots[i]
		if !slot.opened {
			entries[i] = CounterEntry{
				kind:         slot.spec.kind
				bit_width:    slot.spec.bit_width
				wrap_policy:  slot.spec.wrap_policy
				availability: slot.availability
			}
			continue
		}

		if c.backend == .os_perf {
			mut raw_val := u64(0)
			mut en_ns := u64(0)
			mut run_ns := u64(0)
			st := C.bench_perf_read(slot.fd, &raw_val, &en_ns, &run_ns)
			if st == perf_status_ok {
				avail := if run_ns > 0 && run_ns < en_ns {
					CounterAvailability.multiplexed
				} else {
					CounterAvailability.available
				}
				entries[i] = CounterEntry{
					kind:            slot.spec.kind
					bit_width:       slot.spec.bit_width
					wrap_policy:     slot.spec.wrap_policy
					availability:    avail
					raw_value:       raw_val
					time_enabled_ns: en_ns
					time_running_ns: run_ns
				}
			} else {
				entries[i] = CounterEntry{
					kind:         slot.spec.kind
					bit_width:    slot.spec.bit_width
					wrap_policy:  slot.spec.wrap_policy
					availability: map_perf_status(st)
				}
			}
		} else {
			raw := c.custom_read(slot.spec.kind, c.user_data)
			avail := if is_measurable_availability(raw.availability) {
				raw.availability
			} else {
				normalize_non_measurable(raw.availability)
			}
			entries[i] = CounterEntry{
				kind:            slot.spec.kind
				bit_width:       slot.spec.bit_width
				wrap_policy:     slot.spec.wrap_policy
				availability:    avail
				raw_value:       raw.raw_value
				time_enabled_ns: raw.time_enabled_ns
				time_running_ns: raw.time_running_ns
			}
		}
	}

	return CounterSnapshot{
		id:      c.id
		count:   c.count
		entries: entries
		valid:   true
	}
}

// close releases all open OS descriptors, custom handles, and slot storage idempotently.
pub fn (mut c CounterSet) close() {
	if !c.valid || c.closed {
		c.closed = true
		if c.slots.len > 0 || c.slots.cap > 0 {
			unsafe { c.slots.free() }
			c.slots = []CounterSlot{}
		}
		return
	}
	limit := if c.count < c.slots.len { c.count } else { c.slots.len }
	for i in 0 .. limit {
		if c.backend == .os_perf {
			if c.slots[i].fd >= 0 {
				C.bench_perf_close(c.slots[i].fd)
				c.slots[i].fd = -1
			}
		} else if c.slots[i].opened && c.custom_close != unsafe { nil } {
			c.custom_close(c.slots[i].spec.kind, c.user_data)
		}
		c.slots[i].opened = false
	}
	if c.slots.len > 0 || c.slots.cap > 0 {
		unsafe { c.slots.free() }
		c.slots = []CounterSlot{}
	}
	c.closed = true
}

// destroy closes the CounterSet idempotently (alias for close under -gc none).
pub fn (mut c CounterSet) destroy() {
	c.close()
}

// is_valid reports whether s is a valid CounterSnapshot.
pub fn (s CounterSnapshot) is_valid() bool {
	return s.valid && s.id != 0 && s.count > 0 && s.count <= max_counters_per_set
}

// len returns the number of entries in s (0 when invalid).
pub fn (s CounterSnapshot) len() int {
	if !s.is_valid() {
		return 0
	}
	return s.count
}

// set_id returns the owning CounterSet identifier.
pub fn (s CounterSnapshot) set_id() u64 {
	return s.id
}

// at returns the CounterEntry at index.
pub fn (s CounterSnapshot) at(index int) !CounterEntry {
	if !s.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'invalid counter snapshot')
	}
	if index < 0 || index >= s.count {
		return errors.new_literal(err_invalid_counter, .invalid_input, 'counter snapshot index out of bounds')
	}
	return s.entries[index]
}

// find returns the CounterEntry matching kind, or none if absent/invalid.
pub fn (s CounterSnapshot) find(kind CounterKind) ?CounterEntry {
	if !s.is_valid() || kind == .unset {
		return none
	}
	for i in 0 .. s.count {
		if s.entries[i].kind == kind {
			return s.entries[i]
		}
	}
	return none
}

// has_value reports whether e carries a measurable delta (.available or .multiplexed).
pub fn (e CounterDeltaEntry) has_value() bool {
	return e.availability == .available || e.availability == .multiplexed
}

// is_exact reports whether e is unmultiplexed (.available).
pub fn (e CounterDeltaEntry) is_exact() bool {
	return e.availability == .available
}

// value returns the multiplex-scaled delta when measurable, or none otherwise.
pub fn (e CounterDeltaEntry) value() ?f64 {
	if !e.has_value() {
		return none
	}
	return e.scaled_delta
}

// raw returns the raw unscaled delta when measurable, or none otherwise.
pub fn (e CounterDeltaEntry) raw() ?u64 {
	if !e.has_value() {
		return none
	}
	return e.raw_delta
}

// empty_delta returns a valid empty CounterDelta with 0 entries.
pub fn empty_delta() CounterDelta {
	return CounterDelta{
		count: 0
		valid: true
	}
}

// is_valid reports whether d is a valid CounterDelta.
pub fn (d CounterDelta) is_valid() bool {
	return d.valid && d.count >= 0 && d.count <= max_counters_per_set
}

// len returns the number of entries in d (0 when invalid).
pub fn (d CounterDelta) len() int {
	if !d.is_valid() {
		return 0
	}
	return d.count
}

// at returns the CounterDeltaEntry at index.
pub fn (d CounterDelta) at(index int) !CounterDeltaEntry {
	if !d.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'invalid counter delta')
	}
	if index < 0 || index >= d.count {
		return errors.new_literal(err_invalid_counter, .invalid_input, 'counter delta index out of bounds')
	}
	return d.entries[index]
}

// find returns the CounterDeltaEntry matching kind, or none if absent/invalid.
pub fn (d CounterDelta) find(kind CounterKind) ?CounterDeltaEntry {
	if !d.is_valid() || kind == .unset {
		return none
	}
	for i in 0 .. d.count {
		if d.entries[i].kind == kind {
			return d.entries[i]
		}
	}
	return none
}

// diff_counter_width computes (delta, wrapped) for a bit_width-wide counter reading pair.
pub fn diff_counter_width(start u64, end u64, bit_width u8, policy WrapPolicy) !(u64, bool) {
	if bit_width == 0 || bit_width > 64 {
		return errors.new_literal(err_invalid_counter, .invalid_input, 'invalid counter bit width')
	}
	if policy == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'unset wrap policy')
	}
	if bit_width < 64 {
		limit := u64(1) << u64(bit_width)
		if start >= limit || end >= limit {
			return errors.new_literal(err_counter_overflow, .invalid_input, 'counter reading exceeds bit width')
		}
	}
	if policy == .reject_backward {
		if end < start {
			return errors.new_literal(err_counter_overflow, .invalid_input, 'counter moved backward')
		}
		return end - start, false
	}
	if end >= start {
		return end - start, false
	}
	if bit_width == 64 {
		return (max_u64 - start) + end + 1, true
	}
	limit := u64(1) << u64(bit_width)
	return (limit - start) + end, true
}

// diff computes per-slot counter deltas from start and end snapshots.
pub fn diff(start CounterSnapshot, end CounterSnapshot) !CounterDelta {
	if !start.is_valid() || !end.is_valid() {
		return errors.new_literal(err_snapshot_mismatch, .conflict, 'invalid counter snapshot')
	}
	if start.id != end.id || start.count != end.count {
		return errors.new_literal(err_snapshot_mismatch, .conflict, 'counter snapshot set or count mismatch')
	}
	for i in 0 .. start.count {
		s := start.entries[i]
		e := end.entries[i]
		if s.kind == .unset || s.bit_width == 0 || s.bit_width > 64 || s.wrap_policy == .unset {
			return errors.new_literal(err_snapshot_mismatch, .conflict, 'invalid counter snapshot slot metadata')
		}
		if s.kind != e.kind || s.bit_width != e.bit_width || s.wrap_policy != e.wrap_policy {
			return errors.new_literal(err_snapshot_mismatch, .conflict, 'counter snapshot slot mismatch')
		}
	}

	mut out_entries := [max_counters_per_set]CounterDeltaEntry{}
	for i in 0 .. start.count {
		s := start.entries[i]
		e := end.entries[i]
		if !is_measurable_availability(s.availability) || !is_measurable_availability(e.availability) {
			out_entries[i] = CounterDeltaEntry{
				kind:         s.kind
				availability: worst_unavailable(s.availability, e.availability)
			}
			continue
		}
		if e.time_enabled_ns < s.time_enabled_ns || e.time_running_ns < s.time_running_ns {
			return errors.new_literal(err_clock_regression, .conflict, 'counter enabled or running time regressed')
		}
		en_d := e.time_enabled_ns - s.time_enabled_ns
		run_d := e.time_running_ns - s.time_running_ns
		if run_d > en_d {
			return errors.new_literal(err_clock_regression, .conflict, 'counter running time delta exceeds enabled time delta')
		}
		if run_d == 0 {
			out_entries[i] = CounterDeltaEntry{
				kind:                  s.kind
				availability:          .unavailable
				time_enabled_delta_ns: en_d
				time_running_delta_ns: 0
			}
			continue
		}

		raw_d, wrapped := diff_counter_width(s.raw_value, e.raw_value, s.bit_width, s.wrap_policy)!
		if run_d == en_d {
			out_entries[i] = CounterDeltaEntry{
				kind:                  s.kind
				availability:          .available
				raw_delta:             raw_d
				scaled_delta:          f64(raw_d)
				time_enabled_delta_ns: en_d
				time_running_delta_ns: run_d
				coverage_ratio:        1.0
				wrapped:               wrapped
			}
		} else {
			cov := f64(run_d) / f64(en_d)
			scaled := f64(raw_d) * (f64(en_d) / f64(run_d))
			out_entries[i] = CounterDeltaEntry{
				kind:                  s.kind
				availability:          .multiplexed
				raw_delta:             raw_d
				scaled_delta:          scaled
				time_enabled_delta_ns: en_d
				time_running_delta_ns: run_d
				coverage_ratio:        cov
				wrapped:               wrapped
			}
		}
	}

	return CounterDelta{
		count:   start.count
		entries: out_entries
		valid:   true
	}
}
