# Module Specification — `bench.counters`

**Import:** `import bench.counters`
**Layer:** 0 (depends only on `base.errors`, `base.resources`, `memory`, `os`, `sync.stdatomic`)
**Files:** `counters/counters.v`, `counters/counters_perf.h`, `counters/alloc.v`, `counters/rss.v`

## 1. Local Error Codes (`50100..50199`)

```v
pub const max_counters_per_set = 16
pub const max_proc_status_bytes = 65536

pub const err_invalid_config = 50101        // .invalid_input
pub const err_uninitialized = 50102         // .invalid_input
pub const err_closed = 50103                // .closed
pub const err_invalid_counter = 50104       // .invalid_input
pub const err_duplicate_counter = 50105     // .conflict
pub const err_limit_exceeded = 50106        // .limit_exceeded
pub const err_counter_unsupported = 50107   // .unsupported
pub const err_permission_denied = 50108     // .unavailable
pub const err_counter_unavailable = 50109   // .unavailable
pub const err_counter_overflow = 50110      // .invalid_input
pub const err_snapshot_mismatch = 50111     // .conflict
pub const err_clock_regression = 50112      // .conflict
pub const err_malformed_proc_status = 50113 // .invalid_input
pub const err_duplicate_proc_field = 50114  // .conflict
pub const err_proc_status_overflow = 50115  // .invalid_input
```

## 2. Hardware / OS Performance Counters (`counters.v` + `counters_perf.h`)

Supports real Linux `perf_event_open(2)` (`pid = 0, cpu = -1, inherit = 0` —
calling OS thread only, `PERF_FORMAT_TOTAL_TIME_ENABLED | PERF_FORMAT_TOTAL_TIME_RUNNING`),
with per-event privilege/kernel scoping:
- Hardware events (`cpu_cycles`, `instructions`, `cache_references`,
  `cache_misses`, `branch_instructions`, `branch_misses`): `exclude_kernel = 1`,
  `exclude_hv = 1` (user-space execution).
- Software events (`task_clock_ns`, `page_faults`, `context_switches`):
  `exclude_kernel = 0`, `exclude_hv = 0` so kernel-emitted scheduler switches,
  faults, and task clock are never silently filtered to zero; kernel permission
  denial reports `.permission_denied` without lossy fallback.
- On non-Linux hosts (Windows/macOS), OS perf events deterministically report
  `.unsupported`.
- `BackendKind.os_perf` requires `spec.bit_width == 64` (kernel-maintained
  64-bit counters; other widths fail with `err_invalid_counter`).
- Deterministic `.custom_provider` callbacks (plain fn pointers + borrowed
  `voidptr`, 0 interface boxing) support widths `1..64` for testing wraparound,
  multiplexing, and error paths.

```v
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

pub struct CounterSet { /* single-owner handle; pre-allocated slot slice freed in close()/destroy() */ }
pub fn open(cfg CounterSetConfig) !CounterSet
pub fn (c &CounterSet) is_valid() bool
pub fn (c &CounterSet) is_closed() bool
pub fn (c &CounterSet) len() int
pub fn (c &CounterSet) set_id() u64
pub fn (c &CounterSet) availability(kind CounterKind) CounterAvailability
pub fn (mut c CounterSet) read() !CounterSnapshot
pub fn (mut c CounterSet) close()
pub fn (mut c CounterSet) destroy()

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

pub struct CounterSnapshot { /* pure value with inline [16]CounterEntry */ }
pub fn (s CounterSnapshot) is_valid() bool
pub fn (s CounterSnapshot) len() int
pub fn (s CounterSnapshot) set_id() u64
pub fn (s CounterSnapshot) at(index int) !CounterEntry
pub fn (s CounterSnapshot) find(kind CounterKind) ?CounterEntry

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

pub fn (e CounterDeltaEntry) has_value() bool // true iff .available or .multiplexed
pub fn (e CounterDeltaEntry) is_exact() bool  // true iff .available (not multiplex-scaled; raw() gives exact u64)
pub fn (e CounterDeltaEntry) value() ?f64     // scaled_delta when has_value(), else none
pub fn (e CounterDeltaEntry) raw() ?u64       // raw_delta when has_value(), else none

pub struct CounterDelta { /* pure value with inline [16]CounterDeltaEntry */ }
pub fn empty_delta() CounterDelta
pub fn (d CounterDelta) is_valid() bool
pub fn (d CounterDelta) len() int
pub fn (d CounterDelta) at(index int) !CounterDeltaEntry
pub fn (d CounterDelta) find(kind CounterKind) ?CounterDeltaEntry

pub fn diff(start CounterSnapshot, end CounterSnapshot) !CounterDelta
pub fn diff_counter_width(start u64, end u64, bit_width u8, policy WrapPolicy) !(u64, bool)
```

**Hard invariants (strict precedence):**
- `diff_counter_width` enforces `1 <= bit_width <= 64`. For `bit_width < 64`,
  `limit = u64(1) << u64(bit_width)` and inputs `>= limit` fail with
  `err_counter_overflow`; for `bit_width == 64`, wrapping arithmetic handles the
  full `[0, max_u64]` range without shifting by 64. Under `.single_wrap`,
  returns `(end - start) mod 2^w` and `wrapped = (end < start)` under the
  caller assumption that strictly fewer than `2^w` increments occurred (two
  readings cannot observe multiple full wraps).
- `diff(start, end)` precedence per slot:
  1. Validate both snapshots (`is_valid()`, matching `set_id`, `count`, and
     per-slot `kind`, `bit_width`, `wrap_policy` -> `err_snapshot_mismatch`).
  2. If either endpoint availability is NOT in `[.available, .multiplexed]`,
     propagate the non-measurable availability (`.permission_denied` >
     `.unsupported` > `.unavailable`) with `has_value() == false`.
  3. Validate monotonic enabled/running times (`end < start` ->
     `err_clock_regression`); compute `en_d`, `run_d`; if `run_d > en_d` ->
     `err_clock_regression`.
  4. If `run_d == 0` (including BOTH `(en_d == 0, run_d == 0)` AND
     `(en_d > 0, run_d == 0)`): mark `.unavailable` (`has_value() == false`,
     never `0` or `+Inf`).
  5. Decide exact vs multiplexed strictly from integer times (`run_d == en_d`
     vs `run_d < en_d`), never from rounded `f64` coverage:
     - `0 < run_d == en_d` -> `.available`, `coverage_ratio = 1.0`,
       `scaled_delta = f64(raw_delta)`.
     - `0 < run_d < en_d` -> `.multiplexed`,
       `coverage_ratio = f64(run_d) / f64(en_d)`,
       `scaled_delta = f64(raw_delta) * (f64(en_d) / f64(run_d))`.
- `open()` with `OpenPolicy.require_all` closes every already-opened descriptor
  if any later counter fails to open (0 FD leaks).

## 3. Explicit Allocation Accounting & Resource Budget Gauge (`alloc.v`)

Opt-in allocation counter without global `malloc` hooking (zero sanitizer
interference, identical semantics under GC default and `-gc none`), strictly
separated from live reservation gauges over `base.resources.Budget`.

```v
pub struct AllocTracker { /* single-owner value; unique tracker_id + epoch rotated on reset() */ }
pub fn new_alloc_tracker() !AllocTracker
pub fn (t AllocTracker) is_valid() bool
pub fn (t AllocTracker) tracker_id() u64
pub fn (t AllocTracker) epoch() u64
pub fn (mut t AllocTracker) record_alloc(bytes u64) ! // error-atomic on u64 overflow
pub fn (mut t AllocTracker) record_free(bytes u64) !  // error-atomic on underflow (bytes > live_bytes) or overflow
pub fn (mut t AllocTracker) reset() !                 // zeros counters and rotates epoch
pub fn (t AllocTracker) snapshot() !AllocSnapshot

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

pub fn unavailable_alloc_snapshot() AllocSnapshot

pub struct AllocDelta {
pub:
	available               bool
	allocs_delta            u64
	frees_delta             u64
	bytes_allocated_delta   u64
	bytes_freed_delta       u64
	net_live_bytes_delta    i64 // checked signed delta (err_counter_overflow if |delta| > max_i64)
	end_live_bytes          u64
	lifetime_peak_live_bytes u64
	valid                   bool
}

pub fn unavailable_alloc_delta() AllocDelta
pub fn diff_alloc(start AllocSnapshot, end AllocSnapshot) !AllocDelta

// Separate live reservation gauge for base.resources.Budget (never fabricates alloc/free counts).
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
	net_delta     i64 // checked signed delta
	unit_is_bytes bool
	valid         bool
}

pub fn snapshot_budget_gauge(budget &resources.Budget, scope_id u64, unit_is_bytes bool) !BudgetGaugeSnapshot
pub fn diff_budget_gauge(start BudgetGaugeSnapshot, end BudgetGaugeSnapshot) !BudgetGaugeDelta

// Separate allocator-scoped telemetry bridge over memory.Allocator (distinct from manual
// AllocSnapshot and live-only BudgetGaugeSnapshot).
pub struct AllocatorTelemetrySnapshot { /* private valid bool + is_valid() */ }
pub fn (s AllocatorTelemetrySnapshot) is_valid() bool

pub struct AllocatorTelemetryDelta { /* private valid bool + is_valid() */ }
pub fn (d AllocatorTelemetryDelta) is_valid() bool

pub fn allocator_snapshot_from_stats(st memory.AllocatorStats) !AllocatorTelemetrySnapshot
pub fn snapshot_allocator(a &memory.Allocator) !AllocatorTelemetrySnapshot
pub fn diff_allocator(start AllocatorTelemetrySnapshot, end AllocatorTelemetrySnapshot) !AllocatorTelemetryDelta
```

**Hard invariants:**
- `diff_alloc` validates BOTH `start.is_valid()` and `end.is_valid()` BEFORE
  checking `available`; if valid and either side has `!available`, returns
  `unavailable_alloc_delta()` (`available == false`, `valid == true`).
- `diff_alloc` rejects mismatched `tracker_id` or `epoch`
  (`err_snapshot_mismatch`), decreasing cumulative counts/bytes
  (`err_counter_overflow`), or signed live delta outside `[min_i64, max_i64]`
  (`err_counter_overflow`).
- `snapshot_budget_gauge` rejects `scope_id == 0`, uninitialized, or closed
  `resources.Budget` (`err_uninitialized` / `err_closed` / `err_invalid_config`)
  and exposes ONLY live reservation changes (never claiming cumulative alloc or
  free counts).
- `snapshot_allocator` / `diff_allocator` read atomic `memory.Allocator.stats()`
  (`allocator_id`, `epoch`, `counters_overflowed`, cumulative payload/backing
  alloc/free counters, and `peak_live_bytes`). Coverage is strictly
  *allocator-scoped*: it observes only allocations issued through that
  `memory.Allocator` handle and never observes direct `memory.Buffer[T]`,
  `memory.AlignedBuffer[T]`, or `vcalloc` calls. `diff_allocator` rejects
  invalid or mismatched `(allocator_id, epoch)` snapshots
  (`err_snapshot_mismatch`), rejects cumulative counter regressions or `i64`
  live-gauge overflows (`err_counter_overflow`), and marks `availability ==
  .unavailable` (with `counters_overflowed == true`) if cumulative counters
  saturated on either endpoint.

## 4. Pure-V Process Memory Telemetry (`rss.v`)

Pure-V Linux `/proc/self/status` telemetry with zero new C headers, bounded
`max_proc_status_bytes + 1` reads (without `os.stat`), zero-allocation parsing
on the success path, and per-metric availability honesty.

```v
pub enum MemoryBackendKind {
	unset
	linux_proc_status
	unsupported
}

pub struct ProcessMemorySnapshot {
	// private valid bool
pub:
	backend        MemoryBackendKind
	rss_avail      CounterAvailability
	peak_rss_avail CounterAvailability
	virtual_avail  CounterAvailability
	rss_bytes      u64
	peak_rss_bytes u64
	virtual_bytes  u64
}
pub fn (s ProcessMemorySnapshot) is_valid() bool

pub struct ProcessMemoryDelta {
	// private valid bool
pub:
	backend            MemoryBackendKind
	rss_avail          CounterAvailability
	peak_rss_avail     CounterAvailability
	virtual_avail      CounterAvailability
	rss_delta          i64
	peak_rss_delta     i64 // cumulative process-lifetime VmHWM; A/B comparisons require isolated processes
	virtual_delta      i64
	end_rss_bytes      u64
	end_peak_rss_bytes u64
	end_virtual_bytes  u64
}
pub fn (d ProcessMemoryDelta) is_valid() bool

pub type ProcStatusReadFn = fn (mut dst []u8, user_data voidptr) int

pub fn parse_linux_proc_status(raw string) !ProcessMemorySnapshot
pub fn read_proc_status_bounded(read_fn ProcStatusReadFn, user_data voidptr, max_bytes int) ProcessMemorySnapshot
pub fn read_process_memory() ProcessMemorySnapshot
pub fn diff_process_memory(start ProcessMemorySnapshot, end ProcessMemorySnapshot) !ProcessMemoryDelta
```

**Hard invariants:**
- `parse_linux_proc_status` extracts `VmRSS:`, `VmHWM:`, and `VmSize:` using
  `memory.checked_mul_u64(kib, 1024)` with zero heap allocations on the success
  path. Duplicate fields fail with `err_duplicate_proc_field`, malformed lines
  fail with `err_malformed_proc_status`, and KiB/byte overflows fail with
  `err_proc_status_overflow`. Absent individual metrics set `.unavailable` on
  that metric alone (missing data != 0).
- `read_process_memory` reads `/proc/self/status` on Linux into a fixed
  `max_proc_status_bytes + 1` buffer so exact-`M` EOF is distinguished from
  `M + 1` truncation; truncated or unreadable payloads return `.unavailable`
  across all metrics (never partial data). On non-Linux hosts, it returns
  `backend: .unsupported` with all metrics `.unsupported`.
- `diff_process_memory` requires `start.is_valid()`, `end.is_valid()`, and
  identical `backend` (`err_snapshot_mismatch`), computes checked signed `i64`
  deltas (`err_counter_overflow` on overflow), preserves per-metric
  unavailability, and documents that `peak_rss_delta` reflects cumulative
  process-lifetime `VmHWM` (A/B comparisons of peak RSS require isolated
  processes).
