# Changelog

All notable changes to `radoxv/bench` are documented in this file.

## [Unreleased]

- Add a fail-closed Linux CI gate requiring 80% line coverage per instrumented library source file.

- **Tooling:** upgrade DRIFT CLI to `0.19.0`, include all 96 `gc-none-v053` rules from `vlint 0.5.4`, and pin `radoxv/.github` workflows to `v1.0.11`.

- **Tooling (`vlint.toml`):** enable `vlint 0.3.6` rules `mem-spawn-stack-addr-leak = "error"` (`vlang/v#35004`) and `mem-uninit-voidptr-hazard = "warn"` (76/76 rules).
## 0.4.2
- **`bench.analysis` (`analysis/distribution.v`, `analysis/compare.v`):**
  eliminate 1-ULP overshoot on exact threshold comparisons (such as
  `[1.17]*15` vs `[1.2285]*2` at `min_effect_ratio = 0.05` and repeating binary
  quotients) and keep cross-rule threshold verdicts consistent via single-rounded
  three-band IEEE-754 division (`two_band_div_exact_f64`) directly onto the
  destination normal/subnormal lattice; compute upper Student-t critical values
  via the symmetric lower tail `-student_t_critical(0.5 * alpha, df)` to avoid
  complement cancellation at extreme `alpha` (`3 * 2^-53`); and eliminate
  1-ULP endpoint drift on constant samples (`[0.1, 0.1, 0.1]`) in both
  Student-t and bootstrap percentile `confidence_interval` paths.
- **`bench.baseline` (`baseline/baseline.v`):** tighten `summary_wire_error`
  in the subnormal variance/standard-error regime (stack-only exact
  `(variance, std_dev, std_err)` tuple membership across current `summarize()`
  and legacy v0.4.0 Welford orderings for `n == 2` and `n == 3` rejecting forged
  `1u` variance on `summarize([0, 2^-537])`, cross-producer tuples, and
  unattainable intermediate values while preserving genuine outputs; tightened
  `n >= 4` subnormal Popoviciu/Welford variance bound with discrete per-step
  ceiling; and exact IEEE-754 monotonicity `std_err` lattice bounds intersected
  with spread bounds rejecting forged `std_err = 5u` on `summarize([0, 2u])`
  and impossible subnormal shifts), and reject `cv_valid = false, cv = 0`
  whenever `std_dev / |mean|` is finite and computable while preserving v0.4.0
  compatibility for `mean == 0`, `count == 1`, and non-finite `cv`.
- **`bench.counters` & CI (`counters/counters_test.v`, `Makefile`,
  `.github/workflows/ci.yml`, `docs/testing.md`, `README.md`):** add
  multi-threaded `spawn` ThreadSanitizer tests exercising atomic `CounterSet`
  and `AllocTracker` ID generators under `-gc none`, add `make tsan` and
  `make check-ci`, and enable `run_tsan: true` in CI.
- **Tooling (`tools/drift/cli-version`, `vlint.toml`):** bump pinned DRIFT CLI
  version to `0.16.2` and enable `build-prod-lto-perf = "warn"` and
  `mem-unsafe-mut-alias-hazard = "error"` in `vlint.toml` (74/74 rules).

## 0.4.1
- **`bench.analysis` (`analysis/compare.v`, `analysis/distribution.v`, `analysis/student_t.v`):**
  guard `.welch_and_threshold` `abs_diff_ci` and `rel_change_ci` against
  non-finite `±Inf` bounds before marking intervals valid and drive Welch
  verdicts from the exact scaled CI difference; expose
  `CompareConfig.validate()` with positive enum allow-lists and reject
  unrepresentable tail `alpha` / `level` values (`1.0 - alpha` outside
  `(0.5, 1.0)` or `1.0 - 0.5 * alpha >= 1.0`) consistently across
  `compare_samples`, `confidence_interval`, and `compare_paired_ratios`; unify
  mean, trimmed mean, bootstrap mean draws, and two-pass exact-summed scaled
  dispersion across `summarize`, `confidence_interval`, `welch_t_test`, and
  `compare_samples` using Shewchuk exact summation (`ExactSum`) with Dekker
  106-bit mean decomposition and power-of-two scaling (permutation-invariant
  across wide cancellation spans such as `[1e36, 1e16, 1, -1e16, -1e36]`,
  grouped `3*2^51` clusters, wide bootstrap intervals `[-1e36, -1]`, subnormal
  `[2^-1074, 2^-1073]` CIs and mixed-scale comparisons, and `welch_t_test` up
  to `1e308`); eliminate `lgamma` / `1 - x` catastrophic cancellation in
  cancellation in `student_t_two_sided_p`, `student_t_cdf`, and
  `student_t_critical` at large `df` (`1e6..1e12`); and raise the
  `student_t_critical` upper bracket cap to `math.max_f64` with log-space tail
  bisection below `1e-290` (accurate down to `prob = 2^-1074`).
- **Root `bench` (`bench.v`, `bench_blackbox.h`):** validate `cfg.analysis` via
  `cfg.analysis.validate()` up front in `validate_bench_compare_config` so
  invalid analysis configs fail closed even when an earlier gate triggers under
  `mismatch_policy: .mark_inconclusive`; remove the shared non-atomic
  `bench_blackbox_sink` global in the MSVC/TCC fallback of `bench_blackbox.h`
  in favor of a stack-local volatile sink.
- **`bench.counters` (`counters/alloc.v`):** enforce endpoint conservation
  (`bytes_allocated - bytes_freed == live_bytes`, `peak_live_bytes >= live_bytes`)
  and cumulative `peak_live_bytes` monotonicity in `diff_alloc` consistently
  with `diff_allocator`.
- **`bench.baseline` (`baseline/baseline.v`, `baseline/baseline_io.h`):** use
  kernel-enforced exclusive temp file creation (`O_CREAT | O_EXCL` on POSIX,
  `CREATE_NEW` on Windows) with reserved same-directory
  `.rbnch-tmp.<hex_pid>.<hex_seq>.<hex_attempt>` staging names (rejecting
  targets using the reserved staging prefix) and atomic/lock-free sequence
  generation across GCC/Clang/MSVC/MinGW/TCC so existing `<path>.tmp` files are
  never truncated, concurrent writers never collide or alias staging files, and
  250-byte POSIX filenames stay within `NAME_MAX`; reject inconsistent summary
  dispersion/sqrt/std_err/CV/spread-bounds/IQR/outlier-policy metadata,
  warmup/calibrated-iter/overhead/alloc protocol mismatches, and invalid quality
  payloads in both `decode` and `validate_for_encode`.

## 0.4.0

- **`bench.analysis` (`analysis/analysis.v`, `analysis/distribution.v`, `analysis/compare.v`):**
  add public `quantiles_into(samples, qs, method, mut dst) !int` backed by
  recursive multi-quantile introselect (`O(N log(1 + min(K, N)) + K)` expected
  under random inputs, `O(N log(1 + N) + K)` deterministic worst-case via
  heapsort depth-limit fallback) using Bentley-McIlroy 3-way partitioning,
  Tukey's ninther pivot selection, and an adaptive cutoff to 3-way introsort
  for small `N` / dense `K`, with canonical IEEE 754 `totalOrder` on signed
  zeros (`-0.0 < +0.0`), non-mutating input slices, whole-`dst` overlap
  rejection, and error-atomic validation.
- **`bench.analysis` (`analysis/distribution.v`, `analysis/compare.v`):**
  replace full `heapsort_f64` calls on single-median hot paths
  (`compute_mad_from_samples`, `bootstrap_median_draw`, `paired_ratio_draw`,
  and point medians) with zero-allocation iterative introselect
  (`select_adjacent_pair_inplace`), replace full sorting on 2–4 quantile paths
  (`classify_outliers_into`, `confidence_interval`, `compare_samples`, and
  `compare_paired_ratios`) with multi-quantile introselect (using a bounded
  `defer`-freed rank buffer for `N > 24`), and upgrade full sorting in
  `summarize` (preserving canonical sorted-order `trimmed_mean` summation) and
  `mann_whitney_u` to 3-way `totalOrder` introsort.
- **Signed-zero ordering consistency (`bench.analysis`):** unify all sorting,
  selection, and `quantile_sorted` monotonicity checks on IEEE 754 `totalOrder`
  (`-0.0 < +0.0`). On inputs without mixed `-0.0` and `+0.0`, all outputs remain
  bit-for-bit identical to `0.3.0`; on inputs containing both `-0.0` and `+0.0`,
  quantiles and single-element `trimmed_mean` sign bits are now canonical and
  permutation-invariant (and `quantile_sorted` rejects `[+0.0, -0.0]` with
  `err_invalid_config`).
- **Verification & Contracts:** add 7 DRIFT cases for `quantiles_into`
  (including sparse `N = 80` introselect + zero-pivot path and whole-`dst`
  overlap rejection) in `.drift/contracts/bench-analysis.toml` (4 contracts /
  81 cases total), extend `analysis/analysis_laws_test.v` with an independent
  merge-sort `totalOrder` differential oracle (asserting bit-exact quantiles,
  `trimmed_mean`, `mad`, and non-zero-base heapsort fallback across 20 sizes and
  9 distributions), and exercise `quantiles_into` in `make ext-probe`.

## 0.3.0

- **Root `bench` (`runner.v`):** add randomized, balanced paired A/B block
  execution (`run_paired`, `PairedOrderPolicy`, `PairedBlockOrder`,
  `PairedWarmupScope`, `PairedRunConfig`, `PairedBlockRecord`,
  `PairedRunReport`) driven deterministically by `check.Seed`, recording block
  index, AB/BA execution order, corpus and variant identity, strictly
  separating warmup from measured timing/counters/allocations, checking
  duration budgets between every slot, enforcing same-host
  environment/unit/clock parity, and providing error-atomic,
  overlap-checked `copy_paired_metric_into` plus idempotent `destroy()`.
- **`bench.analysis` (`analysis/compare.v`, `analysis/analysis.v`):** add
  deterministic paired bootstrap ratio analysis (`compare_paired_ratios`,
  `PairedRatioEstimator`, `RatioIntervalSemantics`, `PairedRatioConfig`,
  `PairedRatioResult`) distinguishing four explicit estimands
  (`.geometric_mean_of_ratios`, `.median_of_ratios`, `.ratio_of_medians`,
  `.ratio_of_means`), using overflow-safe direct log-ratios and scaled
  compensated summation (preserving subnormal precision), unambiguously
  separating two-sided `(1 - alpha)` equal-tailed CI endpoints
  (`[q(alpha/2), q(1 - alpha/2)]`) from one-sided `(1 - alpha)` bounds
  (`q(alpha)`, `q(1 - alpha)`) with explicit `has_interval` availability, and
  failing closed on length mismatches (`err_length_mismatch = 50212`),
  non-positive samples (`err_non_positive_sample = 50213`), non-finite values,
  unrepresentable `alpha`, and intermediate overflows.
- **`bench.analysis` (`analysis/compare.v`):** add step-down Holm-Bonferroni
  multiple-testing correction (`holm_bonferroni_into`,
  `holm_bonferroni_with_effects_into`, `HolmConfig`, `HolmEntry`,
  `HolmSummary`) with zero-based `k`, stable deterministic tie handling,
  monotone cumulative maximum clamped to `1.0`, original-index restoration,
  fail-closed `p`-value validation (`err_invalid_p_value = 50214`), and
  separate practical-effect gating on signed relative changes (`rel_changes`)
  without shrinking family size `m`.
- **CI & Release:** sync ecosystem dependency pins in `.github/workflows/ci.yml`
  and enable `attach_drift_evidence: true` in `.github/workflows/release.yml`.

## 0.2.0

- **`bench.counters`:** add pure-V process memory telemetry (`counters/rss.v`:
  `MemoryBackendKind`, `ProcessMemorySnapshot`, `ProcessMemoryDelta`,
  `parse_linux_proc_status`, `read_process_memory`, `diff_process_memory`) with
  bounded `M + 1` Linux `/proc/self/status` reads, per-metric availability, and
  honest `.unsupported` reporting on non-Linux hosts.
- **`bench.counters`:** add allocator-scoped telemetry bridge over
  `memory.Allocator` (`AllocatorTelemetrySnapshot`, `AllocatorTelemetryDelta`,
  `snapshot_allocator`, `diff_allocator`) tracking `allocator_id`, `epoch`,
  cumulative payload/backing deltas, `peak_live_bytes`, and explicit
  `.unavailable` handling on `counters_overflowed`.

## 0.1.1

- Validate all six run policies before running, comparing, or persisting
  benchmark results. Direct comparisons reject invalid protocols and empty
  series, and baseline encoding rejects snapshots the decoder cannot read
  without modifying the destination buffer.

## 0.1.0

- **Root `bench`:** portable C compiler DCE barriers (`black_box_u64`,
  `black_box_i64`, `black_box_f64`, `black_box_ptr`, `black_box_bytes`,
  `clobber_memory`), `Environment` machine/toolchain fingerprinting via
  `kernels.cpu` and `base.realtime.MemoryMode`, `FunctionalUnit` via
  `kernels.units`, `QualityObservation` / equivalent-quality gating via
  `check.numerics`, explicit-policy `Case` / `Bencher` / `RunConfig` /
  `Sample` / `RunReport` harness (`bench.run`), and policy-driven
  `bench.compare`.
- **`bench.counters`:** optional hardware/OS performance counter reader
  (`CounterSet` backed by Linux `perf_event_open(2)` with explicit
  `CounterAvailability`, kernel multiplexing scaling, and deterministic custom
  provider support), width-aware counter wraparound arithmetic, and opt-in
  allocation accounting (`AllocTracker` and `base.resources.Budget` snapshots).
- **`bench.analysis`:** deterministic `DistributionSummary` combining
  `kernels.stats.Moments` with exact sorted quantiles (`nearest_rank` and
  `linear_r7`), IQR/MAD/Tukey outlier classification, exact Student-t and
  `check.Seed`-seeded bootstrap `ConfidenceInterval`, Welch's t-test,
  Mann-Whitney U with tie correction, Cliff's delta, and `compare_samples`.
- **`bench.baseline`:** versioned CRC32C-framed (`RBNCH001`) `Baseline`
  snapshot encoding/decoding via `kernels.bits`, file persistence (`save_file`,
  `load_file`), `compare_against_baseline`, and zero-leak canonical JSON/text
  formatters.
- **Verification & Governance:** acyclic Phase-04 import audit, documentation
  and Quick Start snippet check, external `VMODULES` consumer probe, Linux
  `-gc none` ASan/LSan/UBSan checks, `vlint` schema v2 policy, and 4 DRIFT
  behavioural contracts (40 cases) with vendored bridge provenance.
