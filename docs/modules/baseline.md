# Module Specification — `bench.baseline`

**Import:** `import bench.baseline`
**Layer:** 2 (depends on `bench`, `bench.counters`, `bench.analysis`, `base.{clock,errors,realtime}`, `kernels.{bits,cpu,units}`, `math`, `memory`)
**Files:** `baseline/baseline.v`, `baseline/format.v`, `baseline/baseline_io.h`

## 1. Constants & Local Error Codes (`50300..50399`)

```v
pub const wire_magic = 'RBNCH001'
pub const schema_version = u16(1)
pub const max_baseline_samples = 25_000
pub const max_baseline_frame_bytes = 4 * 1024 * 1024 // 4 MiB ceiling

pub const err_invalid_config = 50301      // .invalid_input
pub const err_uninitialized = 50302       // .invalid_input
pub const err_corrupt_baseline = 50303    // .corrupt
pub const err_unsupported_version = 50304 // .unsupported
pub const err_checksum_mismatch = 50305   // .corrupt
pub const err_buffer_too_small = 50306    // .invalid_input
pub const err_io_failed = 50307           // .unavailable
pub const err_limit_exceeded = 50308      // .limit_exceeded
pub const err_missing_samples = 50309     // .unavailable
```

## 2. Versioned Baseline Container & Binary Codec (`baseline.v`)

```v
pub enum StoragePolicy {
	unset
	summary_only
	summary_and_samples
}

pub struct Baseline {
pub:
	schema_ver                  u16
	storage_policy              StoragePolicy
	recorded_at                 clock.Timestamp
	case_name                   bench.Label
	env                         bench.Environment
	unit                        bench.FunctionalUnit
	protocol                    bench.RunProtocol
	warmup_iters_executed       u64
	calibrated_iters_per_sample u64
	overhead_per_sample_ns      u64
	has_overhead                bool
	total_elapsed_ns            u64
	ns_per_op_summary           analysis.DistributionSummary
	alloc_bytes_per_op_summary  analysis.DistributionSummary
	quality                     bench.QualityObservation
	work_sink                   u64
	valid                       bool
mut:
	ns_per_op_samples   []f64
	alloc_bytes_samples []f64
	has_alloc_samples   bool
}

pub fn from_report(report &bench.RunReport, recorded_at clock.Timestamp, policy StoragePolicy) !Baseline
pub fn (b &Baseline) is_valid() bool
pub fn (b &Baseline) has_samples() bool
pub fn (b &Baseline) sample_count() int
pub fn (b &Baseline) ns_per_op_view() []f64     // borrowed; never free
pub fn (b &Baseline) alloc_bytes_view() []f64   // borrowed; never free
pub fn (b &Baseline) encoded_size() !int
pub fn (b &Baseline) encode_into(mut dst []u8) !int
pub fn decode(data []u8) !Baseline
pub fn save_file(path string, b &Baseline) !
pub fn load_file(path string) !Baseline
pub fn compare_against_baseline(base &Baseline, candidate &bench.RunReport, cfg bench.BenchCompareConfig) !bench.RegressionReport
pub fn (mut b Baseline) destroy()
```

### Wire Framing (`RBNCH001`, Little-Endian, Schema Version 1)

`from_report` and `Baseline.is_valid()` reject unset or unknown run policies.
`encode_into` checks validity and wire constraints before writing, including
the distribution summaries and their consistency with stored samples. The
wire format is unchanged.

Header (18 bytes fixed):
- Offset `0..8`: `magic` (`'R','B','N','C','H','0','0','1'`)
- Offset `8..10`: `schema_version` (`u16` LE == `1`; other -> `err_unsupported_version`)
- Offset `10..14`: `flags` (`u32` LE, bits `0..16` assigned below; bits `17..31` MUST be `0`, else `err_corrupt_baseline`):
  - bit 0: `has_samples` (`StoragePolicy.summary_and_samples`)
  - bit 1: `has_alloc_summary`
  - bit 2: `has_alloc_samples` (requires bit 0 AND bit 1)
  - bit 3: `has_overhead`
  - bit 4: `has_bytes`
  - bit 5: `physical_known`
  - bit 6: `uniform_known`
  - bit 7: `is_uniform` (requires bit 6)
  - bit 8: `cache_line_known`
  - bit 9: `l1d_known`
  - bit 10: `l2_known`
  - bit 11: `l3_known`
  - bit 12: `is_little_endian`
  - bit 13: `quality_checked`
  - bit 14: `quality_passed` (requires bit 13)
  - bit 15: `quality_has_digest`
  - bit 16: `quality_has_score`
- Offset `14..18`: `payload_len` (`u32` LE); `data.len` MUST equal `18 + payload_len + 4` and `<= max_baseline_frame_bytes` (zero trailing bytes!).

Body (exact sequential LE fields):
1. `recorded_at`: `sec i64`, `nsec i32`, `off_m i32`, `off_k u8`, `fdig u8`, `src u8` (19 bytes)
2. `case_name`: `u8 len` + `len` printable ASCII bytes (`1..64`)
3. `Environment`: `arch u8`, `cpu_feature_bits u64`, `logical_cores u32`,
   `physical_cores u32`, `cache_line_bytes u32`, `l1d_bytes u64`, `l2_bytes u64`,
   `l3_bytes u64`, `pointer_bits u8`, `memory_mode u8`, `build_profile u8`,
   `clock_kind u8`, followed by length-prefixed `os_label`, `toolchain_label`,
   `machine_tag` (`u8 len` + bytes)
4. `RunProtocol`: 6 `u8` enum tags (`warmup`, `batch`, `overhead`, `quality`,
   `counter`, `alloc`)
5. `FunctionalUnit`: `ops_per_iter u64`, `bytes_per_iter u64`, 8 `i8` dimension
   exponents, `scale f64`, `offset f64`, length-prefixed `unit_label`
6. Run counters: `warmup_iters u64`, `calibrated_iters u64`, `overhead_ns u64`,
   `total_elapsed_ns u64`, `work_sink u64`
7. `QualityObservation`: `output_digest u64`, `score f64`
8. `ns_per_op_summary`: `count u32`, `quantile_method u8`, `outlier_policy u8`,
   `summary_flags u8` (bit 0 = `has_dispersion`, bit 1 = `cv_valid`; bits 2..7 = 0),
   19 `f64` values (`min`, `max`, `mean`, `variance`, `std_dev`, `std_err`,
   `trimmed_mean`, `trim_fraction`, `p05`, `p25`, `p50`, `p75`, `p90`, `p95`,
   `p99`, `p999`, `iqr`, `mad`, `cv`), 5 `u32` outlier counts
   (`low_mild`, `low_severe`, `high_mild`, `high_severe`, `total`)
9. Optional `alloc_bytes_per_op_summary` (identical layout when `has_alloc_summary`)
10. Optional sample arrays (when `has_samples`): `sample_count u32` (must equal
    `ns_per_op_summary.count` and `<= max_baseline_samples`), followed by
    `sample_count` IEEE 754 LE `f64` `ns_per_op` values (`>= 0.0`, finite), and
    if `has_alloc_samples`, `sample_count` IEEE 754 LE `f64` `alloc_bytes_per_op`
    values (`>= 0.0`, finite).

Trailer (4 bytes): `crc32c u32` LE computed via `kernels.bits.crc32c(...)` over
`data[0 .. data.len - 4]`.

**Hard invariants:**
- `decode` checks minimum length, magic, schema version, frame cap, exact total
  length, and CRC32C **before** parsing body fields or allocating sample slices.
- Semantic validation on `decode` rejects unknown flag bits, invalid enums,
  non-finite/negative samples, `min > p05 > ... > max` quantile inversions,
  `outlier` count mismatches (`sum != total` or `total > count`), `count == 0`,
  or unconsumed trailing body bytes (`err_corrupt_baseline`).
- `compare_against_baseline` requires `base.has_samples()` (`err_missing_samples`
  on `.summary_only`), constructs a `bench.CompareSeries` using the exact same
  metric normalization (`ns_per_op`, `ops_per_sec = 1e9 / ns_per_op`,
  `bytes_per_sec = ops_per_sec * bytes_per_op`, `alloc_bytes_per_op`), and
  delegates directly to `bench.compare_series(...)`.
- `save_file` validates `path != ''` (no interior NULs, and basename does not
  start with the reserved `.rbnch-tmp.` staging prefix) and `b.is_valid()`,
  creates missing parent directories recursively (Linux and Windows portable via
  `baseline/baseline_io.h`), writes the full frame into an exclusively created
  same-directory staging file (`.rbnch-tmp.<hex_pid>.<hex_seq>.<hex_attempt>`,
  `O_CREAT | O_EXCL` on POSIX / `CREATE_NEW` on Windows, retrying on collisions
  and keeping the staging basename short for `NAME_MAX = 255` targets), and
  atomically replaces `path` (`rename` on POSIX, `MoveFileExA` on Windows),
  removing its staging file on failure and releasing all temporary buffers
  without leaks under `-gc none`.

## 3. Canonical Deterministic Formatting (`format.v`)

Zero-heap-allocation formatting into caller-supplied byte slices
(`err_buffer_too_small` with `dst` untouched when undersized).
- Produces valid RFC 8259 JSON with full string escaping (`"`, `\`, control
  chars), exact allocation-free RFC3339 `recorded_at` formatting (rejecting
  years outside `0000..9999`), `-0.0` normalized to `0`, `u64` digests rendered
  as `"0x<16-hex>"` strings (never losing precision past `2^53`), and explicit
  JSON `null` for every unavailable/absent optional field (`variance`/`std_dev`
  on singletons, `rel_change`/`speedup` on zero baseline, absent quality
  score/digest, disabled alloc summary, and unexecuted `welch` / `mann_whitney`
  tests in `format_regression_json_into`).
- Preflights total output length before writing any byte to `dst` (strict error
  atomicity).

```v
pub fn format_json_into(b &Baseline, mut dst []u8) !int
pub fn format_regression_json_into(rep &bench.RegressionReport, mut dst []u8) !int
pub fn format_text_into(b &Baseline, mut dst []u8) !int
```
