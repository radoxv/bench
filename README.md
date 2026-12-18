# bench

[![CI](https://img.shields.io/github/actions/workflow/status/radoxv/bench/ci.yml?branch=main&label=CI&style=flat-square)](https://github.com/radoxv/bench/actions/workflows/ci.yml)
![V 0.5.3](https://img.shields.io/badge/V-0.5.3-5D87BF?style=flat-square)
[![License: MIT](https://img.shields.io/badge/license-MIT-455A64?style=flat-square)](LICENSE)
[![Sponsor](https://img.shields.io/badge/sponsor-rad--ox-EA4AAA?style=flat-square&logo=githubsponsors)](https://github.com/sponsors/rad-ox)

Benchmarking, hardware/OS counters, statistical comparison, and CRC32C-framed
baselines for V.

- **Missing data is never zero:** unavailable or permission-denied `perf` counters, disabled allocators, and zero-elapsed intervals report explicit unavailability instead of `0` or `+Inf`.
- **Reproducible analysis:** warmup, batching, quantile method, outlier rules, significance level (`alpha`), and bootstrap seeds are passed in by the caller.
- **Default GC and `-gc none`:** uses plain function pointers plus borrowed `voidptr`; Linux CI runs ASan/LSan/UBSan (`make lsan`).

## Installation

Add `bench` and its direct dependencies to your `v.mod` (exact tested refs live in [`.github/workflows/ci.yml`](.github/workflows/ci.yml)):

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

For verified multi-module installation from pinned release tarballs, see the
[organization distribution guide](https://github.com/radoxv/.github/blob/main/README.md#ecosystem-bill-of-materials-bom-and-clean-room-smoke-test)
([`ecosystem/versions.json`](https://github.com/radoxv/.github/blob/main/ecosystem/versions.json)
and [`tools/bootstrap_vmodules.py`](https://github.com/radoxv/.github/blob/main/tools/bootstrap_vmodules.py)).

## Quick Start

Run a benchmark against a deterministic `ManualClock` and read per-operation
timing from the resulting `RunReport`:

```v
module main

import base.clock
import base.errors
import bench
import bench.analysis
import time

fn sum_workload(mut b bench.Bencher, user_data voidptr) ! {
	mut clk := unsafe { &clock.ManualClock(user_data) }
	mut acc := u64(0)
	for i := u64(0); i < b.iters(); i++ {
		acc += bench.black_box_u64(i + 1)
		clk.advance(time.Duration(200))!
	}
	b.keep_u64(acc)
	b.set_output_digest(acc)
	b.set_quality_passed(true)
}

fn run() ! {
	wall := clock.parse('2026-01-01T00:00:00Z')!
	mut mclk := clock.new_manual_clock(wall, 1000)!
	defer {
		mclk.destroy()
	}

	env := bench.capture_environment(bench.EnvironmentConfig{
		os_label:        'linux'
		toolchain_label: 'v-gcc'
		memory_mode:     bench.compiled_memory_mode()
		build_profile:   .release_prod
		clock_kind:      .manual_virtual
		machine_tag:     'local-ci'
	})!
	case := bench.new_case(bench.CaseConfig{
		name:       'sum.baseline'
		unit:       bench.new_functional_unit(1, 'op')!
		env:        env
		func:       sum_workload
		hook_scope: .none
		user_data:  voidptr(&mclk)
	})!
	mut rep := bench.run(case, bench.RunConfig{
		clock:                 mclk.monotonic_source()!
		warmup_policy:         .fixed_iters
		warmup_iters:          2
		batch_policy:          .fixed_iters
		iters_per_sample:      10
		sample_count:          8
		max_total_duration_ns: 1_000_000_000
		overhead_policy:       .disabled
		summary_config:        analysis.SummaryConfig{
			quantile_method: .linear_r7
			outlier_policy:  .tukey_iqr
		}
		quality_policy:        .require_pass
		counter_policy:        .disabled
		alloc_policy:          .disabled
	})!
	defer {
		rep.destroy()
	}
	assert rep.sample_at(0)!.ns_per_op()! == 200.0
}

fn main() {
	run() or {
		errors.destroy_error(err)
		eprintln('bench quick start failed')
		exit(1)
	}
}
```

See [`examples/basic/main.v`](examples/basic/main.v) for bootstrap/Welch
regression comparison, hardware/custom counters, and CRC32C baseline storage
(verified leak-free under `-gc none` with `make lsan`).

## Modules

| Module | Import | Summary |
| :--- | :--- | :--- |
| [Bench](docs/modules/bench.md) | `import bench` | `black_box_*` barriers, `Environment`, `FunctionalUnit`, `Case`, `Bencher`, `RunReport`, `bench.run`, `bench.run_paired`, `bench.compare` |
| [Counters](docs/modules/counters.md) | `import bench.counters` | `CounterSet` (Linux `perf_event_open` + custom provider), `CounterAvailability`, multiplexing scaling, `AllocTracker`, RSS & allocator telemetry |
| [Analysis](docs/modules/analysis.md) | `import bench.analysis` | `DistributionSummary` (`p50`..`p999`, IQR, MAD), multi-quantile introselect (`quantiles_into`), Student-t and bootstrap CIs, Welch's t-test, Mann-Whitney U, Cliff's delta, paired ratio bootstrap, Holm-Bonferroni |
| [Baseline](docs/modules/baseline.md) | `import bench.baseline` | CRC32C-framed (`RBNCH001`) `Baseline` persistence (`save_file`/`load_file`), `compare_against_baseline`, JSON/text formatting |

## Scope & Limits

- **Observed timing, not WCET:** measurements reflect the declared machine, compiler, clock, and GC profile; they do not certify worst-case execution time or prove asymptotic bounds.
- **Separated concerns:** physical energy metering lives in `radoxv/energy`, observability in `radoxv/observe`, and contract gates in [DRIFT](https://github.com/rad-ox/drift).

## Documentation

- [Architecture & Import DAG](docs/architecture.md) · [API Design](docs/api-design.md)
- [Ownership & Lifetime (`-gc none`)](docs/ownership-lifetime.md) · [Mathematical Laws](docs/laws.md)
- [Behaviour Contracts (DRIFT)](docs/contract.md) · [Testing](docs/testing.md) · [Governance](docs/governance.md) · [Evidence](docs/evidence.md) · [Release Checklist](docs/release.md)

## Verification & Development

Pins live in [`.v-version`](.v-version), [`tools/v-commit`](tools/v-commit),
[`vlint.toml`](vlint.toml), [`tools/drift/cli-version`](tools/drift/cli-version),
and [`.github/workflows/ci.yml`](.github/workflows/ci.yml) (4 contracts / 81
cases). Install dependencies in `~/.vmodules` or as sibling
checkouts.

```sh
V_C_ERROR_BUG_REPORT_DISABLED=1 make check-ci # full local verification gate + TSan
make package                                  # reproducible source archive and SHA256SUMS in .build/dist
```

<details>
<summary>Individual verification targets</summary>

`make check-imports`, `make check-docs`, `make ext-probe`, `make fmt`, `make vet`, `make test`, `make lsan`, `make tsan`, `make lint`, `make drift-check`, `make drift-gate`, and `make bridge-provenance`.

</details>

Shared CI in [`radoxv/.github`](https://github.com/radoxv/.github) runs docs
checks, native Linux/Windows tests, Linux ASan/LSan/UBSan and ThreadSanitizer
checks, `vlint`, and DRIFT schema validation. The mutation-backed DRIFT gate
runs locally and on protected releases.

## Community & Support

- [Contributing](https://github.com/radoxv/.github/blob/main/CONTRIBUTING.md) · [Code of Conduct](https://github.com/radoxv/.github/blob/main/CODE_OF_CONDUCT.md)
- [Support](https://github.com/radoxv/.github/blob/main/SUPPORT.md) · [Security reporting](.github/SECURITY.md) · [Changelog](CHANGELOG.md)
- Sponsor development on GitHub Sponsors: [rad-ox](https://github.com/sponsors/rad-ox)

## License

MIT — see [`LICENSE`](LICENSE).
