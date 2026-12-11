# Behaviour Contracts (DRIFT) — `radoxv/bench`

DRIFT schema 0.3 is the sole authoritative behaviour contract layer for
`radoxv/bench`. Configuration lives in `.drift/config.toml`, the typed domain
profile in `.drift/profiles/bench-api@1.toml`, and 4 per-module contracts in
`.drift/contracts/bench-*.toml`. README and `docs/` explain design intent;
approved DRIFT contracts define verified behaviour.

## Contract Inventory

| Contract ID | Surface | `bind.code` scope | Cases |
| --- | --- | --- | --- |
| `bench-core` | `bench` | `*.v`, `bench_blackbox.h` (root module sources, C barrier, unit tests, and law tests) | 12 |
| `bench-counters` | `bench.counters` | `counters/**` | 12 |
| `bench-analysis` | `bench.analysis` | `analysis/**` | 12 |
| `bench-baseline` | `bench.baseline` | `baseline/**` | 12 |

All `bind.code` scopes are strictly disjoint and cover every production source,
unit test, and law test across all four modules.

## Assurance Rules

- **No self-approval:** `.drift/config.toml` and `.drift/contracts/bench-*.toml`
  are drafted without `[approval]` blocks; only the repository owner runs
  `drift approve`.
- **Real SUT execution:** Every driver in `tools/drift/tests/bench_*_drift_test.v`
  imports qualified production modules (`import bench`, `import bench.counters`,
  `import bench.analysis`, `import bench.baseline`), executes real production
  operations on fresh deterministic local instances (`base.clock.ManualClock`,
  `check.Seed`, custom `CounterBackend`), and records actual observed outputs,
  numeric error codes (`50000..50399`), and `base.errors.Code` category names.
- **Scoped epistemic claims:** `verified` proves observed expectations against
  the configured profile and driver; `killed` proves contract-mutant
  sensitivity, not full implementation mutation coverage. Benchmark statistics
  never replace DRIFT behavioural contracts, WCET certification, or physical
  energy metering.
- **No DRIFT in production:** `drift_v` is strictly forbidden from production
  and native test code by `python3 tools/check_imports.py`.
