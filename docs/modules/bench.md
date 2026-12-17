# Module Specification — `bench` (Root)

**Import:** `import bench`
**Layer:** 1 (depends on `bench.counters`, `bench.analysis`, `base.{clock,context,errors,realtime}`, `check`, `check.numerics`, `kernels.{,cpu,stats,units}`, `memory`, `math`, `time`)
**Files:** `bench.v`, `blackbox.v`, `bench_blackbox.h`, `env.v`, `sample.v`, `runner.v`

## 1. Version & Local Error Codes (`50000..50099`)

```v
pub const version = '0.4.0'
pub const max_label_len = 64
pub const max_run_samples = 25_000

pub const err_invalid_config = 50001       // .invalid_input
pub const err_uninitialized = 50002        // .invalid_input
pub const err_invalid_case = 50003         // .invalid_input
pub const err_invalid_environment = 50004  // .invalid_input
pub const err_invalid_unit = 50005         // .invalid_input
pub const err_invalid_sample = 50006       // .invalid_input
pub const err_workload_failed = 50007      // .conflict
pub const err_quality_failed = 50008       // .conflict
pub const err_environment_mismatch = 50009 // .conflict
pub const err_unit_mismatch = 50010        // .conflict
pub const err_quality_mismatch = 50011     // .conflict
pub const err_metric_unavailable = 50012   // .unavailable
pub const err_budget_exceeded = 50013      // .limit_exceeded
pub const err_clock_regression = 50014     // .conflict
pub const err_overflow = 50015             // .invalid_input
pub const err_buffer_too_small = 50016     // .invalid_input
pub const err_timer_misuse = 50017         // .invalid_input
pub const err_protocol_mismatch = 50018    // .conflict
```

## 2. Inline ASCII Labels (`Label`)

`Label` stores `1..64` printable ASCII bytes (`0x20..0x7e`, excluding control
bytes) inline with 0 heap allocations. Zero value `Label{}` is empty.

```v
pub struct Label {
	/* 64 inline ASCII bytes stored in 8 u64 words + len u8; 0 heap allocs */
}
pub fn new_label(text string) !Label
pub fn new_optional_label(text string) !Label // allows '' (len == 0)
pub fn (l Label) is_empty() bool
pub fn (l Label) len() int
pub fn (l Label) byte_at(index int) !u8
pub fn (l Label) equals(other Label) bool
pub fn (l Label) equals_str(text string) bool
pub fn (l Label) format_into(mut dst []u8) !int
```

## 3. DCE Prevention Barriers (`blackbox.v` + `bench_blackbox.h`)

Portable compiler optimization barriers (`__asm__ __volatile__("" : "+m"(x) : : "memory")`
on GCC/Clang; `volatile` sink on TCC/MSVC). Prevents C compiler dead-code
elimination and memory hoisting; does **not** prevent hardware speculation or
OS scheduling jitter. 0 heap allocations.

```v
pub fn black_box_u64(x u64) u64
pub fn black_box_i64(x i64) i64
pub fn black_box_f64(x f64) f64
pub fn black_box_ptr(p voidptr) voidptr
pub fn black_box_bytes(data []u8)
pub fn clobber_memory()
```

## 4. Machine & Toolchain Environment (`env.v`)

Dogfoods `kernels.cpu` (`features()`, `topology()`, `cache_info()`) and
`base.realtime.MemoryMode`.

```v
pub enum BuildProfile {
	unset
	debug
	release_prod
	sanitizer
}

pub enum ClockKind {
	unset
	os_monotonic
	manual_virtual
}

pub enum EnvCompatibilityPolicy {
	unset
	strict_identical
	same_arch_and_config
	allow_cross_machine
}

pub struct EnvironmentConfig {
pub:
	os_label        string
	toolchain_label string
	memory_mode     realtime.MemoryMode
	build_profile   BuildProfile
	clock_kind      ClockKind
	machine_tag     string
}

pub struct EnvironmentSpec {
pub:
	arch             cpu.Arch
	cpu_feature_bits u64
	logical_cores    int
	physical_cores   int
	physical_known   bool
	is_uniform       bool
	uniform_known    bool
	cache_line_bytes u32
	cache_line_known bool
	l1d_bytes        u64
	l1d_known        bool
	l2_bytes         u64
	l2_known         bool
	l3_bytes         u64
	l3_known         bool
	pointer_bits     int
	is_little_endian bool
	os_label         string
	toolchain_label  string
	memory_mode      realtime.MemoryMode
	build_profile    BuildProfile
	clock_kind       ClockKind
	machine_tag      string
}

pub struct Environment { /* private validated fields; pure value */ }

pub struct EnvCompatibilityReport {
pub:
	compatible           bool
	arch_match           bool
	isa_match            bool
	topology_match       bool
	cache_match          bool
	pointer_endian_match bool
	os_match             bool
	toolchain_match      bool
	memory_mode_match    bool
	build_profile_match  bool
	clock_kind_match     bool
	machine_tag_match    bool
}

pub fn compiled_memory_mode() realtime.MemoryMode // .gc_default under GC, .gc_none under -gc none
pub fn capture_environment(cfg EnvironmentConfig) !Environment
pub fn synthetic_environment(spec EnvironmentSpec) !Environment
pub fn (e Environment) is_valid() bool
pub fn (e Environment) arch() cpu.Arch
pub fn (e Environment) cpu_feature_bits() u64
pub fn (e Environment) logical_cores() int
pub fn (e Environment) physical_cores() int
pub fn (e Environment) physical_known() bool
pub fn (e Environment) is_uniform() bool
pub fn (e Environment) uniform_known() bool
pub fn (e Environment) cache_line_bytes() u32
pub fn (e Environment) cache_line_known() bool
pub fn (e Environment) l1d_bytes() u64
pub fn (e Environment) l1d_known() bool
pub fn (e Environment) l2_bytes() u64
pub fn (e Environment) l2_known() bool
pub fn (e Environment) l3_bytes() u64
pub fn (e Environment) l3_known() bool
pub fn (e Environment) pointer_bits() int
pub fn (e Environment) is_little_endian() bool
pub fn (e Environment) os_label() Label
pub fn (e Environment) toolchain_label() Label
pub fn (e Environment) memory_mode() realtime.MemoryMode
pub fn (e Environment) build_profile() BuildProfile
pub fn (e Environment) clock_kind() ClockKind
pub fn (e Environment) machine_tag() Label
pub fn check_environment_compatibility(base Environment, cand Environment, policy EnvCompatibilityPolicy) !EnvCompatibilityReport
```

**Preconditions & Policy × Field Matrix:**
- `capture_environment` verifies `cfg.memory_mode == compiled_memory_mode()`
  (failing closed with `err_invalid_environment` if a GC build falsely declares
  `.gc_none` or vice versa). `os_label` and `toolchain_label` are explicit
  non-empty ASCII labels; `build_profile` and `clock_kind` must not be `.unset`.
- `synthetic_environment` enforces `logical_cores >= 1`, `pointer_bits in {32, 64}`,
  `physical_cores in 1..logical_cores` when `physical_known` (else `0`),
  `!is_uniform` when `!uniform_known`, `cache_line_bytes >= 16` power of two when
  `cache_line_known` (else `0`), and `l{1d,2,3}_bytes > 0` iff `l{1d,2,3}_known`.
- Compatibility semantics:
  - `.strict_identical`: requires non-empty `machine_tag` on BOTH sides AND
    exact equality of all recorded fields including every `*_known` flag
    (unknown/unknown matches only in metadata equality; `known` vs `unknown`
    is ALWAYS a mismatch).
  - `.same_arch_and_config`: requires exact equality of `arch`,
    `cpu_feature_bits`, `pointer_bits`, `is_little_endian`, `os_label`,
    `toolchain_label`, `memory_mode`, `build_profile`, `clock_kind`; ignores
    `logical_cores`, `physical_*`, `uniform_*`, cache geometry, and `machine_tag`
    (still reports all individual match flags honestly in `EnvCompatibilityReport`).
  - `.allow_cross_machine`: requires both environments to be valid and sets
    `compatible = true` while reporting honest per-field match flags (never
    claims ignored fields matched).

## 5. Functional Units, Quality Observations, and `Sample` (`sample.v`)

Dogfoods `kernels.units` (`Unit`, `Quantity`, `Rate`) and `check.numerics`
(`Tolerance`, `NumericMode`).

```v
pub struct FunctionalUnit { /* private validated fields; pure value */ }
pub fn new_functional_unit(ops_per_iter u64, unit_label string) !FunctionalUnit
pub fn new_byte_functional_unit(ops_per_iter u64, bytes_per_iter u64, unit_label string) !FunctionalUnit
pub fn new_dimensional_unit(ops_per_iter u64, bytes_per_iter u64, has_bytes bool, work_unit units.Unit, unit_label string) !FunctionalUnit
pub fn (u FunctionalUnit) is_valid() bool
pub fn (u FunctionalUnit) ops_per_iter() u64
pub fn (u FunctionalUnit) bytes_per_iter() u64
pub fn (u FunctionalUnit) has_bytes() bool
pub fn (u FunctionalUnit) work_unit() units.Unit
pub fn (u FunctionalUnit) unit_label() Label
pub fn (u FunctionalUnit) compatible_with(other FunctionalUnit) bool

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

pub fn (s Sample) is_valid() bool
pub fn (s Sample) total_ops() !u64
pub fn (s Sample) total_bytes() !u64            // err_metric_unavailable if !has_bytes
pub fn (s Sample) ns_per_op() !f64              // f64(effective_elapsed_ns) / f64(total_ops)
pub fn (s Sample) ns_per_iter() !f64
pub fn (s Sample) ops_per_sec() !f64            // 1e9 / ns_per_op(); err_metric_unavailable if effective_elapsed_ns == 0
pub fn (s Sample) bytes_per_op() !f64           // f64(bytes_per_iter) / f64(ops_per_iter); err_metric_unavailable if !has_bytes
pub fn (s Sample) bytes_per_sec() !f64          // ops_per_sec() * bytes_per_op(); err_metric_unavailable if !has_bytes or effective_elapsed_ns == 0
pub fn (s Sample) ns_per_op_quantity() !units.Quantity
pub fn (s Sample) throughput_rate() !units.Rate // checks effective_elapsed_ns <= max_i64; err_metric_unavailable if 0
pub fn (s Sample) allocs_per_op() !f64          // err_metric_unavailable if !alloc.available
pub fn (s Sample) alloc_bytes_per_op() !f64     // err_metric_unavailable if !alloc.available
```

**FunctionalUnit invariants:**
- `ops_per_iter > 0`; `bytes_per_iter > 0` iff `has_bytes` (else `0`);
  `work_unit.is_valid()` AND `!work_unit.is_affine()` (affine units such as
  Celsius/Fahrenheit are rejected with `err_invalid_unit` because division by
  an affine unit is physically invalid).
- `u.compatible_with(other)` requires BOTH valid AND exact match on:
  `work_unit.dimension()`, `work_unit.scale()` (exact IEEE bits), `unit_label`,
  and `has_bytes` (and when `has_bytes`, `bytes_per_iter / ops_per_iter`
  matches or both have positive bytes per op; exact `ops_per_iter` may differ
  because metrics are normalized per op!).

## 6. Benchmark Harness (`runner.v`) & Regression Comparison (`bench.v`)

```v
pub type BenchFn = fn (mut b Bencher, user_data voidptr) !
pub type SetupFn = fn (user_data voidptr) !
pub type TeardownFn = fn (user_data voidptr)
pub type QualityFn = fn (user_data voidptr) !QualityObservation

pub enum HookScope { unset, none, once_per_run, per_sample }
pub enum WarmupPolicy { unset, disabled, fixed_iters, fixed_duration_ns }
pub enum BatchPolicy { unset, fixed_iters, target_sample_ns }
pub enum OverheadPolicy { unset, disabled, measure_only, subtract_clamped }
pub enum QualityPolicy { unset, disabled, record_only, require_pass }
pub enum CounterUsagePolicy { unset, disabled, attach_optional, attach_required }
pub enum AllocUsagePolicy { unset, disabled, attach_tracker }

pub struct RunProtocol {
pub:
	warmup_policy  WarmupPolicy
	batch_policy   BatchPolicy
	overhead_policy OverheadPolicy
	quality_policy QualityPolicy
	counter_policy CounterUsagePolicy
	alloc_policy   AllocUsagePolicy
}

pub fn (p RunProtocol) validate() !

pub struct CaseConfig {
pub:
	name          string
	unit          FunctionalUnit
	env           Environment
	func          BenchFn    = unsafe { nil }
	setup         SetupFn    = unsafe { nil }
	teardown      TeardownFn = unsafe { nil }
	quality_check QualityFn  = unsafe { nil }
	hook_scope    HookScope
	user_data     voidptr
}

pub struct Case { /* private validated fields; pure value */ }
pub fn new_case(cfg CaseConfig) !Case
pub fn (c Case) is_valid() bool
pub fn (c Case) name() Label
pub fn (c Case) unit() FunctionalUnit
pub fn (c Case) env() Environment

pub struct Bencher { /* private per-sample timer/sink state */ }
pub fn (b &Bencher) iters() u64
pub fn (mut b Bencher) start_timer() !
pub fn (mut b Bencher) stop_timer() !
pub fn (mut b Bencher) reset_timer() !
pub fn (mut b Bencher) keep_u64(x u64)
pub fn (mut b Bencher) keep_i64(x i64)
pub fn (mut b Bencher) keep_f64(x f64)
pub fn (mut b Bencher) keep_ptr(p voidptr)
pub fn (mut b Bencher) keep_bytes(data []u8)
pub fn (mut b Bencher) set_output_digest(digest u64)
pub fn (mut b Bencher) set_quality_score(score f64) !
pub fn (mut b Bencher) set_quality_passed(passed bool)

pub struct RunConfig {
pub:
	clock                 context.MonotonicClockRef
	warmup_policy         WarmupPolicy
	warmup_iters          u64
	warmup_duration_ns    u64
	warmup_max_iters      u64
	batch_policy          BatchPolicy
	iters_per_sample      u64
	target_sample_ns      u64
	min_iters_per_sample  u64
	max_iters_per_sample  u64
	sample_count          int
	max_total_duration_ns u64
	overhead_policy       OverheadPolicy
	overhead_samples      int
	summary_config        analysis.SummaryConfig
	quality_policy        QualityPolicy
	counter_policy        CounterUsagePolicy
	counter_set           &counters.CounterSet   = unsafe { nil }
	alloc_policy          AllocUsagePolicy
	alloc_tracker         &counters.AllocTracker = unsafe { nil }
}

pub struct RunReport {
pub:
	case_name                   Label
	env                         Environment
	unit                        FunctionalUnit
	protocol                    RunProtocol
	warmup_iters_executed       u64
	calibrated_iters_per_sample u64
	overhead_per_sample_ns      u64
	has_overhead                bool
	total_elapsed_ns            u64
	ns_per_op_summary           analysis.DistributionSummary
	alloc_bytes_per_op_summary  analysis.DistributionSummary
	quality                     QualityObservation
	work_sink                   u64
	has_counters                bool
	valid                       bool
mut:
	samples_data   []Sample
	counter_deltas []counters.CounterDelta
}

pub fn run(c Case, cfg RunConfig) !RunReport
pub fn (r &RunReport) is_valid() bool
pub fn (r &RunReport) sample_count() int
pub fn (r &RunReport) sample_at(index int) !Sample
pub fn (r &RunReport) counter_delta_at(index int) !counters.CounterDelta
pub fn (r &RunReport) samples_view() []Sample // borrowed; never free
pub fn (r &RunReport) copy_ns_per_op_into(mut dst []f64) !int
pub fn (r &RunReport) copy_metric_into(metric MetricKind, mut dst []f64) !int
pub fn (mut r RunReport) destroy()

pub enum MetricKind {
	unset
	ns_per_op
	ops_per_sec
	bytes_per_sec
	alloc_bytes_per_op
	allocs_per_op
}

pub enum MismatchPolicy {
	unset
	fail_error
	mark_inconclusive
}

pub enum GateReason {
	none
	environment_mismatch
	protocol_mismatch
	unit_mismatch
	quality_mismatch
	metric_unavailable
}

pub struct CompareSeries {
pub:
	name      Label
	env       Environment
	unit      FunctionalUnit
	protocol  RunProtocol
	quality   QualityObservation
	values    []f64
	available bool
	valid     bool
}

pub struct BenchCompareConfig {
pub:
	metric          MetricKind
	analysis        analysis.CompareConfig
	env_policy      EnvCompatibilityPolicy
	quality_policy  QualityEquivalencePolicy
	quality_tol     numerics.Tolerance
	quality_mode    numerics.NumericMode
	mismatch_policy MismatchPolicy
}

pub struct RegressionReport {
pub:
	baseline_name       Label
	candidate_name      Label
	metric              MetricKind
	env_compat          EnvCompatibilityReport
	protocol_compatible bool
	unit_compatible     bool
	quality_equivalent  bool
	gate_reason         GateReason
	stats               analysis.ComparisonStats
	verdict             analysis.Verdict
	valid               bool
}

pub fn compare(baseline &RunReport, candidate &RunReport, cfg BenchCompareConfig) !RegressionReport
pub fn compare_series(baseline CompareSeries, candidate CompareSeries, cfg BenchCompareConfig) !RegressionReport
```

**Hard invariants & State Machines:**
- **Clock validation:** `cfg.clock.is_valid()` is checked FIRST (rejecting
  zero-value `MonotonicClockRef{}` with `err_invalid_config`); then
  `.os_monotonic` requires `domain_id() == 0` and `.manual_virtual` requires
  `domain_id() > 0`.
- **Bencher timer state machine:** `b` begins each batch in `running` state
  at `clock.now_ns()`. `stop_timer()` when stopped or `start_timer()` when
  running fails with `err_timer_misuse` (50017). `reset_timer()` zeros
  accumulated elapsed time and refreshes `start_ns` if currently running.
  Backwards monotonic ticks fail with `err_clock_regression` (50014). On normal
  return of `func`, an active timer is stopped automatically; an already-stopped
  timer uses its accumulated elapsed time.
- **Workload error propagation:** `err_timer_misuse` and `err_clock_regression`
  returned from `func` propagate directly; any other error returned by `func`
  is destroyed via `errors.destroy_error(err)` and reported as
  `err_workload_failed` (50007, `.conflict`) so zero heap error objects leak.
- **Hook lifecycle:** under `.once_per_run`, `setup` runs once before warmup
  and `teardown` runs once via `defer` if `setup` succeeded. Under `.per_sample`,
  `setup`/`teardown` wrap each warmup batch, calibration batch, and measured
  sample outside the timed window.
- **Overhead calibration (`OverheadPolicy`):** measures `overhead_samples`
  (`>= 3`) consecutive empty timer pairs (`t0 := clock.now_ns(); clobber_memory(); t1 := clock.now_ns()`)
  and takes their **median**. `.measure_only` records `overhead_per_sample_ns`
  without altering `effective_elapsed_ns`; `.subtract_clamped` subtracts it
  clamped at `0`.
- **Batch calibration (`target_sample_ns`):** doubles `iters` from
  `min_iters_per_sample` up to `max_iters_per_sample` in at most 64 steps,
  guaranteeing termination even under a stalled clock.
- **Cooperative duration cap (`max_total_duration_ns`):** checked between
  warmup, calibration, and each measured sample; if exceeded, cleans up via
  `defer` and fails closed with `err_budget_exceeded` (50013).
- **Quality precedence & aggregation:** if `Case.quality_check != nil`, it runs
  once per sample outside the timer and overrides `Bencher` quality setters.
  `RunReport.quality.passed` is true iff all checked samples passed (under
  `.require_pass`, every sample must be `checked && passed`, else
  `err_quality_failed`); `has_digest` is true iff all samples recorded the exact
  same `output_digest`; `has_score` is true iff all samples recorded finite
  scores (aggregated as mean).
- **Unified comparison gates (`compare` and `compare_series`):**
  1. Validate `cfg` (including `MetricKind` <-> `OptimizationDirection` binding:
     `.ns_per_op`/`.alloc_bytes_per_op`/`.allocs_per_op` require `.lower_is_better`,
     `.ops_per_sec`/`.bytes_per_sec` require `.higher_is_better`; `quality_tol`
     and `quality_mode` must be zero unless `quality_policy == .require_score_within_tol`,
     `.equal_any_nan` is forbidden for quality scores; and `cfg.analysis.validate()`
     must succeed so invalid analysis policies fail closed before any gate
     short-circuits under `.mark_inconclusive`).
  2. Validate both series before checking compatibility. `valid: true` does
     not bypass the non-empty sample requirement or `RunProtocol.validate()`,
     which rejects unset and unknown policy values with `err_invalid_config`
     (`.invalid_input`).
  3. Gate precedence: (a) `env_policy` compatibility -> (b) `protocol`
     compatibility (`overhead_policy` must match unless `.allow_cross_machine`)
     -> (c) `unit.compatible_with` -> (d) `quality_policy` equivalence
     (under `.require_score_within_tol`, calls `numerics.compare(cand.score, base.score, quality_tol, quality_mode)`)
     -> (e) metric availability across all samples.
  4. Under `MismatchPolicy.fail_error`, any gate failure returns its exact error
     code (`50009`/`50018`/`50010`/`50011`/`50012`). Under `.mark_inconclusive`,
     returns a valid `RegressionReport` with `verdict == .inconclusive` and the
     first failing `gate_reason`.
  5. `copy_metric_into` validates all samples and `dst.len >= sample_count()`
     before writing to `dst` (strictly error-atomic).

## 7. Randomized Paired A/B Blocks (`runner.v`)

Executes `baseline` and `candidate` in paired `AB` / `BA` blocks scheduled
deterministically from `check.Seed`, separating warmup from measurement and
recording per-block execution order, block index, corpus identity, and variant
identity.

```v
pub enum PairedOrderPolicy {
	unset
	balanced_randomized // exact 50/50 AB and BA split shuffled via Fisher-Yates (requires even sample_count >= 2)
	independent_coin    // independent 50/50 coin flip per block (requires sample_count >= 2)
}

pub enum PairedBlockOrder {
	unset
	ab
	ba
}

pub enum PairedWarmupScope {
	unset
	disabled           // requires run_config.warmup_policy == .disabled
	once_before_blocks // runs warmup once per variant before block 0
	per_block          // runs warmup immediately before each measured variant inside every block
}

pub struct PairedRunConfig {
pub:
	corpus_id    string
	seed         check.Seed
	order_policy PairedOrderPolicy
	warmup_scope PairedWarmupScope
	env_policy   EnvCompatibilityPolicy
	run_config   RunConfig
}

pub struct PairedBlockRecord {
pub:
	block_index             int
	order                   PairedBlockOrder
	corpus_id               Label
	baseline_variant        Label
	candidate_variant       Label
	first_variant           Label
	second_variant          Label
	baseline_exec_position  int
	candidate_exec_position int
	baseline_sample         Sample
	candidate_sample        Sample
	valid                   bool
}

pub struct PairedRunReport {
pub:
	corpus_id                       Label
	seed                            check.Seed
	order_policy                    PairedOrderPolicy
	warmup_scope                    PairedWarmupScope
	env_compat                      EnvCompatibilityReport
	baseline_name                   Label
	candidate_name                  Label
	baseline_env                    Environment
	candidate_env                   Environment
	baseline_unit                   FunctionalUnit
	candidate_unit                  FunctionalUnit
	protocol                        RunProtocol
	ab_block_count                  int
	ba_block_count                  int
	baseline_warmup_iters_executed  u64
	candidate_warmup_iters_executed u64
	baseline_calibrated_iters       u64
	candidate_calibrated_iters      u64
	overhead_per_sample_ns          u64
	has_overhead                    bool
	total_elapsed_ns                u64
	baseline_ns_per_op_summary      analysis.DistributionSummary
	candidate_ns_per_op_summary     analysis.DistributionSummary
	baseline_alloc_bytes_summary    analysis.DistributionSummary
	candidate_alloc_bytes_summary   analysis.DistributionSummary
	baseline_quality                QualityObservation
	candidate_quality               QualityObservation
	work_sink                       u64
	has_counters                    bool
	valid                           bool
mut:
	blocks_data              []PairedBlockRecord
	baseline_counter_deltas  []counters.CounterDelta
	candidate_counter_deltas []counters.CounterDelta
}

pub fn run_paired(baseline Case, candidate Case, cfg PairedRunConfig) !PairedRunReport
pub fn (r &PairedRunReport) is_valid() bool
pub fn (r &PairedRunReport) block_count() int
pub fn (r &PairedRunReport) block_at(index int) !PairedBlockRecord
pub fn (r &PairedRunReport) blocks_view() []PairedBlockRecord // borrowed; never free
pub fn (r &PairedRunReport) baseline_sample_at(index int) !Sample
pub fn (r &PairedRunReport) candidate_sample_at(index int) !Sample
pub fn (r &PairedRunReport) baseline_counter_delta_at(index int) !counters.CounterDelta
pub fn (r &PairedRunReport) candidate_counter_delta_at(index int) !counters.CounterDelta
pub fn (r &PairedRunReport) copy_paired_metric_into(metric MetricKind, mut baseline_dst []f64, mut candidate_dst []f64) !int
pub fn (mut r PairedRunReport) destroy()
```

**Paired execution invariants:**
- **Fail-closed same-host parity:** validates `corpus_id` (non-empty printable
  ASCII `Label`), `seed.is_valid()`, non-`.unset` `order_policy`/`warmup_scope`/
  `env_policy`, rejects `env_policy == .allow_cross_machine` (paired blocks
  execute on a single host and monotonic clock), enforces `warmup_scope`
  agreement with `run_config.warmup_policy`, `sample_count >= 2` (and even
  under `.balanced_randomized`), clock domain parity on both cases,
  `check_environment_compatibility(..., env_policy)` (`err_environment_mismatch`),
  and `baseline.unit().compatible_with(candidate.unit())` (`err_unit_mismatch`).
- **Warmup isolation & per-slot budget:** warmup runs outside measured timers,
  hardware counter reads, and allocation tracker snapshots; warmup executions
  are never added to `blocks_data`. `max_total_duration_ns` is checked before
  every slot inside every block as well as after calibration/warmup.
- **A/A controls & hook lifecycle:** `baseline` and `candidate` may share a
  name for A/A controls (use distinct variant labels when distinguishing
  `first_variant`/`second_variant` in logs). If both cases use `.once_per_run`
  hooks, `setup` and `teardown` are invoked once per case argument.
- **Drift reduction, not immunity:** balanced randomized `AB`/`BA` blocks
  cancel purely linear time drift on mean paired differences and reduce
  order/thermal bias, without claiming immunity to non-stationary OS scheduling
  jitter or bursty background load. Derive distinct child seeds via
  `seed.derive(...)` when feeding both `run_paired` and `compare_paired_ratios`.
- **Ownership, overlap check & cleanup:** `PairedRunReport` is a single-owner
  container with idempotent `destroy()`. `copy_paired_metric_into` rejects
  overlapping `baseline_dst` / `candidate_dst` backing buffers
  (`err_invalid_config`) and validates all samples before writing. If
  `candidate` setup fails after `baseline` setup succeeded under `.once_per_run`,
  `baseline.teardown` still executes via `defer`.
