# Module Specification — `bench.analysis`

**Import:** `import bench.analysis`
**Layer:** 0 (depends only on `base.errors`, `check`, `check.numerics`, `kernels`, `kernels.random`, `kernels.stats`, `kernels.units`, `math`, `memory`)
**Files:** `analysis/analysis.v`, `analysis/distribution.v`, `analysis/student_t.v`, `analysis/compare.v`

## 1. Local Error Codes (`50200..50299`)

```v
pub const max_analysis_samples = 1_000_000
pub const max_bootstrap_resamples = 100_000
pub const max_bootstrap_work = u64(50_000_000) // cap on resamples * (n_a + n_b)

pub const err_invalid_config = 50201        // .invalid_input
pub const err_uninitialized = 50202         // .invalid_input
pub const err_empty_samples = 50203         // .invalid_input
pub const err_insufficient_samples = 50204  // .invalid_input
pub const err_nan_or_inf = 50205            // .invalid_input
pub const err_non_positive_baseline = 50206 // .invalid_input
pub const err_invalid_quantile = 50207      // .invalid_input
pub const err_invalid_confidence = 50208    // .invalid_input
pub const err_limit_exceeded = 50209        // .limit_exceeded
pub const err_overflow = 50210              // .invalid_input
pub const err_buffer_too_small = 50211      // .invalid_input
```

## 2. Descriptive Summaries & Outlier Classification (`distribution.v`)

Uses `kernels.stats.Moments` internally for numerically stable Chan/Welford
`mean`, `variance`, `std_dev`, `min`, `max` together with exact sorted order
statistics (`p05`..`p999`, `iqr`, `mad`, `trimmed_mean`). Never silently
deletes outliers. `DistributionSummary` is a pure self-contained value struct
that round-trips losslessly through `bench.baseline`.

```v
pub enum QuantileMethod {
	unset
	nearest_rank
	linear_r7
}

pub enum OutlierPolicy {
	unset
	none
	tukey_iqr      // fixed classic Tukey fences: mild 1.5*IQR, severe 3.0*IQR
	modified_z_mad // Iglewicz-Hoaglin MAD score (0.6745*|x-med|/MAD): mild >= 3.5, severe >= 5.0
}

pub enum OutlierSeverity {
	unclassified
	normal
	low_mild
	low_severe
	high_mild
	high_severe
}

pub struct SummaryConfig {
pub:
	quantile_method QuantileMethod
	outlier_policy  OutlierPolicy
	trim_fraction   f64 // 0.0 <= trim_fraction < 0.5
}

pub struct DistributionSummary {
pub:
	count                int
	min                  f64
	max                  f64
	mean                 f64
	has_dispersion       bool // true iff count >= 2; variance/std_dev/std_err unavailable on singleton
	variance             f64  // sample variance ddof=1 when has_dispersion
	std_dev              f64
	std_err              f64
	trimmed_mean         f64
	trim_fraction        f64
	p05                  f64
	p25                  f64
	p50                  f64
	p75                  f64
	p90                  f64
	p95                  f64
	p99                  f64
	p999                 f64
	iqr                  f64
	mad                  f64
	cv                   f64
	cv_valid             bool // true iff has_dispersion && mean != 0.0 && finite
	low_mild_outliers    int
	low_severe_outliers  int
	high_mild_outliers   int
	high_severe_outliers int
	total_outliers       int
	quantile_method      QuantileMethod
	outlier_policy       OutlierPolicy
	valid                bool
}

pub fn summarize(samples []f64, cfg SummaryConfig) !DistributionSummary
pub fn quantile_sorted(sorted []f64, q f64, method QuantileMethod) !f64
pub fn classify_outliers_into(samples []f64, cfg SummaryConfig, mut dst []OutlierSeverity) !int
```

**Exact boundary formulas:**
- `nearest_rank`: `q == 0.0 -> sorted[0]`; `q == 1.0 -> sorted[n - 1]`; else
  `idx = int(math.ceil(q * f64(n))) - 1` clamped to `[0, n - 1]`.
- `linear_r7`: `h = f64(n - 1) * q`, `lo = int(math.floor(h))`, `hi = int(math.ceil(h))`,
  `frac = h - f64(lo)`, `sorted[lo] + frac * (sorted[hi] - sorted[lo])`
  (using `sorted[lo] * (1.0 - frac) + sorted[hi] * frac` fallback if `hi - lo` overflows `f64`).
- `trimmed_mean`: `k = int(math.floor(trim_fraction * f64(n)))` dropped from
  each tail (ensuring `n - 2 * k >= 1`), Chan/Welford mean over `sorted[k .. n - k]`.
- `tukey_iqr`: uses `q1 = p25`, `q3 = p75`, `iqr = q3 - q1` computed via
  `cfg.quantile_method`. When `iqr == 0.0`, all values equal to `q1` are
  `.normal`, while values strictly outside are `.low_severe` / `.high_severe`.
  Otherwise: `< q1 - 3.0 * iqr` -> `.low_severe`, `< q1 - 1.5 * iqr` -> `.low_mild`,
  `> q3 + 3.0 * iqr` -> `.high_severe`, `> q3 + 1.5 * iqr` -> `.high_mild`,
  inclusive fence boundaries are `.normal`.
- `modified_z_mad`: uses `med = p50` and `mad = median(|x_i - med|)` via
  `cfg.quantile_method`. When `mad == 0.0`, values equal to `med` are `.normal`
  and values differing from `med` are `.low_severe` / `.high_severe`.
- `classify_outliers_into` validates `cfg`, finite inputs, and
  `dst.len >= samples.len` (`err_buffer_too_small`) before mutating `dst`.
- Non-finite upstream moment overflow translates to `err_overflow` (distinct
  from non-finite input `err_nan_or_inf`).

## 3. Student-t Distribution & Confidence Intervals (`student_t.v`, `compare.v`)

Uses deterministic Lanczos `lgamma` + Lentz regularized incomplete beta
$I_x(a, b)$ computing the smaller tail directly with overflow-safe scaling
($x = 1 / (1 + (t / \sqrt{\text{df}})^2)$), bounded `df in [1e-6, 1e12]`, and
bounded iterations (200). Cross-platform results are verified within tight
explicit numeric tolerances (not claimed bitwise identical across arbitrary
libm/FP contractions).

```v
pub enum CiMethod {
	unset
	bootstrap_percentile
	student_t
}

pub enum EstimatorKind {
	unset
	median
	mean
}

pub struct ConfidenceInterval {
pub:
	estimate         f64
	lower            f64
	upper            f64
	confidence_level f64
	method           CiMethod
	valid            bool
}

pub fn student_t_cdf(t f64, df f64) !f64
pub fn student_t_two_sided_p(t f64, df f64) !f64
pub fn student_t_critical(prob f64, df f64) !f64
pub fn confidence_interval(samples []f64, level f64, estimator EstimatorKind, method CiMethod, seed check.Seed, resamples int) !ConfidenceInterval
```

**Strict validation:**
- `df` must be finite in `[1e-6, 1e12]`; `prob` strictly in `(0.0, 1.0)`;
  `level` strictly in `(0.5, 1.0)`.
- For `CiMethod.student_t`: requires `estimator == .mean`, `samples.len >= 2`,
  `!seed.is_valid()`, and `resamples == 0`.
- For `CiMethod.bootstrap_percentile`: requires `samples.len >= 2`,
  `seed.is_valid()`, `100 <= resamples <= max_bootstrap_resamples`, and
  `u64(resamples) * u64(samples.len) <= max_bootstrap_work`. Draws are
  independent **with replacement** via `seed.rng()` (`next_u64` / bounded index),
  never permutation sampling.

## 4. Hypothesis Tests & Regression Comparison (`compare.v`)

Zero universal regression thresholds: caller supplies explicit `direction`,
`estimator`, `decision_rule`, `alpha` (two-sided significance level; confidence
level is `1.0 - alpha`), `min_effect_ratio`, `min_samples`, and bootstrap
parameters when required by the rule.

```v
pub enum OptimizationDirection {
	unset
	lower_is_better
	higher_is_better
}

pub enum DecisionRule {
	unset
	bootstrap_ci_and_threshold
	welch_and_threshold
	mann_whitney_and_threshold
	conservative_all
}

pub enum Verdict {
	unset
	improved
	regressed
	no_change
	inconclusive
}

pub enum InconclusiveReason {
	none
	insufficient_samples
	zero_baseline
	high_noise_ci_spans_threshold
	not_significant_no_equivalence_bound
	conflicting_signals
}

pub struct WelchTestResult {
pub:
	t_stat     f64
	has_t_stat bool // false on degenerate unequal zero-variance constants (avoids Inf)
	df         f64
	p_value    f64
	degenerate bool // true when both groups have zero variance
	valid      bool
}

pub struct MannWhitneyResult {
pub:
	u_stat       f64 // candidate-vs-baseline orientation: #(cand > base) + 0.5 * #(cand == base)
	z_stat       f64
	p_value      f64
	cliffs_delta f64 // (2 * u_stat) / (n_base * n_cand) - 1.0 in [-1.0, 1.0]
	valid        bool
}

pub struct CompareConfig {
pub:
	direction           OptimizationDirection
	estimator           EstimatorKind
	decision_rule       DecisionRule
	quantile_method     QuantileMethod
	outlier_policy      OutlierPolicy
	alpha               f64 // strictly in (0.0, 0.5); CI level is 1.0 - alpha
	min_effect_ratio    f64 // finite >= 0.0 (e.g. 0.05 = 5%)
	min_samples         int // 2..max_analysis_samples
	bootstrap_seed      check.Seed
	bootstrap_resamples int // 0 when rule forbids bootstrap; 100..max_bootstrap_resamples when required
}

pub struct ComparisonStats {
pub:
	verdict                   Verdict
	inconclusive_reason       InconclusiveReason
	direction                 OptimizationDirection
	estimator                 EstimatorKind
	confidence_level          f64 // 1.0 - alpha
	baseline_summary          DistributionSummary
	candidate_summary         DistributionSummary
	baseline_estimate         f64
	candidate_estimate        f64
	abs_diff                  f64
	rel_change                f64
	has_rel_change            bool
	speedup                   f64
	has_speedup               bool
	abs_diff_ci               ConfidenceInterval
	rel_change_ci             ConfidenceInterval
	has_rel_change_ci         bool
	undefined_bootstrap_count int
	welch                     WelchTestResult
	mann_whitney              MannWhitneyResult
	valid                     bool
}

pub fn welch_t_test(baseline []f64, candidate []f64) !WelchTestResult
pub fn mann_whitney_u(baseline []f64, candidate []f64) !MannWhitneyResult
pub fn compare_samples(baseline []f64, candidate []f64, cfg CompareConfig) !ComparisonStats
```

### Per-Rule Validation & Verdict Matrix

| `DecisionRule` | Allowed `estimator` | `bootstrap_seed` / `bootstrap_resamples` | Tests run (`valid == true`) | `.improved` / `.regressed` criterion | `.no_change` criterion | Otherwise |
| --- | --- | --- | --- | --- | --- | --- |
| `.bootstrap_ci_and_threshold` | `.median`, `.mean` | **Required** (`seed.is_valid()`, `100..max`) | Bootstrap `abs_diff_ci` + `rel_change_ci` (`welch.valid = false`, `mann_whitney.valid = false`) | Entire `(1-alpha)` `rel_change_ci` strictly past `+min_effect_ratio` (or `-min_effect_ratio`) | Entire `rel_change_ci` inside `[-min_effect_ratio, +min_effect_ratio]` (or exact 0 vs 0 constant match) | `.inconclusive` (`high_noise_ci_spans_threshold` or `zero_baseline`) |
| `.welch_and_threshold` | **`.mean` only** | **Forbidden** (`!seed.is_valid()`, `resamples == 0`) | `welch` + Welch-t difference CI (`mann_whitney.valid = false`) | `welch.p_value < alpha` AND `|rel_change| > min_effect_ratio` AND CI excludes 0 with sign agreement | Entire Welch-t relative CI inside `[-min_effect_ratio, +min_effect_ratio]` (or exact 0 vs 0 match) | `.inconclusive` (`high_noise_ci_spans_threshold` or `zero_baseline`) |
| `.mann_whitney_and_threshold` | **`.median` only** | **Forbidden** (`!seed.is_valid()`, `resamples == 0`) | `mann_whitney` (`welch.valid = false`, CIs `valid = false`) | `mann_whitney.p_value < alpha` AND `|rel_change| > min_effect_ratio` AND `cliffs_delta` agrees in sign with `abs_diff` | Exact 0 vs 0 constant match only (Mann-Whitney alone provides no equivalence CI) | `.inconclusive` (`not_significant_no_equivalence_bound`, `conflicting_signals`, or `zero_baseline`) |
| `.conservative_all` | `.median`, `.mean` | **Required** (`seed.is_valid()`, `100..max`) | Bootstrap CIs + `mann_whitney` (+ `welch` when `.mean`) | Bootstrap CI strictly past threshold AND `mann_whitney.p_value < alpha` (AND `welch.p_value < alpha` if `.mean`) with sign agreement | Entire bootstrap `rel_change_ci` inside `[-min_effect_ratio, +min_effect_ratio]` (or exact 0 vs 0 match) | `.inconclusive` (`high_noise_ci_spans_threshold`, `conflicting_signals`, or `zero_baseline`) |

**Additional statistical invariants:**
- All policy fields and finite inputs are validated **before** any
  `min_samples` early return. `samples.len < 2` returns `err_insufficient_samples`;
  `2 <= samples.len < cfg.min_samples` returns `.inconclusive` with
  `inconclusive_reason == .insufficient_samples`.
- Bootstrap splits `cfg.bootstrap_seed` via `base_seed, cand_seed := cfg.bootstrap_seed.split()!`
  so baseline and candidate resamples draw independently **with replacement**
  using two independent `kernels.random.Rng` streams.
- If any bootstrap replicate produces `boot_base <= 0.0`, `has_rel_change_ci`
  is set to `false` (`undefined_bootstrap_count > 0`) rather than silently
  dropping or redrawing replicates, yielding `.inconclusive` (`.zero_baseline`).
- When `baseline_estimate == 0.0 && candidate_estimate == 0.0` AND all samples
  in both groups are `0.0`, `abs_diff == 0.0` with `has_rel_change == false`,
  `has_speedup == false`, and verdict `.no_change` (supports zero-allocation
  comparisons cleanly without fabricating `0` ratios).
- `welch_t_test` handles zero variance cleanly: `var_a == 0 && var_b == 0` sets
  `degenerate = true` (`mean_a == mean_b => t_stat = 0.0, has_t_stat = true, p_value = 1.0`;
  `mean_a != mean_b => has_t_stat = false, t_stat = 0.0, p_value = 0.0`).
- `mann_whitney_u` uses `u64` / `f64` widened intermediates, exact tie-variance
  correction, continuity-corrected two-sided normal p-value (and exact DP
  two-sided p-value when `n_base * n_cand <= 400` and zero ties), and returns
  `z_stat = 0.0, p_value = 1.0, cliffs_delta = 0.0` when all combined values
  are tied.
