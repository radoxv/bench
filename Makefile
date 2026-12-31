SHELL := /bin/bash
.SHELLFLAGS := -eu -o pipefail -c
export V_C_ERROR_BUG_REPORT_DISABLED := 1

# Verified compiler baseline is pinned in .v-version and tools/v-commit.
# If bootstrapping a local compiler archive under .toolchain/v, verify its
# SHA-256 before extraction and remove .toolchain/v/AGENTS.md after unzipping.
V ?= $(or $(wildcard .toolchain/v/v),$(shell command -v v))
VLINT ?= $(shell command -v vlint)
DRIFT ?= $(shell command -v drift)
VERSION := $(shell sed -n "s/^[[:space:]]*version: '\(.*\)'[[:space:]]*$$/\1/p" v.mod)
EPOCH := $(shell git log -1 --format=%ct 2>/dev/null || date +%s)
OUT ?= .build/dist
BIN ?=
MODULE_DIRS := counters analysis baseline
FMT_TARGETS := $(wildcard *.v) $(MODULE_DIRS) examples
VMOD_ROOT := $(CURDIR)/.build/vmodules
VMODULES_PATH := $(VMOD_ROOT):$(shell dirname '$(CURDIR)'):$(HOME)/.vmodules

COVERAGE_FILES := analysis/analysis.v analysis/compare.v analysis/distribution.v \
	analysis/student_t.v baseline/baseline.v baseline/format.v bench.v blackbox.v \
	counters/alloc.v counters/counters.v counters/rss.v env.v runner.v sample.v

.PHONY: vmod-shim test coverage fmt vet lsan tsan lint check-imports check-docs ext-probe drift-check drift-gate bridge-provenance check check-ci package clean

vmod-shim:
	@mkdir -p '$(VMOD_ROOT)'
	@ln -sfn '$(CURDIR)' '$(VMOD_ROOT)/bench'

test: vmod-shim
	V='$(V)' VMODULES='$(VMODULES_PATH)' python3 tools/test.py

coverage: vmod-shim
	rm -rf -- .build/cover
	mkdir -p .build/cover
	V_C_ERROR_BUG_REPORT_DISABLED=1 VMODULES='$(VMODULES_PATH)' '$(V)' -coverage .build/cover test $(wildcard *_test.v) $(MODULE_DIRS)
	'$(V)' cover --json .build/cover/report.json .build/cover
	@expected=(); for file in $(COVERAGE_FILES); do \
		path=$$(realpath -e -- "$$file"); expected+=(--expect "$$path"); \
	done; python3 tools/check_v_coverage.py .build/cover/report.json --fail-under 80 "$${expected[@]}"

fmt:
	'$(V)' fmt -verify $(FMT_TARGETS)

vet: vmod-shim
	@mapfile -t v_files < <(find . \( -path './tools' -o -path './.build' -o -path './.vendor' -o -path './.drift*' -o -path './.toolchain' \) -prune -o -type f -name '*.v' -print | sed 's|^\./||' | sort); \
	if [ "$${#v_files[@]}" -eq 0 ]; then echo "no .v files found" >&2; exit 1; fi; \
	out=$$(VMODULES='$(VMODULES_PATH)' '$(V)' vet "$${v_files[@]}" 2>&1); \
	if [ -n "$$out" ]; then echo "$$out" >&2; exit 1; fi

# Compile and run every module test binary AND public example directly under
# -gc none + ASan/LSan/UBSan to verify 0 leaks without instrumenting vtest.
lsan: vmod-shim
	@mkdir -p .build/lsan
	@mapfile -t test_files < <(find . \( -path './tools' -o -path './.build' -o -path './.vendor' -o -path './.drift*' -o -path './.toolchain' \) -prune -o -type f -name '*_test.v' -print | sed 's|^\./||' | sort); \
	if [ "$${#test_files[@]}" -eq 0 ]; then echo "no *_test.v files found" >&2; exit 1; fi; \
	for f in "$${test_files[@]}"; do \
		slug="$${f%.v}"; \
		slug="$${slug//\//_}"; \
		out=".build/lsan/$$slug"; \
		echo "[lsan] $$f"; \
		VMODULES='$(VMODULES_PATH)' '$(V)' -nocache -skip-running -gc none -cc gcc -cflags '-O0 -fsanitize=address,leak,undefined' -o "$$out" "$$f"; \
		ASAN_OPTIONS=detect_leaks=1:halt_on_error=1 LSAN_OPTIONS=exitcode=23 \
		UBSAN_OPTIONS=halt_on_error=1:print_stacktrace=1 "$$out"; \
	done
	@shopt -s nullglob; examples=(examples/*/main.v); \
	if [ "$${#examples[@]}" -eq 0 ]; then echo "no examples/*/main.v files found" >&2; exit 1; fi; \
	for f in "$${examples[@]}"; do \
		dir="$${f%/main.v}"; \
		out=".build/lsan/$${dir//\//_}"; \
		echo "[lsan] $$f"; \
		VMODULES='$(VMODULES_PATH)' '$(V)' -nocache -gc none -cc gcc -cflags '-O0 -fsanitize=address,leak,undefined' -o "$$out" "$$dir"; \
		ASAN_OPTIONS=detect_leaks=1:halt_on_error=1 LSAN_OPTIONS=exitcode=23 \
		UBSAN_OPTIONS=halt_on_error=1:print_stacktrace=1 "$$out" >/dev/null; \
	done

# Verify thread-safe atomic counter IDs and allocator telemetry under GCC ThreadSanitizer (-gc none).
# Disable ASLR for GCC TSan's shadow memory.
TSAN_TESTS := counters/counters_test.v counters/counters_laws_test.v counters/alloc_telemetry_test.v

tsan: vmod-shim
	@mkdir -p .build/tsan
	@for f in $(TSAN_TESTS); do \
		slug="$${f%.v}"; \
		out=".build/tsan/$${slug//\//_}"; \
		echo "[tsan] $$f"; \
		VMODULES='$(VMODULES_PATH)' '$(V)' -nocache -skip-running -gc none -cc gcc -cflags '-O1 -g -fsanitize=thread' -o "$$out" "$$f"; \
		TSAN_OPTIONS=halt_on_error=1 setarch "$$(uname -m)" -R "$$out"; \
	done

# Verify external VMODULES consumer can import bench + all 3 submodules,
# compile AND execute cleanly under both default GC and -gc none + ASan/LSan/UBSan.
ext-probe: vmod-shim
	@tmp='$(CURDIR)/.build/ext-probe.'$$$$; mkdir "$$tmp"; \
	trap 'rm -rf "$$tmp"' EXIT; \
	printf 'module main\nimport base.clock\nimport base.errors\nimport bench\nimport bench.analysis\nimport bench.baseline\nimport bench.counters\nimport check\nimport time\nstruct ProbeState {\nmut:\n\tclk clock.ManualClock\n\tstep_ns i64\n}\nfn probe_work(mut b bench.Bencher, ud voidptr) ! {\n\tmut st := unsafe { &ProbeState(ud) }\n\tmut acc := u64(0)\n\tfor i := u64(0); i < b.iters(); i++ {\n\t\tacc += bench.black_box_u64(i + 1)\n\t\tst.clk.advance(time.Duration(st.step_ns))!\n\t}\n\tb.keep_u64(acc)\n\tb.set_output_digest(acc)\n\tb.set_quality_passed(true)\n}\nfn probe() ! {\n\tassert bench.version == \x27$(VERSION)\x27\n\twall := clock.parse(\x272026-01-01T00:00:00Z\x27)!\n\tmut st := &ProbeState{ clk: clock.new_manual_clock(wall, 1000)!, step_ns: 100 }\n\tdefer { st.clk.destroy(); unsafe { free(st) } }\n\tclk_src := st.clk.monotonic_source()!\n\tenv := bench.capture_environment(bench.EnvironmentConfig{ os_label: \x27linux\x27, toolchain_label: \x27v-gcc\x27, memory_mode: bench.compiled_memory_mode(), build_profile: .debug, clock_kind: .manual_virtual, machine_tag: \x27ext-probe\x27 })!\n\tunit := bench.new_functional_unit(1, \x27op\x27)!\n\tc := bench.new_case(bench.CaseConfig{ name: \x27probe.add\x27, unit: unit, env: env, func: probe_work, hook_scope: .none, user_data: voidptr(st) })!\n\tmut tr := counters.new_alloc_tracker()!\n\ttr.record_alloc(64)!\n\ts0 := tr.snapshot()!\n\ttr.record_free(64)!\n\ts1 := tr.snapshot()!\n\tdelta := counters.diff_alloc(s0, s1)!\n\tassert delta.available && delta.frees_delta == 1\n\trcfg := bench.RunConfig{ clock: clk_src, warmup_policy: .fixed_iters, warmup_iters: 2, batch_policy: .fixed_iters, iters_per_sample: 5, sample_count: 6, max_total_duration_ns: 1000000000, overhead_policy: .disabled, summary_config: analysis.SummaryConfig{ quantile_method: .linear_r7, outlier_policy: .tukey_iqr, trim_fraction: 0.0 }, quality_policy: .require_pass, counter_policy: .disabled, alloc_policy: .disabled }\n\tmut rep := bench.run(c, rcfg)!\n\tmut base_snap := baseline.from_report(&rep, wall, .summary_and_samples) or { rep.destroy(); return err }\n\trep.destroy()\n\trep.destroy()\n\tenc_sz := base_snap.encoded_size() or { base_snap.destroy(); return err }\n\tmut buf := []u8{len: enc_sz}\n\tn := base_snap.encode_into(mut buf) or { unsafe { buf.free() }; base_snap.destroy(); return err }\n\tbase_snap.destroy()\n\tbase_snap.destroy()\n\tmut dec := baseline.decode(buf[..n]) or { unsafe { buf.free() }; return err }\n\tunsafe { buf.free() }\n\tdefer { dec.destroy() }\n\tmut cand_rep := bench.run(c, rcfg)!\n\tdefer { cand_rep.destroy() }\n\tseed := check.new_seed(7, 1, .xoshiro256ss_v1)!\n\tcmp_cfg := bench.BenchCompareConfig{ metric: .ns_per_op, analysis: analysis.CompareConfig{ direction: .lower_is_better, estimator: .median, decision_rule: .bootstrap_ci_and_threshold, quantile_method: .linear_r7, outlier_policy: .tukey_iqr, alpha: 0.05, min_effect_ratio: 0.05, min_samples: 5, bootstrap_seed: seed, bootstrap_resamples: 200 }, env_policy: .strict_identical, quality_policy: .require_digest_match, mismatch_policy: .fail_error }\n\t	cmp := baseline.compare_against_baseline(&dec, &cand_rep, cmp_cfg)!\n\tassert cmp.verdict == .no_change\n\tmut paired := bench.run_paired(c, c, bench.PairedRunConfig{ corpus_id: \x27ext.paired\x27, seed: seed, order_policy: .balanced_randomized, warmup_scope: .once_before_blocks, env_policy: .strict_identical, run_config: rcfg })!\n\tdefer { paired.destroy() }\n\tmut pb := []f64{len: paired.block_count(), cap: paired.block_count()}\n\tmut pc := []f64{len: paired.block_count(), cap: paired.block_count()}\n\tdefer { unsafe { pb.free(); pc.free() } }\n\t_ = paired.copy_paired_metric_into(.ns_per_op, mut pb, mut pc)!\n\tpr := analysis.compare_paired_ratios(pb, pc, analysis.PairedRatioConfig{ direction: .lower_is_better, estimator: .geometric_mean_of_ratios, interval_semantics: .two_sided_equal_tailed, quantile_method: .linear_r7, alpha: 0.05, min_effect_ratio: 0.05, min_samples: 4, bootstrap_seed: seed.derive(1)!, bootstrap_resamples: 200 })!\n\tassert pr.has_interval && pr.verdict == .no_change\n\tpvals := [0.01, 0.04, 0.5]\n\tdefer { unsafe { pvals.free() } }\n\tmut hdst := []analysis.HolmEntry{len: 3, cap: 3}\n\tdefer { unsafe { hdst.free() } }\n\thsum := analysis.holm_bonferroni_into(pvals, 0.05, mut hdst)!\n\tassert hsum.statistically_rejected_count == 1\n\tqsamples := [50.0, 10.0, 40.0, 20.0, 30.0]\n\tqqs := [0.25, 0.5, 0.75]\n\tmut qdst := []f64{len: 3, cap: 3}\n\tdefer { unsafe { qsamples.free(); qqs.free(); qdst.free() } }\n\tqn := analysis.quantiles_into(qsamples, qqs, .linear_r7, mut qdst)!\n\tassert qn == 3 && qdst[1] == 30.0\n}\nfn main() {\n\tprobe() or {\n\t\terrors.destroy_error(err)\n\t\teprintln(\x27ext-probe failed\x27)\n\t\texit(1)\n\t}\n}\n' > "$$tmp/ext_probe.v"; \
	VMODULES='$(VMODULES_PATH)' '$(V)' -W -o "$$tmp/ext_gc" "$$tmp/ext_probe.v"; \
	"$$tmp/ext_gc"; \
	VMODULES='$(VMODULES_PATH)' '$(V)' -W -nocache -gc none -cc gcc -cflags '-O0 -fsanitize=address,leak,undefined' -o "$$tmp/ext_lsan" "$$tmp/ext_probe.v"; \
	ASAN_OPTIONS=detect_leaks=1:halt_on_error=1 LSAN_OPTIONS=exitcode=23 UBSAN_OPTIONS=halt_on_error=1:print_stacktrace=1 "$$tmp/ext_lsan"

lint:
	@test -n '$(VLINT)' || { echo 'vlint not found in PATH' >&2; exit 2; }
	'$(VLINT)' check-config --config vlint.toml .
	'$(VLINT)' --config vlint.toml --fail-on-warn --check-suppressions .

check-imports:
	python3 tools/check_imports.py

check-docs: vmod-shim
	V='$(V)' VMODULES='$(VMODULES_PATH)' python3 tools/check_docs.py --check-snippets

drift-check:
	@test -n '$(DRIFT)' || { echo 'drift not found in PATH' >&2; exit 2; }
	'$(DRIFT)' check .drift

drift-gate: bridge-provenance vmod-shim
	@test -n '$(DRIFT)' || { echo 'drift not found in PATH' >&2; exit 2; }
	@rm -rf .build/events .build/mut-events .build/resolved
	@mkdir -p .build/resolved .build/events .build/mut-events
	'$(DRIFT)' show .drift/contracts --as json --out .build/resolved >/dev/null
	'$(DRIFT)' mutants .drift/contracts --out .build/mutants.json >/dev/null
	VJOBS=1 VMODULES='$(VMODULES_PATH):$(CURDIR)/tools/drift/bridges' DRIFT_CLI='$(DRIFT)' \
		DRIFT_RESOLVED=.build/resolved DRIFT_EVENTS=.build/events \
		DRIFT_MUTANTS=.build/mutants.json DRIFT_MUTATION_EVENTS=.build/mut-events \
		'$(V)' -W -gc none test tools/drift/tests
	'$(DRIFT)' gate .drift/contracts --events .build/events \
		--mutants .build/mutants.json --mutation-events .build/mut-events --explain

bridge-provenance:
	sha256sum -c --quiet tools/drift/bridges/drift_v/PROVENANCE.sha256

check: check-imports check-docs ext-probe fmt vet test lsan lint drift-check drift-gate bridge-provenance

check-ci: check tsan

package:
	tools/package.sh bench '$(VERSION)' '$(EPOCH)' '$(OUT)' $(if $(BIN),'$(BIN)')

clean:
	rm -rf .build dist
