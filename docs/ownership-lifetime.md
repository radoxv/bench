# Ownership, Lifetime (`-gc none`), and Error Atomicity — `radoxv/bench`

This document specifies the memory ownership, lifecycle, concurrency boundary,
and error-atomicity invariants of `radoxv/bench` under both **V default GC**
and **`-gc none`** (verified at **0 leaks** under Linux GCC ASan/LSan/UBSan via
`make lsan`).

Because V does not provide static borrow checking or automatic RAII
destructors, `radoxv/bench` enforces deterministic lifetimes via pure value
structs with inline fixed-width labels (`Label`), pre-allocated flat sample
buffers, single-owner heap/FD handles with idempotent `destroy()` / `close()`,
plain function pointers + borrowed `voidptr` (zero capturing closures or
interface boxing), and static-literal `StructuredError` messages (released via
`base.errors.destroy_error(err)` under `-gc none`).

---

## 1. Ownership & Concurrency Matrix

| Category | Public types | Thread-safety | Cleanup under `-gc none` | Copy / sharing rule |
| --- | --- | --- | --- | --- |
| **Pure value (0 heap)** | `Label`, `Environment`, `EnvironmentConfig`, `EnvironmentSpec`, `EnvCompatibilityReport`, `FunctionalUnit`, `QualityObservation`, `RunProtocol`, `CompareSeries`, `CaseConfig`, `Case`, `Bencher`, `Sample`, `RunConfig`, `PairedRunConfig`, `PairedBlockRecord`, `BenchCompareConfig`, `RegressionReport`, `counters.CounterSpec`, `counters.CounterReadRaw`, `counters.CounterSetConfig`, `counters.CounterEntry`, `counters.CounterSnapshot`, `counters.CounterDeltaEntry`, `counters.CounterDelta`, `counters.AllocTracker`, `counters.AllocSnapshot`, `counters.AllocDelta`, `counters.BudgetGaugeSnapshot`, `counters.BudgetGaugeDelta`, `analysis.SummaryConfig`, `analysis.DistributionSummary`, `analysis.ConfidenceInterval`, `analysis.CompareConfig`, `analysis.WelchTestResult`, `analysis.MannWhitneyResult`, `analysis.ComparisonStats`, `analysis.PairedRatioConfig`, `analysis.PairedRatioResult`, `analysis.HolmConfig`, `analysis.HolmEntry`, `analysis.HolmSummary` | Value / externally synchronized (no shared mutable state) | None | Freely copyable except `AllocTracker` (single-owner by contract; pass by `&` / `mut` — never fork copies of a live tracker; `reset()` rotates `epoch` so stale snapshots fail `diff_alloc`) |
| **Borrowed non-owning view** | `RunReport.samples_view()`, `PairedRunReport.blocks_view()`, `baseline.Baseline.ns_per_op_view()`, `baseline.Baseline.alloc_bytes_view()` | Valid only while owning `RunReport`, `PairedRunReport`, or `Baseline` is live and not destroyed | Never free borrowed views | Do not outlive owner |
| **Single-owner resource handle (OS FDs / custom provider)** | `counters.CounterSet` | Single owner (externally synchronized) | Call `close()` or `destroy()` idempotently | Single owner only; never copy or double-close |
| **Single-owner heap container** | `bench.RunReport`, `bench.PairedRunReport`, `baseline.Baseline` | Single owner (externally synchronized) | Call `destroy()` idempotently | Single owner only; never destroy shallow copies |

---

## 2. Single-Owner Resource Lifecycle & Cleanup Guarantees

1. **`counters.CounterSet`:**
   - `open(cfg)` opens OS `perf_event_open(2)` file descriptors on Linux (or
     invokes `custom_open` on `.custom_provider`).
   - Under `OpenPolicy.require_all`, if opening counter `k` fails, `open()`
     immediately closes all previously opened descriptors `0..k-1` before
     returning the error (zero FD leaks on partial failure).
   - `close()` / `destroy()` closes every open FD (setting slots to `-1`),
     invokes `custom_close` once per opened custom counter, marks `closed = true`,
     and is safe to invoke multiple times or on zero-value `CounterSet{}`.
   - Calling `read()` on a closed or zero-value `CounterSet` fails closed with
     `err_closed` / `err_uninitialized`.
2. **`bench.RunReport`:**
   - Pre-allocates `[]Sample{cap: cfg.sample_count}` once after validating
     `memory.check_array_metadata_cap`, eliminating growth reallocations under
     `-gc none`.
   - Any failure during warmup, setup, workload execution, clock validation, or
     summary computation runs `teardown` (when `setup` succeeded) and frees all
     partially allocated `Sample` / scratch buffers via `defer` before
     returning the error.
   - `destroy()` frees `samples_data` and zeroes `RunReport` idempotently.
3. **`baseline.Baseline`:**
   - Pre-allocates owned `[]f64` sample slices (`ns_per_op_samples`,
     `alloc_bytes_samples`) with exact `cap` when `StoragePolicy == .summary_and_samples`
     (0 heap allocations when `.summary_only`).
   - `decode(data)` validates header, exact byte length, and Castagnoli CRC32C
     **before** allocating sample slices; any decode error after allocation
     frees all slices via `defer` (`mut ok := false; defer { if !ok { ... } }`).
   - `save_file` and `load_file` free all temporary path/read/encode buffers
     deterministically before returning.
   - `destroy()` frees owned slices and zeroes `Baseline` idempotently.
4. **Borrowed pointers in `RunConfig` & `Case`:**
   - `RunConfig.clock` (`base.context.MonotonicClockRef`), `RunConfig.counter_set`,
     `RunConfig.alloc_tracker`, and `Case.user_data` are borrowed strictly for
     the synchronous duration of `bench.run(case, cfg)`. `RunReport` never
     retains any of those pointers after `bench.run` returns.
   - `bench.run` runs synchronously on the calling thread and spawns zero
     background threads.

---

## 3. Inline Fixed-Width Labels (Zero String Churn)

`Label` (`[64]u8` + `u8 len`) stores case names, unit labels, OS labels,
toolchain labels, and machine tags inline inside value structs. That eliminates
heap string cloning, shallow-copy UAF hazards, and per-string `free()` chains
across `Environment`, `FunctionalUnit`, `Case`, `Sample`, `RunReport`,
`RegressionReport`, and `Baseline`.

Formatting APIs (`Label.format_into`, `baseline.format_json_into`,
`baseline.format_regression_json_into`, `baseline.format_text_into`) write into
caller-supplied `mut dst []u8` buffers without implicit allocation and fail
closed with `err_buffer_too_small` if `dst.len` is insufficient.

---

## 4. Error Handling & Error Atomicity

- Every returned `IError` is created via `base.errors.new_literal(...)` (static
  ASCII literal message; caller releases the boxed `IError` via
  `base.errors.destroy_error(err)` under `-gc none`).
- Rejected operations leave live state untouched (note: side effects inside
  arbitrary caller callbacks such as `setup`, `func`, or manual clock advances
  cannot be rolled back by the harness; acquired internal resources and
  `teardown` hooks are cleaned up via `defer`):
  - `AllocTracker.record_alloc` and `record_free` check `u64` overflow and
    `bytes <= live_bytes` before mutating any field.
  - `CounterSet.open` rolls back all already-opened FDs if `.require_all` fails.
  - `analysis.quantiles_into`, `analysis.classify_outliers_into`,
    `analysis.holm_bonferroni_into`, and
    `analysis.holm_bonferroni_with_effects_into` validate config, finite inputs,
    lengths, non-overlapping destination buffers (where applicable), and
    `dst.len` (`err_buffer_too_small`) before writing to `dst`.
  - `RunReport.copy_metric_into` and `PairedRunReport.copy_paired_metric_into`
    validate all samples, destination lengths, and non-overlapping buffers before
    writing to caller destinations.
  - `baseline.encode_into` and `format_*_into` preflight required length and
    validity before writing any byte to `dst`.
  - `bench.run` and `bench.run_paired` validate `Case`, config, clock
    validity/domain, same-host environment/unit parity, and attached handles
    before invoking `setup`, `func`, or reading `CounterSet`.
