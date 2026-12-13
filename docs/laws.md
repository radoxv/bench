# Mathematical Laws & Independent Oracles — `radoxv/bench`

Every module pairs unit/boundary tests (`<mod>_test.v`) with a deterministic
law and independent-oracle suite (`<mod>_laws_test.v`) driven by explicit
`check.Seed` seeds. Oracles compute expected values independently from the
implementation under test.

## 1. `bench.counters` (`counters/counters_laws_test.v`)

| Law / Property | Independent Oracle / Statement | Domain & Boundaries |
| --- | --- | --- |
| **Width wraparound modular identity** | For all widths `w in 1..64` and `start, end < 2^w`: under `.single_wrap`, `delta == (end - start) mod 2^w`, `wrapped == (end < start)`, and `(start + delta) mod 2^w == end`. | Full boundary check at `w = 1, 8, 32, 40, 48, 64`, `0`, `2^w - 1`, `max_u64`. |
| **Reject-backward monotonicity** | Under `.reject_backward`, `end >= start => delta == end - start, wrapped == false`; `end < start => err_counter_overflow`. | All widths `1..64`. |
| **Multiplexing scaling conservation** | Decided strictly by integer times (`0 < run_d < en_d`), never rounded `f64` coverage: `scaled_delta ~= f64(raw_delta) * (f64(en_d) / f64(run_d))`, `availability == .multiplexed`; `0 < run_d == en_d` yields `.available` with exact `raw()`; `run_d == 0` (including BOTH `(0, 0)` and `(en_d > 0, 0)`) MUST yield `.unavailable`. | Tested at `(0,0)`, `(0,1)`, `(1,0)`, `(1,1)`, non-integral scales, `raw = 2^53 + 1`, and `en_d = max_u64, run_d = max_u64 - 1`. |
| **Missing != 0 invariant** | Any `.permission_denied`, `.unsupported`, or `.unavailable` entry produces `has_value() == false`, `value() == none`, `raw() == none`. | Verified across all failure statuses and disabled `AllocSnapshot`. |
| **Allocation conservation** | Over arbitrary sequences of `record_alloc(b)` and valid `record_free(b)`: `live_bytes == bytes_allocated - bytes_freed`, `peak_live_bytes >= live_bytes`, and rejected overflows/underflows leave tracker state bitwise unchanged (error atomicity). | Verified via seeded `check.run_property` / stateful sequences. |
| **Process memory bounded I/O & delta antisymmetry** | `read_proc_status_bounded` accepts `M - 1` and exact `M` payloads (including arbitrary short reads and last line without `\n`) and rejects `M + 1` truncation as `.unavailable`; `diff_process_memory(a, b)` is antisymmetric (`delta(a, b) == -delta(b, a)`) with `delta(a, a) == 0` and rejects backend mismatches and `i64` overflows. | `counters/rss_test.v` with deterministic mock short-read chunks and seeded snapshots. |
| **Allocator telemetry conservation & rollback invariance** | Over seeded alloc/release sequences against a real `memory.Allocator`, `diff_allocator` matches independent cumulative payload/backing/live/peak oracles exactly; rolled-back failed allocations produce 0 deltas; saturated `counters_overflowed` yields `.unavailable` and counter regressions fail closed. | `counters/alloc_telemetry_test.v` (allocator-scoped coverage). |

## 2. `bench.analysis` (`analysis/analysis_laws_test.v`)

| Law / Property | Independent Oracle / Statement | Domain & Boundaries |
| --- | --- | --- |
| **Order-statistic monotonicity & bounds** | `min <= p05 <= p25 <= p50 <= p75 <= p90 <= p95 <= p99 <= p999 <= max` for every finite sample set under both `.nearest_rank` and `.linear_r7`. | `n >= 1`, including constant arrays, ties, negative values, and skewed latencies. |
| **Permutation invariance** | Shuffling `samples` via a seeded Fisher-Yates permutation leaves all quantiles, min, max, IQR, MAD, and outlier counts identical, and mean/variance within tight `check.numerics` ULP/relative bounds. | Pinned `check.Seed` permutations. |
| **Affine equivariance** | For `y_i = a * x_i + b` (`a > 0`): `mean(y) ~= a*mean(x)+b`, `median(y) ~= a*median(x)+b`, `std_dev(y) ~= a*std_dev(x)`, `iqr(y) ~= a*iqr(x)`, `mad(y) ~= a*mad(x)`. | Verified against `check.numerics.compare`. |
| **Student-t CDF & critical-value inverse** | `student_t_cdf(0, df) == 0.5`; symmetry `cdf(-t, df) == 1 - cdf(t, df)`; closed-form oracle for `df = 1` (Cauchy: `0.5 + atan(t)/pi`) and `df = 2` (`0.5 + t / (2*sqrt(2 + t^2))`); round-trip `cdf(student_t_critical(p, df), df) ~= p`. | Exact closed forms (`df = 1, 2`) + tabulated values (`df = 5, 10, 30, 1000`). |
| **Welch t-test symmetry & null calibration** | Swapping `(A, B)` negates `t`, preserves `df` and `p_value`; identical samples yield `t == 0, p_value == 1`. | Checked against direct independent formula. |
| **Mann-Whitney U & Cliff's delta exact oracle** | `O((n+m) log(n+m))` implementation matches an independent `O(n*m)` brute-force pairwise oracle for candidate-vs-baseline `U = #(cand > base) + 0.5*#(cand == base)`, `cliffs_delta = 2*U/(n*m) - 1 in [-1, 1]`, and tie-corrected `z`/`p`; swapping `(A, B)` negates `cliffs_delta` and maps `U -> n*m - U`. | Verified across randomized tied, all-tied (`p = 1.0`, `delta = 0.0`), small exact DP, and untied samples (`n, m <= 40`). |
| **Bootstrap reproducibility & with-replacement variance** | Identical `check.Seed` yields bit-identical `ConfidenceInterval` and `ComparisonStats`. Non-constant samples yield non-zero CI width (falsifying permutation-without-replacement bugs). Swapping `.lower_is_better` <-> `.higher_is_better` flips `.improved` <-> `.regressed` and inverts `speedup`. | Verified across `.median` and `.mean` estimators plus golden draw fixtures. |
| **CI bracket invariant** | For every valid `ConfidenceInterval`, `lower <= upper`; for symmetric Student-t CI, `lower <= estimate <= upper` and `(lower + upper) / 2 ~= estimate`. | Checked over randomized positive and signed distributions. |

## 3. Root `bench` (`bench_laws_test.v`)

| Law / Property | Independent Oracle / Statement | Domain & Boundaries |
| --- | --- | --- |
| **Black-box value identity** | `black_box_u64(x) == x`, `black_box_i64(x) == x`, `black_box_f64(x)` preserves exact IEEE 754 bit pattern (including `-0.0` and `NaN` payloads), `black_box_ptr(p) == p`. | Exhaustive boundary values + seeded samples. |
| **Linear timing scaling law** | Under deterministic `base.clock.ManualClock` advancing `T` ns per op with `k` ops/iter and `m` iters/sample: `raw_elapsed_ns == m * k * T`, `ns_per_op() == f64(T)`, `ns_per_iter() == f64(k * T)`, `ops_per_sec() == 1e9 / f64(T)` (for `T > 0`). | Verified across multiple `ops_per_iter`, `iters_per_sample`, and `overhead_policy` modes. |
| **Environment equivalence relation** | `.strict_identical` is reflexive and symmetric; perturbing any single field (arch, ISA bit, core count, cache line, OS, toolchain, `MemoryMode`, build profile, clock kind, machine tag) fails compatibility. | All 10 environment dimensions tested individually. |
| **Quality equivalence gating** | Under `.require_digest_match`, identical timing with differing `output_digest` NEVER yields `.improved` or `.regressed`; under `.require_score_within_tol`, score delta exceeding `check.numerics.Tolerance` is rejected or marked `.inconclusive` per `MismatchPolicy`. | Both `.fail_error` and `.mark_inconclusive` policies. |

## 4. `bench.baseline` (`baseline/baseline_laws_test.v`)

| Law / Property | Independent Oracle / Statement | Domain & Boundaries |
| --- | --- | --- |
| **Binary wire round-trip & golden vector** | For any valid `Baseline` (`.summary_only` and `.summary_and_samples`), `decode(encode_into(b))` reproduces all metadata, `Environment`, `RunProtocol`, `FunctionalUnit`, `Timestamp`, `DistributionSummary`, `QualityObservation`, and exact IEEE 754 sample bits; live `bench.compare` matches `baseline.compare_against_baseline` across all supported metrics; CRC32C matches Castagnoli standard vector (`"123456789" -> 0xe3069283`). | Tested with pinned seeds across varied labels, offsets, and sample counts, plus independently constructed wire frames and valid-CRC semantic negatives. |
| **Single-bit corruption detection** | Flipping any single bit in the encoded `RBNCH001` frame (header, payload, or trailing CRC32C) causes `decode` to fail closed (`err_corrupt_baseline`, `err_unsupported_version`, or `err_checksum_mismatch`). | Exhaustive byte-sweep corruption test across an entire encoded baseline frame. |
| **Canonical deterministic RFC 8259 JSON formatting** | `format_json_into` and `format_regression_json_into` produce valid RFC 8259 JSON parsed independently via `x.json2` (including escaped `"` / `\` in 64-byte labels, `null` for missing metrics, and `"0x..."` hex digests), repeat byte-identically, and leave `dst` untouched on `err_buffer_too_small`. | Checked at boundary `required_len - 1` and `required_len` with maximal escaped labels. |
