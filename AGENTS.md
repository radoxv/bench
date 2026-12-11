# AGENTS.md — radoxv/bench

Explicit-policy V benchmarking, performance-counter, statistical-analysis, and
versioned-baseline library (pinned compiler in `.v-version` and
`tools/v-commit`). `bench.v` (+ `blackbox.v`, `env.v`, `sample.v`, `runner.v`)
forms the root module `bench`; `counters`, `analysis`, and `baseline` are
submodules. Support default GC and `-gc none`.

## Read only what the change needs

1. Start with `README.md`, the target module, and its nearby tests. When DRIFT
   is active, query `drift recall query` to locate the relevant seam.
2. Public API -> `docs/api-design.md` and `docs/modules/<module>.md`.
3. Manual memory (`-gc none`) or error atomicity ->
   `docs/ownership-lifetime.md` and `docs/laws.md`.
4. Covered behaviour -> only the affected `.drift/contracts/bench-<module>.toml`
   (`bench-core.toml` for root) and `docs/contract.md`.
5. V compiler or `vlib` bugs -> follow the
   [upstream V guide](https://github.com/radoxv/.github/blob/main/docs/upstream-v.md).

## Hard invariants

- **Acyclic Phase-04 DAG:** `radoxv/base`, `radoxv/memory`, `radoxv/kernels`,
  and `radoxv/check` are the only direct external runtime dependencies
  (transitive allowed layers: `collections`, `tasks`). Never import
  `collections`, `tasks`, `codec`, `storage`, `flow`, `query`, `observe`,
  `inspect`, `state`, `energy`, `simulation`, `ai`, `log`, or `drift_v` in
  production. Run `make check-imports`.
- **Fail closed, zero hidden defaults:** reject `.unset` policies, invalid zero
  values, invalid seeds, zero/negative budgets, invalid quantiles/confidences,
  non-finite inputs, and mismatched clock domains. Never invent universal
  regression thresholds, implicit global RNGs, or global benchmark registries.
- **Missing data != 0:** unavailable, unsupported, permission-denied, or
  unscheduled performance counters, disabled allocation trackers, unconfigured
  byte denominators, and zero-elapsed intervals MUST report explicit
  unavailability, never `0` or `+Inf`.
- **Honest epistemic limits:** never claim WCET certification, formal proof,
  physical energy metering (`energy` / `energy.bench`), or immunity from OS
  scheduling jitter.
- **Manual-memory safety (`-gc none`):** use plain function pointers + borrowed
  `voidptr` (no capturing closures or interface boxing). Make every owning
  type's `destroy()` / `close()` idempotent (`RunReport`, `counters.CounterSet`,
  `baseline.Baseline`). Destroy caught `IError` values via
  `errors.destroy_error(err)`. Confine C FFI strictly to `bench_blackbox.h`,
  `counters/counters_perf.h`, and `baseline/baseline_io.h` with fixed-width
  integer ABI and OS guards. Set `V_C_ERROR_BUG_REPORT_DISABLED=1` for all V checks.
- **Assurance integrity:** never weaken checks or independent oracles, never
  fabricate or reuse stale evidence, never edit trust roots or workflows, and
  never run `drift approve` on the owner's behalf.
- **Release discipline:** update `CHANGELOG.md` under `## [Unreleased]` for
  code, build, or contract PRs unless the PR has `skip-changelog`. Consider a
  [Countergreen](https://github.com/rad-ox/countergreen) test-adequacy review on
  green code PRs and an [Assertide](https://github.com/rad-ox/assertide)
  evidence-bound check on completion/release handoffs.

## Verify

- Targeted: `make check-imports`, `make check-docs`, `make ext-probe`,
  `make fmt`, `make vet`, `make test`, `make lsan`, `make lint`.
- Full: `make check` adds `make drift-check`, `make drift-gate` (fresh contract
  mutants), and `make bridge-provenance`.
- **Windows portability probe:** `V_C_ERROR_BUG_REPORT_DISABLED=1 v -os windows -check examples/basic`
  (V syntax/type check for Windows target; C compiler macro collisions are
  verified by the CI Windows job).
