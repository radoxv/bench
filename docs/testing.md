# Verification Strategy — `radoxv/bench`

Verification separates native unit and mathematical-law suites, Linux
`-gc none` ASan/LSan/UBSan and ThreadSanitizer checks, static policy linting,
documentation and import audits, external consumer probes, Windows cross-check,
and owner-controlled DRIFT contract gates.

## Verification Gates

| Command | Scope | Pass criterion |
| --- | --- | --- |
| `make check-imports` (`python3 tools/check_imports.py`) | All production `.v`, native `*_test.v`, and `examples/` | 0 import cycles, 0 forbidden dependencies (`collections`, `tasks`, `codec`, `storage`, `flow`, `query`, `observe`, `inspect`, `state`, `energy`, `simulation`, `ai`, `log`, `drift_v`), strictly allow-listed `base` + `memory` + `kernels` + `check` + audited `vlib` |
| `make check-docs` | Version parity, Markdown links, DRIFT counts, all module docs, and README Quick Start | Documentation checks pass and Quick Start compiles under `-W -gc none -check` |
| `make ext-probe` | External `VMODULES` consumer importing `bench`, `bench.counters`, `bench.analysis`, and `bench.baseline` | Compiles and **executes** cleanly under both default GC and `-gc none` + ASan/LSan/UBSan (`0` leaks) |
| `make fmt` | Root `*.v`, all 3 submodule dirs, `examples/` | 0 formatting diffs (`v fmt -verify`) |
| `make vet` | Every `.v` file across root, submodules (including `*_test.v`), and `examples/` | 0 diagnostics (empty stdout and stderr) |
| `make test` (`python3 tools/test.py`) | Every `*_test.v` + `examples/**/main.v` (GC default) | All unit, boundary, negative, file-backed, and law suites pass; examples exit 0 |
| `make lsan` | Every `*_test.v` and `examples/*/main.v` compiled under `-gc none` + GCC ASan/LSan/UBSan | **0 leaks** (`LSAN_OPTIONS=exitcode=23`), 0 ASan/UBSan/UAF/OOB findings |
| `make tsan` | `counters/` atomic ID and allocator telemetry suites (`TSAN_TESTS`) compiled under `-gc none` + GCC ThreadSanitizer (`-O1 -g -fsanitize=thread`, `setarch -R`) | **0 data races** (`TSAN_OPTIONS=halt_on_error=1`), 0 flakes |
| `make check-ci` | Full local gate (`make check`) plus `make tsan` | All verification gates and ThreadSanitizer pass |
| `make lint` | `vlint` schema v2 config and semantic rules (`gc_none = true`, `v_version` matching `.v-version`) | 0 errors and **0 warnings** |
| `make drift-check` | `.drift/` config, profile, and 4 contracts | `drift check .drift` passes with 0 findings |
| `make drift-gate` | Local development DRIFT pilot (`bridge-provenance` + `tools/drift/tests/` + fresh contract mutants) | All 4 contracts `verified` and mutants `killed` (after owner approval; release uses `bash tools/drift/run-drift.sh release`) |
| `make bridge-provenance` | `tools/drift/bridges/drift_v/PROVENANCE.sha256` | All vendored bridge SHA-256 digests match |
| `V_C_ERROR_BUG_REPORT_DISABLED=1 v -os windows -check examples/basic` | Windows target V syntax/type check (C compiler macro collisions verified by CI Windows job) | 0 errors across root, submodules, and example |

## Required Test Categories per Module

Every module pairs unit/boundary/negative tests (`<mod>_test.v`) with
deterministic mathematical-law and independent-oracle tests
(`<mod>_laws_test.v`):

1. **Fail-closed boundaries & negative inputs:** zero values (`Struct{}`),
   `.unset` policy enums, invalid labels, clock domain mismatches, backwards
   monotonic clocks, zero/negative sample counts and budgets, duplicate or
   oversized counter specs, closed `CounterSet` reads, backward/overflowing
   counters, allocation free underflow, empty or non-finite analysis inputs,
   invalid confidence/alpha/quantile/trim bounds, zero-baseline relative change,
   mismatched environments/units/qualities, corrupted CRC32C baseline frames,
   unsupported schema versions, truncated frames, trailing bytes, and
   undersized `*_into` output buffers.
2. **Independent oracles & pinned seeds:** modular wraparound identity across
   bit widths `1..64`, closed-form Student-t CDF (`df = 1, 2`) and tabulated
   critical values, brute-force `O(n*m)` Mann-Whitney U and Cliff's delta
   oracle, permutation invariance and affine equivariance checks, deterministic
   `ManualClock` linear timing scaling, and single-bit baseline frame
   corruption sweeps.
3. **File-backed portability (`baseline/`):** file tests recursively create
   parent directories under `.build/` before writing so Windows and Linux
   runners pass cleanly without pre-existing scratch paths.
4. **Manual-memory safety (`make lsan`):** every test and example (including
   failed `bench.run` teardown paths, `CounterSet` partial-open rollback,
   bootstrap scratch buffers, and baseline encode/decode/file I/O error paths)
   verified at **0 leaked bytes**.

## Epistemic Claim Boundaries

- Passing benchmark runs and statistical tests measures observed performance on
  the tested machine/toolchain/clock profile; it does **not** certify WCET,
  prove asymptotic bounds, replace physical energy meters, or guarantee absence
  of OS scheduling jitter.
- Linux `perf_event_open(2)` availability depends on kernel
  `perf_event_paranoid` and VM PMU exposure; CI and non-Linux hosts verify
  explicit `.permission_denied` / `.unsupported` honesty while deterministic
  custom counter providers exercise exact availability, multiplexing, and
  wraparound logic.
- Ordinary CI is not the protected DRIFT release gate; see `docs/governance.md`.
