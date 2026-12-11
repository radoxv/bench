# Security Policy

## Supported Versions

| Version | Supported |
| --- | --- |
| Latest release | Yes |

## Reporting a Vulnerability

Do not disclose vulnerabilities in public issues, discussions, or pull requests.
Use one of these private channels:

1. [GitHub Private Vulnerability Reporting](https://github.com/radoxv/bench/security/advisories/new).
2. Email `rad-ox@users.noreply.github.com` with `[SECURITY] bench` in the subject.

Include the affected version, OS and architecture, V version (`v version`),
a minimal reproduction, and the impact and conditions needed to trigger it.

## Security Model and Verification

- **Minimal acyclic dependencies.** All four modules depend exclusively on
  `radoxv/base`, `radoxv/memory`, `radoxv/kernels`, `radoxv/check`, pinned V
  `vlib` (`.v-version`), and platform C ABI, enforced by
  `python3 tools/check_imports.py`.
- **Confined C FFI and OS counters.** C code is strictly limited to
  `bench_blackbox.h` (DCE optimization barriers) and
  `counters/counters_perf.h` (Linux `perf_event_open(2)` with `exclude_kernel = 1`,
  `exclude_hv = 1`). Denied OS permissions report explicit `.permission_denied`
  rather than escalating privileges or fabricating `0`.
- **Untrusted baseline frame validation.** `bench.baseline.decode` validates
  magic bytes, schema version, exact payload framing, `max_baseline_frame_bytes`
  ceiling, Castagnoli CRC32C checksum, finite floating-point bounds, and
  explicit enum ranges before allocating or accepting decoded state.
- **Fail-closed defaults and manual-memory safety.** Zero values (`Struct{}`,
  `.unset`), invalid seeds, out-of-bounds budgets, clock domain mismatches,
  and corrupted frames fail closed. `make lsan` verifies 0 leaks and 0
  ASan/UBSan findings under `-gc none`, and `make lint` enforces `vlint.toml`
  schema v2.
- **Offline verification.** The Makefile exports
  `V_C_ERROR_BUG_REPORT_DISABLED=1` so V compiler checks never upload compile
  snippets externally. `make bridge-provenance` checks the vendored MIT DRIFT
  V bridge against `tools/drift/bridges/drift_v/PROVENANCE.sha256`.

See the [release checklist](../docs/release.md) and [governance guide](../docs/governance.md)
for repository controls.
