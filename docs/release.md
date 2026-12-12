# Release Checklist — `radoxv/bench`

1. Verify pinned V baseline (`.v-version`, `tools/v-commit`), pinned
   dependencies in `.github/workflows/ci.yml` (`v_deps`), that shared CI
   resolves a compatible `vlint` release for `vlint.toml` schema v2, and DRIFT
   revision (`tools/drift/revision`).
2. Obtain owner approval on `.drift/config.toml` and all 4 contracts in
   `.drift/contracts/bench-*.toml` (`drift approve`). Run `make check` and
   confirm `make lsan` (0 leaks), `make lint` (0 errors/warnings),
   `make ext-probe`, and `make drift-gate` (4/4 contracts verified, mutants
   killed) all pass locally, plus `v -os windows -check examples/basic`.
3. For release-phase DRIFT qualification, run
   `bash tools/drift/run-drift.sh release` with an owner-authenticated
   `tools/drift/cli.sha256` and verified `tools/drift/bridges/drift_v/PROVENANCE.sha256`.
4. Confirm GitHub Actions CI (`ci / ci-gate`) is green on both Linux and
   Windows (`run_windows: true`).
5. Harden repository controls:
   `tools/harden-github-repo.sh --repo radoxv/bench --ci-check "ci / ci-gate" --topics "vlang,library,gc-none,bench,benchmark" --discussions`
6. Verify `v.mod` / `bench.version` parity and `CHANGELOG.md` release entry.
   Never claim WCET certification, formal proof, or physical energy metering.
   Perform an evidence-bound check (e.g. [Assertide](https://github.com/rad-ox/assertide))
   on HEAD commits, CI runs, and DRIFT receipts before tagging.
7. Run `make package` and verify both inner and outer `SHA256SUMS` manifests in
   `.build/dist` (confirming `*.v`, `*.h`, `docs/`, and `.github/SECURITY.md`
   are included) before creating the annotated `v<version>` tag and publishing
   the GitHub Release.
