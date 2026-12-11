# bench

[![CI](https://github.com/radoxv/bench/actions/workflows/ci.yml/badge.svg)](https://github.com/radoxv/bench/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![4 modules](https://img.shields.io/badge/modules-4-2ea44f.svg)](#modules)
[![GitHub Sponsors](https://img.shields.io/badge/Sponsor-rad--ox-ea4aaa?logo=githubsponsors)](https://github.com/sponsors/rad-ox)

Explicit-policy benchmarking, hardware/OS performance counters, statistical
regression analysis, and versioned baselines for **V**: dead-code-elimination
barriers (`black_box`), monotonic warmup/batch measurement, machine and
toolchain fingerprinting, functional-unit and equivalent-quality gating,
reproducible seeded bootstrap and Welch/Mann-Whitney comparison, and
CRC32C-framed baseline persistence.

- **Mechanism separated from policy:** warmup counts, sample counts, batch
  calibration bounds, overhead handling, quantile definitions, outlier
  classifiers, confidence levels, significance levels (`alpha`), practical
  effect thresholds, environment compatibility, and quality-equivalence rules
  are all explicit caller inputs. Zero values and `.unset` policies fail closed.
- **Missing data is never zero:** unsupported, permission-denied, or
  unscheduled performance counters (including zero-running intervals),
  disabled allocation trackers, unconfigured byte denominators, singleton
  dispersion, zero-baseline ratios, and zero-elapsed rate/throughput intervals
  report explicit unavailability rather than silently returning `0` or `+Inf`.
- **Honest epistemic boundary:** benchmarks measure observed timing,
  allocations, and hardware/OS counters under a declared machine, toolchain,
  clock, and GC profile. They do **not** certify worst-case execution time
  (WCET), prove asymptotic complexity, prove bug absence, redefine physical
  energy meters (`energy` / `energy.bench`), or replace
  [DRIFT](https://github.com/rad-ox/drift) owner-approved behavioural contracts.
- **Dual memory mode (GC default & `-gc none`):** designed for both default
  GC and `-gc none`, targeting **0 leaks** under Linux GCC ASan/LSan/UBSan
  (`make lsan`).
- **Acyclic Phase-04 DAG:** [`radoxv/base`](https://github.com/radoxv/base),
  [`radoxv/memory`](https://github.com/radoxv/memory),
  [`radoxv/kernels`](https://github.com/radoxv/kernels), and
  [`radoxv/check`](https://github.com/radoxv/check) are the **only** external
  runtime modules directly imported by `radoxv/bench` (zero compiled imports of
  `collections`, `tasks`, `codec`, `storage`, `flow`, `query`, `observe`,
  `inspect`, `state`, `energy`, `simulation`, `ai`, or `drift_v`).

## Installation

Add `bench` and its pinned runtime dependencies (see
[`.github/workflows/ci.yml`](.github/workflows/ci.yml) `v_deps`) to your
`v.mod`:

```v
Module {
	name: 'my_app'
	version: '0.1.0'
	dependencies: [
		'https://github.com/radoxv/bench',
		'https://github.com/radoxv/check',
		'https://github.com/radoxv/kernels',
		'https://github.com/radoxv/memory',
		'https://github.com/radoxv/base',
	]
}
```

## Quick Start

Run a deterministic benchmark case over an explicit `base.clock.ManualClock`,
inspect per-operation statistics (`ns_per_op`, median, `p99`), and compare two
runs with seeded bootstrap confidence intervals and equivalent-quality gating.

```v
module main

import base.clock
import base.errors
import bench
import bench.analysis
import check
import time

struct WorkState {
mut:
	clk     &clock.ManualClock = unsafe { nil }
	step_ns i64
}

fn sum_workload(mut b bench.Bencher, user_data voidptr) ! {
	mut st := unsafe { &WorkState(user_data) }
	mut acc := u64(0)
	for i := u64(0); i < b.iters(); i++ {
		acc += bench.black_box_u64(i + 1)
		st.clk.advance(time.Duration(st.step_ns))!
	}
	b.keep_u64(acc)
	b.set_output_digest(acc)
	b.set_quality_passed(true)
}

fn run_demo() ! {
	wall := clock.parse('2026-01-01T00:00:00Z')!
	mut mclk := clock.new_manual_clock(wall, 1000)!
	defer {
		mclk.destroy()
	}
	clk_src := mclk.monotonic_source()!

	env := bench.capture_environment(bench.EnvironmentConfig{
		os_label:        'linux'
		toolchain_label: 'v-gcc'
		memory_mode:     bench.compiled_memory_mode()
		build_profile:   .release_prod
		clock_kind:      .manual_virtual
		machine_tag:     'local-ci'
	})!
	unit := bench.new_functional_unit(1, 'op')!

	mut base_st := WorkState{
		clk:     &mclk
		step_ns: 200
	}
	mut cand_st := WorkState{
		clk:     &mclk
		step_ns: 150
	}

	base_case := bench.new_case(bench.CaseConfig{
		name:       'sum.baseline'
		unit:       unit
		env:        env
		func:       sum_workload
		hook_scope: .none
		user_data:  voidptr(&base_st)
	})!
	cand_case := bench.new_case(bench.CaseConfig{
		name:       'sum.candidate'
		unit:       unit
		env:        env
		func:       sum_workload
		hook_scope: .none
		user_data:  voidptr(&cand_st)
	})!

	rcfg := bench.RunConfig{
		clock:                 clk_src
		warmup_policy:         .fixed_iters
		warmup_iters:          2
		batch_policy:          .fixed_iters
		iters_per_sample:      10
		sample_count:          12
		max_total_duration_ns: 1_000_000_000
		overhead_policy:       .disabled
		summary_config:        analysis.SummaryConfig{
			quantile_method: .linear_r7
			outlier_policy:  .tukey_iqr
			trim_fraction:   0.0
		}
		quality_policy:        .require_pass
		counter_policy:        .disabled
		alloc_policy:          .disabled
	}

	mut base_rep := bench.run(base_case, rcfg)!
	defer {
		base_rep.destroy()
	}
	mut cand_rep := bench.run(cand_case, rcfg)!
	defer {
		cand_rep.destroy()
	}

	first := base_rep.sample_at(0)!
	assert first.ns_per_op()! == 200.0

	seed := check.new_seed(42, 1, .xoshiro256ss_v1)!
	cmp := bench.compare(&base_rep, &cand_rep, bench.BenchCompareConfig{
		metric:          .ns_per_op
		analysis:        analysis.CompareConfig{
			direction:           .lower_is_better
			estimator:           .median
			decision_rule:       .bootstrap_ci_and_threshold
			quantile_method:     .linear_r7
			outlier_policy:      .tukey_iqr
			alpha:               0.05
			min_effect_ratio:    0.05
			min_samples:         5
			bootstrap_seed:      seed
			bootstrap_resamples: 500
		}
		env_policy:      .strict_identical
		quality_policy:  .require_digest_match
		mismatch_policy: .fail_error
	})!
	assert cmp.verdict == .improved
}

fn main() {
	run_demo() or {
		errors.destroy_error(err)
		eprintln('bench quick start failed')
		exit(1)
	}
}
```

See the [runnable example](examples/basic/main.v) for a complete tour across all
four modules: benchmark execution with DCE barriers, hardware/custom performance
counters and explicit allocation tracking, statistical regression comparison,
and CRC32C-framed baseline persistence with canonical JSON reporting.

## Modules

Root module `bench.v` (`import bench`) exposes `bench.version` alongside three
focused submodules (zero `vlib` name shadowing):

| Module | Import | Use it for |
| --- | --- | --- |
| [Bench](docs/modules/bench.md) | `import bench` | DCE barriers (`black_box_*`), `Environment` fingerprinting via `kernels.cpu`, `FunctionalUnit` via `kernels.units`, `QualityObservation`, `Case`, `Bencher`, `Sample`, `RunReport`, `bench.run`, and `bench.compare` |
| [Counters](docs/modules/counters.md) | `import bench.counters` | `CounterSet` (Linux `perf_event_open(2)` + deterministic custom provider), explicit `CounterAvailability` and kernel multiplexing scaling, width-aware wraparound arithmetic, and opt-in `AllocTracker` / `base.resources.Budget` snapshots |
| [Analysis](docs/modules/analysis.md) | `import bench.analysis` | `DistributionSummary` (`kernels.stats.Moments` + exact sorted quantiles `p50`..`p999`, IQR, MAD, Tukey/MAD outlier classification), Student-t and seeded bootstrap `ConfidenceInterval`, Welch's t-test, Mann-Whitney U, Cliff's delta, and `compare_samples` |
| [Baseline](docs/modules/baseline.md) | `import bench.baseline` | Versioned CRC32C-framed (`RBNCH001`) `Baseline` encoding/decoding via `kernels.bits`, file persistence (`save_file`/`load_file`), `compare_against_baseline`, and zero-leak canonical JSON/text formatting |

**Scope boundaries:** `bench` does not define physical energy meters
(`energy` / `energy.bench`), observability telemetry pipelines (`observe`),
static AST/lint analysis (`inspect`), or contract approval gates (`DRIFT`).

## Documentation

- [Architecture and acyclic DAG](docs/architecture.md) · [API design](docs/api-design.md)
- [Ownership, lifetime (`-gc none`), and error atomicity](docs/ownership-lifetime.md) · [Mathematical laws](docs/laws.md)
- [DRIFT contracts](docs/contract.md) · [Testing](docs/testing.md) · [Governance](docs/governance.md) · [Evidence](docs/evidence.md)
- [Release checklist](docs/release.md)

## Verification & Development

Machine-readable toolchain, dependency, linter, and DRIFT pins live in
[`.v-version`](.v-version), [`tools/v-commit`](tools/v-commit),
[`.github/workflows/ci.yml`](.github/workflows/ci.yml) (`v_deps`),
[`vlint.toml`](vlint.toml), and
[`tools/drift/cli-version`](tools/drift/cli-version)
(4 contracts / 48 cases). Install the pinned lower-layer repositories in
`~/.vmodules` or as sibling checkouts.

```sh
make check   # imports, docs and Quick Start, external probe, fmt, vet, tests,
             # ASan/LSan/UBSan, lint, DRIFT with mutants, bridge provenance
make package # reproducible source archive and SHA256SUMS in .build/dist
```

[Organization CI](https://github.com/radoxv/.github) runs documentation checks,
native Linux and Windows tests, and Linux sanitizer and lint checks. The lint
job resolves the latest release compatible with `vlint.toml`. `make lsan` tests
all modules and examples under `-gc none`. The local DRIFT gate is separate
from ordinary CI and requires owner approval on `.drift/`.

## Community & Support

- [Contributing](https://github.com/radoxv/.github/blob/main/CONTRIBUTING.md) · [Code of Conduct](https://github.com/radoxv/.github/blob/main/CODE_OF_CONDUCT.md)
- [Support](https://github.com/radoxv/.github/blob/main/SUPPORT.md) · [Security reporting](.github/SECURITY.md) · [Changelog](CHANGELOG.md)
- Sponsor development on GitHub Sponsors: [rad-ox](https://github.com/sponsors/rad-ox)

## License

MIT License ([`LICENSE`](LICENSE)).
