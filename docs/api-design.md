# API Design Guidelines — `radoxv/bench`

Design rules and review checklist for public APIs in `radoxv/bench` following
**V Design Standard 0.2**. Approved behavioural guarantees live in
`.drift/contracts/bench-*.toml`; this document records the conventions governing
every public symbol across the four modules.

## 1. Core Principles

1. **Native first and progressive dogfooding.** Reuse V's native `[]T`, `?T`,
   `!T`, `IError`, and `time.Duration` alongside `base.errors`, `base.clock`,
   `base.context`, `base.realtime`, `base.resources`, `memory`, `kernels.cpu`,
   `kernels.stats`, `kernels.units`, `kernels.random`, `kernels.bits`, `check`,
   and `check.numerics`. Never duplicate lower-layer types or force a global
   benchmark runner registry.
2. **Concrete types before interfaces.** Prefer concrete value structs and
   plain function pointers + borrowed `voidptr` (`BenchFn`, `SetupFn`,
   `TeardownFn`, `QualityFn`, `CustomOpenFn`, `CustomReadFn`, `CustomCloseFn`)
   so both GC default and `-gc none` achieve 0 interface-boxing leaks.
3. **Strict mechanism vs policy separation.** Never embed hidden defaults,
   implicit global RNGs, hidden warmup/iteration counts, or universal
   regression thresholds (such as silent 5% cutoffs). Warmup, batching,
   overhead calibration, quantile formulas, outlier rules, confidence levels,
   `alpha`, practical effect thresholds, environment compatibility, and quality
   equivalence are explicit caller inputs.
4. **Fail-closed zero values and `.unset` enums.** Struct zero values
   (`Struct{}`) and `.unset` enum discriminants fail closed on every
   `!`-returning operation. Read-only predicates (`is_valid`, `len`) safely
   return zero/false; `destroy()` / `close()` is an idempotent no-op on zero
   values.
5. **Missing data != 0.** Unavailable/unsupported/permission-denied performance
   counters, unscheduled multiplexed counters (`running == 0`), disabled
   allocation trackers, unconfigured byte denominators, and zero-elapsed
   intervals return explicit unavailability (`none` or `err_metric_unavailable` /
   `CounterAvailability`), never `0` or `+Inf`.
6. **Inline labels and `*_into` slice discipline.** Identifiers use inline
   `Label` (`[64]u8` + `u8 len`) to avoid heap string churn. Formatting and
   serialization APIs (`format_into`, `encode_into`, `format_json_into`,
   `format_regression_json_into`, `format_text_into`, `copy_ns_per_op_into`,
   `classify_outliers_into`) write into caller-supplied buffers and fail closed
   with `err_buffer_too_small` if undersized.
7. **Error atomicity.** Rejected calls validate preconditions upfront and leave
   live state, counters, trackers, and caller buffers untouched.
8. **Acyclic Phase-04 DAG.** Only `radoxv/base`, `radoxv/memory`,
   `radoxv/kernels`, `radoxv/check`, and audited V `vlib` may be imported
   directly in production (`make check-imports`).

## 2. Public Naming Conventions

English identifiers: `snake_case` for functions/fields and `PascalCase` for
types. No filler suffixes (`Manager`, `Helper`, `Service`, `Base`, `Impl`).

| Verb / Name | Meaning | Avoid using for |
| --- | --- | --- |
| `new_*` | Validate inputs and construct a local value/container | Hidden threads, global registries, or OS I/O |
| `open` / `close` | Acquire / release OS perf handles or custom counter sessions | Pure in-memory allocation |
| `capture_*` / `synthetic_*` | Probe host environment vs construct deterministic environment | Silently mixing host probes with test overrides |
| `run` | Execute a bounded warmup + measured benchmark case | Implicitly persisting baselines or mutating globals |
| `compare` / `compare_samples` / `compare_against_baseline` | Evaluate statistical and practical differences with explicit gates | Universal hard-coded regression thresholds |
| `summarize` | Compute `DistributionSummary` over finite observations | Dropping outliers silently |
| `read` / `snapshot` / `diff` | Capture point-in-time counter or allocation state and compute checked deltas | Fabricating `0` for unavailable metrics |
| `encode_into` / `decode` | Deterministic CRC32C-framed binary codec | Silent schema upgrades or ignoring trailing bytes |
| `save_file` / `load_file` | Explicit file-backed baseline I/O | Implicit cache directories |
| `format_*_into` / `copy_*_into` | Write into caller-provided buffer without reallocation | Implicit allocation or silent truncation |
| `black_box_*` / `clobber_memory` | C compiler DCE barrier | Claiming hardware speculation barrier |
| `destroy` | Release owned resources idempotently (`-gc none`) | Partial cleanup leaving dangling pointers |

## 3. Absence, Errors, and Codes

- Use `?T` only for ordinary absence (`CounterSnapshot.find`, `CounterDelta.find`,
  `CounterDeltaEntry.value`, `CounterDeltaEntry.raw`).
- Use `!(T, bool)` when a non-error flag accompanies a fallible computation
  (`counters.diff_counter_width` returning `(u64, bool)` for `(delta, wrapped)`).
- Use disjoint local integer error codes (`50000..50399`) paired with canonical
  `base.errors.Code` categories via `errors.new_literal(...)`. Control flow,
  tests, and DRIFT contracts inspect numeric codes and categories, never
  diagnostic prose.

## 4. API Review Checklist

- [ ] Native V/`vlib` + `base`/`memory`/`kernels`/`check` reused first.
- [ ] Zero values, `.unset` policies, budgets, quantiles, confidence levels, and thresholds fail closed without partial mutation.
- [ ] Missing/unavailable metrics are represented explicitly (`missing != 0`).
- [ ] Environment compatibility, functional unit compatibility, and equivalent quality are gated explicitly before declaring improvement or regression.
- [ ] Ownership and `-gc none` cleanup verified by `make lsan` (0 leaks) and `make lint` (0 diagnostics).
- [ ] Import DAG stays acyclic (`make check-imports`) with zero forbidden dependencies.
- [ ] Module docs, mathematical law suites with independent oracles, and DRIFT contracts stay aligned.
