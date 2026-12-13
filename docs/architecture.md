# Architecture — `radoxv/bench`

`radoxv/bench` implements the Phase-04 `bench` surface of the V6 ecosystem DAG:
explicit-policy benchmark execution, optional hardware/OS performance counters
and opt-in allocation tracking, deterministic statistical regression analysis,
and versioned CRC32C-protected baselines. It depends **exclusively** on
`radoxv/base` (`v0.2.2`), `radoxv/memory` (`v0.1.0`), `radoxv/kernels`
(`v0.2.0`), and `radoxv/check` (`v0.1.0`) (with permitted lower transitive
layers `radoxv/collections` and `radoxv/tasks`) plus audited V `vlib` and
OS/C ABI, with zero cycles.

## 1. Repository Layout

Root-level V module layout (`v.mod` with `name: 'bench'` at repository root
alongside `bench.v` and three submodule directories) guarantees identical
import paths (`import bench`, `import bench.counters`, `import bench.analysis`,
`import bench.baseline`) internally and from external `VMODULES` consumers
(verified by `make ext-probe`). None of the three submodule names collide with
V's `vlib` top-level modules (verified by `vlint`'s
`build-submodule-vlib-conflict` rule).

```text
bench.v                           # Layer 1: root module version, error codes, Label, bench.compare
blackbox.v + bench_blackbox.h     # Layer 1: portable C compiler DCE barriers (black_box_*, clobber_memory)
env.v                             # Layer 1: Environment fingerprint (kernels.cpu + base.realtime) & compatibility policy
sample.v                          # Layer 1: FunctionalUnit (kernels.units), QualityObservation, Sample metrics
runner.v                          # Layer 1: Case, Bencher, RunConfig, RunReport, bench.run
counters/                         # Layer 0: `bench.counters` (CounterSet, counters_perf.h, wraparound, AllocTracker)
analysis/                         # Layer 0: `bench.analysis` (DistributionSummary, Student-t, bootstrap CI, Welch/MW/Cliff, compare_samples)
baseline/                         # Layer 2: `bench.baseline` (RBNCH001 CRC32C codec, baseline_io.h, file save/load, canonical JSON/text)
docs/
  architecture.md                 # This document
  api-design.md                   # Design Standard 0.2 conventions and review checklist
  ownership-lifetime.md           # GC default & -gc none ownership and error atomicity
  laws.md                         # Mathematical laws and independent oracles per module
  contract.md                     # DRIFT 0.3 assurance boundary
  testing.md                      # Verification strategy (unit, laws, LSan, vlint, DRIFT)
  governance.md                   # Owner-controlled DRIFT governance activation
  evidence.md                     # Evidence capture and reproducibility
  release.md                      # Release and packaging checklist
  modules/                        # Per-module public API & invariant specs (4 files)
.drift/
  config.toml                     # Area configuration (owner approval required)
  profiles/bench-api@1.toml       # Typed domain profile
  contracts/bench-*.toml          # 4 behavioural contracts (1 per module)
vlint.toml                        # Fail-closed schema v2 policy (gc_none = true, all semantic rules)
examples/basic/                   # Compilable runnable tour across all 4 modules
tools/                            # Dev-only scripts, tools/v-commit, and tools/drift/ (bridge, tests, runners)
```

## 2. Strictly Acyclic Phase-04 DAG (External & Internal)

Production runtime imports flow strictly downward across three internal layers
and are audited by `python3 tools/check_imports.py`:

```text
radoxv/bench (compiled runtime import closure):
  Layer 2:  bench.baseline ──► bench, bench.counters, bench.analysis,
                               base.{clock,errors,realtime}, kernels.{bits,cpu,units},
                               memory, vlib:{math}
  Layer 1:  bench          ──► bench.counters, bench.analysis,
                               base.{clock,context,errors,realtime},
                               check, check.numerics,
                               kernels.{,cpu,stats,units}, memory, vlib:{math,time}
  Layer 0:  bench.counters ──► base.{errors,resources}, memory, vlib:{os,sync.stdatomic}
            bench.analysis ──► base.errors, check, check.numerics,
                               kernels.{,random,stats,units}, memory, vlib:{math}

Allowed external runtime layers (Phase 04 closure):
  radoxv/check   (v0.1.0) ──► radoxv/tasks, radoxv/kernels, radoxv/memory, radoxv/base
  radoxv/kernels (v0.2.0) ──► radoxv/memory, radoxv/base
  radoxv/memory  (v0.1.0) ──► radoxv/base
  radoxv/base    (v0.2.2) ──► vlib only
```

### Runtime vs Dev Separation

| Relation kind | Artifacts | Enters runtime DAG? |
| --- | --- | --- |
| `runtime_import` | Edges shown above (`bench.*`, `base.*`, `memory`, `kernels.*`, `check`, `check.numerics`, audited `vlib`) | Yes |
| `test_import` | `*_test.v` and `*_laws_test.v` across root and all 3 submodules | No (test build only) |
| `tool` | `tools/*.py`, `vlint`, `drift`, `tools/drift/bridges/drift_v`, `tools/drift/tests/` | No |
| `concept` | Ecosystem links to deferred `energy` / `energy.bench`, `observe`, `inspect`, `build.profile` | No |

## 3. Key Architectural Decisions

### A. Epistemic Honesty and Scope Boundaries
- **Observed performance, not certification:** `bench` records observed latency,
  throughput, allocation deltas, and hardware/OS counter deltas under an
  explicitly captured `Environment` and monotonic clock domain. Percentiles
  (`p99`, `p999`) are observed sample order statistics, **never** WCET bounds.
- **Explicit non-goals (owned elsewhere):**
  - **Energy metering (`energy`, `energy.bench`)** belongs to the deferred
    `energy` ecosystem layer; `bench` provides functional units, quality
    equivalence, missing-data honesty, and statistical comparison without
    redefining RAPL/external power meters.
  - **DRIFT** remains the external contract/assurance tool; `bench` never
    imports `drift_v` in production.
  - **Observability (`observe`)** and **static inspection (`inspect`)** belong
    to separate repositories.

### B. Progressive Dogfooding of Lower Layers
Rather than duplicating primitives, `radoxv/bench` reuses lower layers directly:
- `base.errors` (`StructuredError`, `new_literal`, `Code`, `destroy_error`)
- `base.clock` (`Timestamp`, `MonotonicClock`, `ManualClock`) and `base.context`
  (`MonotonicClockRef`) so real OS runs and 100% deterministic virtual-clock
  tests share the exact same harness code path.
- `base.realtime.MemoryMode` for recording GC default vs `-gc none`.
- `base.resources.Budget` for budget-backed allocation snapshots.
- `memory` checked arithmetic and array metadata caps.
- `kernels.cpu` (`features`, `topology`, `cache_info`) for machine
  fingerprinting without duplicating CPUID/sysfs/Win32 probes.
- `kernels.stats.Moments` for numerically stable online mean/variance/min/max.
- `kernels.units` (`Unit`, `Dimension`, `Quantity`, `Rate`) for dimensional
  functional units and typed throughput/latency outputs.
- `kernels.bits` (`crc32c`) for hardware-accelerated/scalar Castagnoli
  integrity framing in `bench.baseline`.
- `check.Seed` for reproducible bootstrap resampling and `check.numerics`
  (`Tolerance`, `NumericMode`, `compare`) for continuous quality-score
  equivalence gating.

### C. Confined, Portable C FFI
Only three tiny header-only C seams exist, all using fixed-width integer ABI
(`uint32_t`, `uint64_t`, `int32_t`, `uint32_t`) and strict OS/compiler guards:
1. `bench_blackbox.h`: inline-assembly `"+m"` memory barrier on GCC/Clang
   (architecture-independent across x86-64/ARM64/RISC-V) with `volatile`
   fallback on TCC and MSVC.
2. `counters/counters_perf.h`: Linux `perf_event_open(2)` guarded by
   `#if defined(__linux__)`, returning explicit `unsupported` on Windows/macOS
   with zero Win32 header collisions.
3. `baseline/baseline_io.h`: POSIX/Win32 atomic temp-file write +
   `rename`/`MoveFileExA`, chunked `fread`, single-directory creation, and
   locale-independent `%.17g` float formatting.

### D. Stable Disjoint Error Code Ranges
Every error is constructed via `base.errors.new_literal(code, category, '...')`
using disjoint module ranges (disjoint from `base` `1000..8999`, `memory`
`10000..10999`, `kernels` `20000..20999`, `tasks` `30000..30999`, and `check`
`40000..40999`):

| Module | Local code range |
| --- | --- |
| `bench` | `50000..50099` |
| `bench.counters` | `50100..50199` |
| `bench.analysis` | `50200..50299` |
| `bench.baseline` | `50300..50399` |

## 4. Module Specifications

- [bench](modules/bench.md) · [counters](modules/counters.md)
- [analysis](modules/analysis.md) · [baseline](modules/baseline.md)
- [Ownership & Lifetime](ownership-lifetime.md) · [Mathematical Laws](laws.md) · [API Design Guidelines](api-design.md)
