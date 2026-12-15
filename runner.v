module bench

import base.context
import base.errors
import bench.analysis
import bench.counters
import check
import math
import memory

pub type BenchFn = fn (mut b Bencher, user_data voidptr) !

pub type SetupFn = fn (user_data voidptr) !

pub type TeardownFn = fn (user_data voidptr)

pub type QualityFn = fn (user_data voidptr) !QualityObservation

pub enum HookScope {
	unset
	none
	once_per_run
	per_sample
}

pub enum WarmupPolicy {
	unset
	disabled
	fixed_iters
	fixed_duration_ns
}

pub enum BatchPolicy {
	unset
	fixed_iters
	target_sample_ns
}

pub enum OverheadPolicy {
	unset
	disabled
	measure_only
	subtract_clamped
}

pub enum QualityPolicy {
	unset
	disabled
	record_only
	require_pass
}

pub enum CounterUsagePolicy {
	unset
	disabled
	attach_optional
	attach_required
}

pub enum AllocUsagePolicy {
	unset
	disabled
	attach_tracker
}

pub struct RunProtocol {
pub:
	warmup_policy   WarmupPolicy
	batch_policy    BatchPolicy
	overhead_policy OverheadPolicy
	quality_policy  QualityPolicy
	counter_policy  CounterUsagePolicy
	alloc_policy    AllocUsagePolicy
}

// validate checks that every run policy is explicitly set to a supported value.
pub fn (p RunProtocol) validate() ! {
	if p.warmup_policy !in [.disabled, .fixed_iters, .fixed_duration_ns] {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid warmup_policy')
	}
	if p.batch_policy !in [.fixed_iters, .target_sample_ns] {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid batch_policy')
	}
	if p.overhead_policy !in [.disabled, .measure_only, .subtract_clamped] {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid overhead_policy')
	}
	if p.quality_policy !in [.disabled, .record_only, .require_pass] {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid quality_policy')
	}
	if p.counter_policy !in [.disabled, .attach_optional, .attach_required] {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid counter_policy')
	}
	if p.alloc_policy !in [.disabled, .attach_tracker] {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid alloc_policy')
	}
}

pub struct CaseConfig {
pub:
	name          string
	unit          FunctionalUnit
	env           Environment
	func          BenchFn    = unsafe { nil }
	setup         SetupFn    = unsafe { nil }
	teardown      TeardownFn = unsafe { nil }
	quality_check QualityFn  = unsafe { nil }
	hook_scope    HookScope
	user_data     voidptr
}

pub struct Case {
	name_lbl      Label
	unit_val      FunctionalUnit
	env_val       Environment
	func          BenchFn    = unsafe { nil }
	setup         SetupFn    = unsafe { nil }
	teardown      TeardownFn = unsafe { nil }
	quality_check QualityFn  = unsafe { nil }
	hook_scope    HookScope
	user_data     voidptr
	valid         bool
}

// new_case validates cfg and constructs an immutable benchmark Case.
pub fn new_case(cfg CaseConfig) !Case {
	lbl := new_label(cfg.name) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_case, .invalid_input, 'invalid case name')
	}
	if !cfg.unit.is_valid() {
		return errors.new_literal(err_invalid_case, .invalid_input, 'invalid functional unit')
	}
	if !cfg.env.is_valid() {
		return errors.new_literal(err_invalid_case, .invalid_input, 'invalid environment')
	}
	if cfg.func == unsafe { nil } {
		return errors.new_literal(err_invalid_case, .invalid_input, 'nil benchmark function')
	}
	if cfg.hook_scope == .unset {
		return errors.new_literal(err_invalid_case, .invalid_input, 'unset hook scope')
	}
	if cfg.hook_scope == .none {
		if cfg.setup != unsafe { nil } || cfg.teardown != unsafe { nil } {
			return errors.new_literal(err_invalid_case, .invalid_input, 'hook_scope .none forbids setup/teardown')
		}
	} else if cfg.setup == unsafe { nil } && cfg.teardown == unsafe { nil } {
		return errors.new_literal(err_invalid_case, .invalid_input, 'setup or teardown required for hook_scope')
	}
	return Case{
		name_lbl:      lbl
		unit_val:      cfg.unit
		env_val:       cfg.env
		func:          cfg.func
		setup:         cfg.setup
		teardown:      cfg.teardown
		quality_check: cfg.quality_check
		hook_scope:    cfg.hook_scope
		user_data:     cfg.user_data
		valid:         true
	}
}

// is_valid reports whether c is a validly constructed Case.
pub fn (c Case) is_valid() bool {
	return c.valid && !c.name_lbl.is_empty() && c.unit_val.is_valid() && c.env_val.is_valid()
		&& c.func != unsafe { nil } && c.hook_scope != .unset
}

// name returns the benchmark case name label.
pub fn (c Case) name() Label {
	return c.name_lbl
}

// unit returns the functional unit of c.
pub fn (c Case) unit() FunctionalUnit {
	return c.unit_val
}

// env returns the target Environment of c.
pub fn (c Case) env() Environment {
	return c.env_val
}

pub struct Bencher {
mut:
	clock          context.MonotonicClockRef
	iters_val      u64
	running        bool
	start_ns       u64
	last_clock_ns  u64
	accumulated_ns u64
	sink           u64
	has_digest     bool
	output_digest  u64
	has_score      bool
	quality_score  f64
	has_passed     bool
	quality_passed bool
}

// iters returns the number of iterations for the current batch.
pub fn (b &Bencher) iters() u64 {
	return b.iters_val
}

// start_timer starts the batch timer, failing with err_timer_misuse if already running.
pub fn (mut b Bencher) start_timer() ! {
	if b.running {
		return errors.new_literal(err_timer_misuse, .invalid_input, 'timer already running')
	}
	now := b.clock.now_ns()
	if now < b.last_clock_ns {
		return errors.new_literal(err_clock_regression, .conflict, 'monotonic clock regressed')
	}
	b.last_clock_ns = now
	b.start_ns = now
	b.running = true
}

// stop_timer stops the batch timer and accumulates elapsed time.
pub fn (mut b Bencher) stop_timer() ! {
	if !b.running {
		return errors.new_literal(err_timer_misuse, .invalid_input, 'timer not running')
	}
	now := b.clock.now_ns()
	if now < b.last_clock_ns || now < b.start_ns {
		return errors.new_literal(err_clock_regression, .conflict, 'monotonic clock regressed')
	}
	delta := now - b.start_ns
	if delta > max_u64 - b.accumulated_ns {
		return errors.new_literal(err_overflow, .invalid_input, 'elapsed time overflow')
	}
	b.last_clock_ns = now
	b.accumulated_ns += delta
	b.running = false
}

// reset_timer zeroes accumulated elapsed time and restarts the timer if running.
pub fn (mut b Bencher) reset_timer() ! {
	now := b.clock.now_ns()
	if now < b.last_clock_ns {
		return errors.new_literal(err_clock_regression, .conflict, 'monotonic clock regressed')
	}
	b.last_clock_ns = now
	b.accumulated_ns = 0
	if b.running {
		b.start_ns = now
	}
}

// keep_u64 passes x through a DCE barrier and folds it into the work sink.
pub fn (mut b Bencher) keep_u64(x u64) {
	b.sink ^= black_box_u64(x)
}

// keep_i64 passes x through a DCE barrier and folds it into the work sink.
pub fn (mut b Bencher) keep_i64(x i64) {
	b.sink ^= u64(black_box_i64(x))
}

// keep_f64 passes x through a DCE barrier and folds its bits into the work sink.
pub fn (mut b Bencher) keep_f64(x f64) {
	b.sink ^= math.f64_bits(black_box_f64(x))
}

// keep_ptr passes p through a DCE barrier and folds its address into the work sink.
pub fn (mut b Bencher) keep_ptr(p voidptr) {
	b.sink ^= u64(uint(black_box_ptr(p)))
}

// keep_bytes passes data through a DCE memory barrier.
pub fn (mut b Bencher) keep_bytes(data []u8) {
	black_box_bytes(data)
	if data.len > 0 {
		b.sink ^= u64(data[0]) ^ u64(data.len)
	}
}

// set_output_digest records a deterministic output digest for quality equivalence gating.
pub fn (mut b Bencher) set_output_digest(digest u64) {
	b.has_digest = true
	b.output_digest = digest
}

// set_quality_score records a finite quality score for tolerance-based gating.
pub fn (mut b Bencher) set_quality_score(score f64) ! {
	if !math.is_finite(score) {
		return errors.new_literal(err_invalid_sample, .invalid_input, 'quality score must be finite')
	}
	b.has_score = true
	b.quality_score = score
}

// set_quality_passed records whether the batch passed its quality check.
pub fn (mut b Bencher) set_quality_passed(passed bool) {
	b.has_passed = true
	b.quality_passed = passed
}

pub struct RunConfig {
pub:
	clock                 context.MonotonicClockRef
	warmup_policy         WarmupPolicy
	warmup_iters          u64
	warmup_duration_ns    u64
	warmup_max_iters      u64
	batch_policy          BatchPolicy
	iters_per_sample      u64
	target_sample_ns      u64
	min_iters_per_sample  u64
	max_iters_per_sample  u64
	sample_count          int
	max_total_duration_ns u64
	overhead_policy       OverheadPolicy
	overhead_samples      int
	summary_config        analysis.SummaryConfig
	quality_policy        QualityPolicy
	counter_policy        CounterUsagePolicy
	counter_set           &counters.CounterSet = unsafe { nil }
	alloc_policy          AllocUsagePolicy
	alloc_tracker         &counters.AllocTracker = unsafe { nil }
}

pub struct RunReport {
pub:
	case_name                   Label
	env                         Environment
	unit                        FunctionalUnit
	protocol                    RunProtocol
	warmup_iters_executed       u64
	calibrated_iters_per_sample u64
	overhead_per_sample_ns      u64
	has_overhead                bool
	total_elapsed_ns            u64
	ns_per_op_summary           analysis.DistributionSummary
	alloc_bytes_per_op_summary  analysis.DistributionSummary
	quality                     QualityObservation
	work_sink                   u64
	has_counters                bool
	valid                       bool
mut:
	samples_data   []Sample
	counter_deltas []counters.CounterDelta
}

fn validate_run_config(c Case, cfg RunConfig) !RunProtocol {
	if !c.is_valid() {
		return errors.new_literal(err_invalid_case, .invalid_input, 'invalid benchmark case')
	}
	if !cfg.clock.is_valid() {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid monotonic clock')
	}
	if c.env_val.clk_kind == .os_monotonic && cfg.clock.domain_id() != 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'os_monotonic environment requires domain_id 0')
	}
	if c.env_val.clk_kind == .manual_virtual && cfg.clock.domain_id() == 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'manual_virtual environment requires domain_id > 0')
	}
	if cfg.sample_count < 1 || cfg.sample_count > max_run_samples {
		return errors.new_literal(err_invalid_config, .invalid_input, 'sample_count out of range')
	}
	if !memory.check_array_metadata_cap(cfg.sample_count, u64(sizeof(Sample)))
		|| !memory.check_array_metadata_cap(cfg.sample_count, u64(sizeof(counters.CounterDelta))) {
		return errors.new_literal(err_invalid_config, .invalid_input, 'sample_count exceeds array capacity')
	}
	if cfg.max_total_duration_ns == 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'max_total_duration_ns must be > 0')
	}
	if cfg.summary_config.quantile_method == .unset || cfg.summary_config.outlier_policy == .unset
		|| !math.is_finite(cfg.summary_config.trim_fraction) || cfg.summary_config.trim_fraction < 0.0
		|| cfg.summary_config.trim_fraction >= 0.5 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid summary_config')
	}

	protocol := RunProtocol{
		warmup_policy:   cfg.warmup_policy
		batch_policy:    cfg.batch_policy
		overhead_policy: cfg.overhead_policy
		quality_policy:  cfg.quality_policy
		counter_policy:  cfg.counter_policy
		alloc_policy:    cfg.alloc_policy
	}
	protocol.validate()!

	match cfg.warmup_policy {
		.disabled {
			if cfg.warmup_iters != 0 || cfg.warmup_duration_ns != 0 || cfg.warmup_max_iters != 0 {
				return errors.new_literal(err_invalid_config, .invalid_input, 'unused warmup fields must be 0')
			}
		}
		.fixed_iters {
			if cfg.warmup_iters == 0 || cfg.warmup_duration_ns != 0 || cfg.warmup_max_iters != 0 {
				return errors.new_literal(err_invalid_config, .invalid_input, 'invalid fixed_iters warmup configuration')
			}
		}
		.fixed_duration_ns {
			if cfg.warmup_iters != 0 || cfg.warmup_duration_ns == 0 || cfg.warmup_max_iters == 0 {
				return errors.new_literal(err_invalid_config, .invalid_input, 'invalid fixed_duration_ns warmup configuration')
			}
		}
		.unset {}
	}

	match cfg.batch_policy {
		.fixed_iters {
			if cfg.iters_per_sample == 0 || cfg.target_sample_ns != 0
				|| cfg.min_iters_per_sample != 0 || cfg.max_iters_per_sample != 0 {
				return errors.new_literal(err_invalid_config, .invalid_input, 'invalid fixed_iters batch configuration')
			}
		}
		.target_sample_ns {
			if cfg.iters_per_sample != 0 || cfg.target_sample_ns == 0
				|| cfg.min_iters_per_sample == 0
				|| cfg.max_iters_per_sample < cfg.min_iters_per_sample {
				return errors.new_literal(err_invalid_config, .invalid_input, 'invalid target_sample_ns batch configuration')
			}
		}
		.unset {}
	}

	match cfg.overhead_policy {
		.disabled {
			if cfg.overhead_samples != 0 {
				return errors.new_literal(err_invalid_config, .invalid_input, 'overhead_samples must be 0 when disabled')
			}
		}
		.measure_only, .subtract_clamped {
			if cfg.overhead_samples < 3 || cfg.overhead_samples > max_run_samples {
				return errors.new_literal(err_invalid_config, .invalid_input, 'overhead_samples must be in 3..max_run_samples')
			}
		}
		.unset {}
	}

	match cfg.counter_policy {
		.disabled {
			if cfg.counter_set != unsafe { nil } {
				return errors.new_literal(err_invalid_config, .invalid_input, 'counter_set must be nil when disabled')
			}
		}
		.attach_optional, .attach_required {
			if cfg.counter_set == unsafe { nil } {
				return errors.new_literal(err_invalid_config, .invalid_input, 'counter_set required for counter_policy')
			}
			if !cfg.counter_set.is_valid() {
				return errors.new_literal(err_uninitialized, .invalid_input, 'counter_set is uninitialized or closed')
			}
		}
		.unset {}
	}

	match cfg.alloc_policy {
		.disabled {
			if cfg.alloc_tracker != unsafe { nil } {
				return errors.new_literal(err_invalid_config, .invalid_input, 'alloc_tracker must be nil when disabled')
			}
		}
		.attach_tracker {
			if cfg.alloc_tracker == unsafe { nil } {
				return errors.new_literal(err_invalid_config, .invalid_input, 'alloc_tracker required for alloc_policy')
			}
			if !cfg.alloc_tracker.is_valid() {
				return errors.new_literal(err_uninitialized, .invalid_input, 'alloc_tracker is uninitialized')
			}
		}
		.unset {}
	}
	return protocol
}

fn check_run_budget(clk context.MonotonicClockRef, run_start_ns u64, last_clock_ns u64, max_total_ns u64) !(u64, u64) {
	now := clk.now_ns()
	if now < last_clock_ns || now < run_start_ns {
		return errors.new_literal(err_clock_regression, .conflict, 'monotonic clock regressed')
	}
	elapsed := now - run_start_ns
	if elapsed > max_total_ns {
		return errors.new_literal(err_budget_exceeded, .limit_exceeded, 'max_total_duration_ns exceeded')
	}
	return elapsed, now
}

fn call_setup(c Case) ! {
	c.setup(c.user_data) or {
		errors.destroy_error(err)
		return errors.new_literal(err_workload_failed, .conflict, 'benchmark setup failed')
	}
}

fn call_teardown(c Case) {
	if c.teardown != unsafe { nil } {
		c.teardown(c.user_data)
	}
}

struct BatchExecResult {
	elapsed_ns    u64
	last_clock_ns u64
	sink          u64
	quality       QualityObservation
}

fn exec_batch(c Case, clk context.MonotonicClockRef, iters u64, qpol QualityPolicy, last_clock_ns u64) !BatchExecResult {
	per_sample := c.hook_scope == .per_sample
	if per_sample && c.setup != unsafe { nil } {
		call_setup(c)!
	}
	mut teardown_needed := per_sample && c.teardown != unsafe { nil }
	defer {
		if teardown_needed {
			call_teardown(c)
		}
	}

	start_now := clk.now_ns()
	if start_now < last_clock_ns {
		return errors.new_literal(err_clock_regression, .conflict, 'monotonic clock regressed')
	}

	mut b := &Bencher{
		clock:         clk
		iters_val:     iters
		running:       true
		start_ns:      start_now
		last_clock_ns: start_now
	}
	defer {
		unsafe { free(b) }
	}

	c.func(mut b, c.user_data) or {
		if err.code() == err_timer_misuse || err.code() == err_clock_regression {
			return err
		}
		errors.destroy_error(err)
		return errors.new_literal(err_workload_failed, .conflict, 'benchmark workload failed')
	}

	if b.running {
		b.stop_timer()!
	}

	mut q := QualityObservation{}
	if c.quality_check != unsafe { nil } {
		q = c.quality_check(c.user_data) or {
			errors.destroy_error(err)
			return errors.new_literal(err_quality_failed, .conflict, 'quality_check failed')
		}
		if q.has_score && !math.is_finite(q.score) {
			return errors.new_literal(err_invalid_sample, .invalid_input, 'non-finite quality score')
		}
	} else {
		q = QualityObservation{
			checked:       b.has_passed
			passed:        b.has_passed && b.quality_passed
			output_digest: b.output_digest
			has_digest:    b.has_digest
			score:         b.quality_score
			has_score:     b.has_score
		}
	}

	if qpol == .require_pass && (!q.checked || !q.passed) {
		return errors.new_literal(err_quality_failed, .conflict, 'benchmark quality check failed')
	}

	return BatchExecResult{
		elapsed_ns:    b.accumulated_ns
		last_clock_ns: b.last_clock_ns
		sink:          b.sink
		quality:       q
	}
}

fn calibrate_overhead(clk context.MonotonicClockRef, cfg RunConfig, last_clock_ns u64) !(u64, u64) {
	mut ov_buf := []f64{len: cfg.overhead_samples, cap: cfg.overhead_samples}
	defer {
		unsafe { ov_buf.free() }
	}
	mut cur_last := last_clock_ns
	for i := 0; i < cfg.overhead_samples; i++ {
		t0 := clk.now_ns()
		if t0 < cur_last {
			return errors.new_literal(err_clock_regression, .conflict, 'monotonic clock regressed during overhead calibration')
		}
		clobber_memory()
		t1 := clk.now_ns()
		if t1 < t0 {
			return errors.new_literal(err_clock_regression, .conflict, 'monotonic clock regressed during overhead calibration')
		}
		cur_last = t1
		ov_buf[i] = f64(t1 - t0)
	}
	ov_sum := analysis.summarize(ov_buf, cfg.summary_config)!
	if !math.is_finite(ov_sum.p50) || ov_sum.p50 < 0.0 {
		return u64(0), cur_last
	}
	return u64(math.round(ov_sum.p50)), cur_last
}

fn check_required_counters(delta counters.CounterDelta) ! {
	for i := 0; i < delta.len(); i++ {
		entry := delta.at(i)!
		if !entry.has_value() {
			return errors.new_literal(err_metric_unavailable, .unavailable, 'required counter unavailable')
		}
	}
}

struct QualityAccumulator {
mut:
	any_checked     bool
	any_failed      bool
	all_checked     bool = true
	all_have_digest bool = true
	common_digest   u64
	all_have_score  bool = true
	score_sum       f64
}

fn (mut qa QualityAccumulator) record(q QualityObservation, index int) {
	if q.checked {
		qa.any_checked = true
		if !q.passed {
			qa.any_failed = true
		}
	} else {
		qa.all_checked = false
	}
	if !q.has_digest {
		qa.all_have_digest = false
	} else if index == 0 {
		qa.common_digest = q.output_digest
	} else if q.output_digest != qa.common_digest {
		qa.all_have_digest = false
	}
	if !q.has_score {
		qa.all_have_score = false
	} else {
		qa.score_sum += q.score
	}
}

fn (qa QualityAccumulator) finish(sample_count int) !QualityObservation {
	mut agg_score := 0.0
	if qa.all_have_score {
		agg_score = qa.score_sum / f64(sample_count)
		if !math.is_finite(agg_score) {
			return errors.new_literal(err_overflow, .invalid_input, 'aggregated quality score overflow')
		}
	}
	agg_checked := (qa.any_checked && qa.any_failed) || qa.all_checked
	agg_passed := !qa.any_failed && qa.all_checked
	return QualityObservation{
		checked:       agg_checked
		passed:        agg_passed
		output_digest: if qa.all_have_digest { qa.common_digest } else { u64(0) }
		has_digest:    qa.all_have_digest
		score:         agg_score
		has_score:     qa.all_have_score
	}
}

fn add_u64_checked(a u64, b u64) !u64 {
	if b > max_u64 - a {
		return errors.new_literal(err_overflow, .invalid_input, 'u64 addition overflow')
	}
	return a + b
}

fn run_warmup_once(c Case, cfg RunConfig, run_start_ns u64, last_clock_ns u64) !(u64, u64, u64) {
	mut cur_last := last_clock_ns
	mut sink := u64(0)
	mut executed := u64(0)
	if cfg.warmup_policy == .fixed_iters {
		wres := exec_batch(c, cfg.clock, cfg.warmup_iters, .disabled, cur_last)!
		cur_last = wres.last_clock_ns
		sink ^= wres.sink
		executed = cfg.warmup_iters
	} else if cfg.warmup_policy == .fixed_duration_ns {
		mut w_iters := u64(1)
		mut w_elapsed := u64(0)
		for executed < cfg.warmup_max_iters {
			_, cur_last = check_run_budget(cfg.clock, run_start_ns, cur_last, cfg.max_total_duration_ns)!
			rem := cfg.warmup_max_iters - executed
			batch := if w_iters < rem { w_iters } else { rem }
			wres := exec_batch(c, cfg.clock, batch, .disabled, cur_last)!
			cur_last = wres.last_clock_ns
			sink ^= wres.sink
			executed += batch
			if wres.elapsed_ns > max_u64 - w_elapsed {
				w_elapsed = max_u64
			} else {
				w_elapsed += wres.elapsed_ns
			}
			if w_elapsed >= cfg.warmup_duration_ns {
				break
			}
			w_iters = if w_iters > max_u64 / 2 { max_u64 } else { w_iters * 2 }
		}
	}
	return executed, cur_last, sink
}

fn calibrate_iters_for_case(c Case, cfg RunConfig, run_start_ns u64, last_clock_ns u64) !(u64, u64, u64) {
	mut cur_last := last_clock_ns
	mut sink := u64(0)
	mut calibrated_iters := cfg.iters_per_sample
	if cfg.batch_policy == .target_sample_ns {
		mut cur_iters := cfg.min_iters_per_sample
		for step := 0; step < 64; step++ {
			_, cur_last = check_run_budget(cfg.clock, run_start_ns, cur_last, cfg.max_total_duration_ns)!
			bres := exec_batch(c, cfg.clock, cur_iters, .disabled, cur_last)!
			cur_last = bres.last_clock_ns
			sink ^= bres.sink
			if bres.elapsed_ns >= cfg.target_sample_ns || cur_iters >= cfg.max_iters_per_sample {
				calibrated_iters = cur_iters
				break
			}
			if cur_iters > cfg.max_iters_per_sample / 2 {
				cur_iters = cfg.max_iters_per_sample
			} else {
				cur_iters *= 2
			}
			calibrated_iters = cur_iters
		}
	}
	return calibrated_iters, cur_last, sink
}

// run executes c according to cfg and returns a single-owner RunReport.
pub fn run(c Case, cfg RunConfig) !RunReport {
	protocol := validate_run_config(c, cfg)!

	has_counters := cfg.counter_policy == .attach_optional || cfg.counter_policy == .attach_required
	has_alloc := cfg.alloc_policy == .attach_tracker

	mut samples_data := []Sample{cap: cfg.sample_count}
	mut counter_deltas := if has_counters {
		[]counters.CounterDelta{cap: cfg.sample_count}
	} else {
		[]counters.CounterDelta{}
	}
	mut ok := false
	defer {
		if !ok {
			unsafe {
				samples_data.free()
				counter_deltas.free()
			}
		}
	}

	mut ns_buf := []f64{len: cfg.sample_count, cap: cfg.sample_count}
	defer {
		unsafe { ns_buf.free() }
	}
	mut alloc_buf := if has_alloc {
		[]f64{len: cfg.sample_count, cap: cfg.sample_count}
	} else {
		[]f64{}
	}
	defer {
		if alloc_buf.len > 0 {
			unsafe { alloc_buf.free() }
		}
	}
	mut outlier_buf := []analysis.OutlierSeverity{len: cfg.sample_count, cap: cfg.sample_count}
	defer {
		unsafe { outlier_buf.free() }
	}

	run_start_ns := cfg.clock.now_ns()
	mut last_clock_ns := run_start_ns

	mut once_setup_done := false
	if c.hook_scope == .once_per_run && c.setup != unsafe { nil } {
		call_setup(c)!
		once_setup_done = true
	} else if c.hook_scope == .once_per_run {
		once_setup_done = true
	}
	defer {
		if once_setup_done && c.hook_scope == .once_per_run {
			call_teardown(c)
		}
	}

	mut overhead_ns := u64(0)
	has_overhead := cfg.overhead_policy != .disabled
	if has_overhead {
		overhead_ns, last_clock_ns = calibrate_overhead(cfg.clock, cfg, last_clock_ns)!
	}

	_, last_clock_ns = check_run_budget(cfg.clock, run_start_ns, last_clock_ns, cfg.max_total_duration_ns)!

	mut total_sink := u64(0)
	warmup_iters_executed, after_w_last, w_sink := run_warmup_once(c, cfg, run_start_ns,
		last_clock_ns)!
	last_clock_ns = after_w_last
	total_sink ^= w_sink

	_, last_clock_ns = check_run_budget(cfg.clock, run_start_ns, last_clock_ns, cfg.max_total_duration_ns)!

	calibrated_iters, after_c_last, c_sink := calibrate_iters_for_case(c, cfg, run_start_ns,
		last_clock_ns)!
	last_clock_ns = after_c_last
	total_sink ^= c_sink

	mut cs_ptr := unsafe { cfg.counter_set }
	mut tr_ptr := unsafe { cfg.alloc_tracker }
	mut qa := QualityAccumulator{}

	for i := 0; i < cfg.sample_count; i++ {
		_, last_clock_ns = check_run_budget(cfg.clock, run_start_ns, last_clock_ns,
			cfg.max_total_duration_ns)!

		mut c_start := counters.CounterSnapshot{}
		if has_counters {
			c_start = cs_ptr.read()!
		}
		mut a_start := counters.unavailable_alloc_snapshot()
		if has_alloc {
			a_start = tr_ptr.snapshot()!
		}

		res := exec_batch(c, cfg.clock, calibrated_iters, cfg.quality_policy, last_clock_ns)!
		last_clock_ns = res.last_clock_ns
		total_sink ^= res.sink

		if has_counters {
			c_end := cs_ptr.read()!
			c_delta := counters.diff(c_start, c_end)!
			if cfg.counter_policy == .attach_required {
				check_required_counters(c_delta)!
			}
			counter_deltas << c_delta
		}

		mut a_delta := counters.unavailable_alloc_delta()
		if has_alloc {
			a_end := tr_ptr.snapshot()!
			a_delta = counters.diff_alloc(a_start, a_end)!
		}

		effective_ns := if cfg.overhead_policy == .subtract_clamped {
			if res.elapsed_ns > overhead_ns { res.elapsed_ns - overhead_ns } else { u64(0) }
		} else {
			res.elapsed_ns
		}

		s := Sample{
			sample_index:         i
			iters:                calibrated_iters
			raw_elapsed_ns:       res.elapsed_ns
			overhead_ns:          overhead_ns
			has_overhead:         has_overhead
			effective_elapsed_ns: effective_ns
			ops_per_iter:         c.unit_val.ops
			bytes_per_iter:       c.unit_val.bytes
			has_bytes:            c.unit_val.has_bytes_val
			alloc:                a_delta
			quality:              res.quality
			outlier:              .unclassified
			valid:                true
		}
		ns_buf[i] = s.ns_per_op()!
		if has_alloc {
			alloc_buf[i] = s.alloc_bytes_per_op()!
		}
		samples_data << s
		qa.record(res.quality, i)
	}

	total_elapsed_ns, _ := check_run_budget(cfg.clock, run_start_ns, last_clock_ns,
		cfg.max_total_duration_ns)!

	ns_summary := analysis.summarize(ns_buf, cfg.summary_config)!
	analysis.classify_outliers_into(ns_buf, cfg.summary_config, mut outlier_buf)!
	for i := 0; i < cfg.sample_count; i++ {
		prev := samples_data[i]
		samples_data[i] = Sample{
			sample_index:         prev.sample_index
			iters:                prev.iters
			raw_elapsed_ns:       prev.raw_elapsed_ns
			overhead_ns:          prev.overhead_ns
			has_overhead:         prev.has_overhead
			effective_elapsed_ns: prev.effective_elapsed_ns
			ops_per_iter:         prev.ops_per_iter
			bytes_per_iter:       prev.bytes_per_iter
			has_bytes:            prev.has_bytes
			alloc:                prev.alloc
			quality:              prev.quality
			outlier:              outlier_buf[i]
			valid:                prev.valid
		}
	}

	alloc_summary := if has_alloc {
		analysis.summarize(alloc_buf, cfg.summary_config)!
	} else {
		analysis.DistributionSummary{}
	}

	agg_quality := qa.finish(cfg.sample_count)!

	ok = true
	return RunReport{
		case_name:                   c.name_lbl
		env:                         c.env_val
		unit:                        c.unit_val
		protocol:                    protocol
		warmup_iters_executed:       warmup_iters_executed
		calibrated_iters_per_sample: calibrated_iters
		overhead_per_sample_ns:      overhead_ns
		has_overhead:                has_overhead
		total_elapsed_ns:            total_elapsed_ns
		ns_per_op_summary:           ns_summary
		alloc_bytes_per_op_summary:  alloc_summary
		quality:                     agg_quality
		work_sink:                   total_sink
		has_counters:                has_counters
		valid:                       true
		samples_data:                samples_data
		counter_deltas:              counter_deltas
	}
}

pub enum PairedOrderPolicy {
	unset
	balanced_randomized
	independent_coin
}

pub enum PairedBlockOrder {
	unset
	ab
	ba
}

pub enum PairedWarmupScope {
	unset
	disabled
	once_before_blocks
	per_block
}

pub struct PairedRunConfig {
pub:
	corpus_id    string
	seed         check.Seed
	order_policy PairedOrderPolicy
	warmup_scope PairedWarmupScope
	env_policy   EnvCompatibilityPolicy
	run_config   RunConfig
}

pub struct PairedBlockRecord {
pub:
	block_index             int
	order                   PairedBlockOrder
	corpus_id               Label
	baseline_variant        Label
	candidate_variant       Label
	first_variant           Label
	second_variant          Label
	baseline_exec_position  int
	candidate_exec_position int
	baseline_sample         Sample
	candidate_sample        Sample
	valid                   bool
}

pub struct PairedRunReport {
pub:
	corpus_id                       Label
	seed                            check.Seed
	order_policy                    PairedOrderPolicy
	warmup_scope                    PairedWarmupScope
	env_compat                      EnvCompatibilityReport
	baseline_name                   Label
	candidate_name                  Label
	baseline_env                    Environment
	candidate_env                   Environment
	baseline_unit                   FunctionalUnit
	candidate_unit                  FunctionalUnit
	protocol                        RunProtocol
	ab_block_count                  int
	ba_block_count                  int
	baseline_warmup_iters_executed  u64
	candidate_warmup_iters_executed u64
	baseline_calibrated_iters       u64
	candidate_calibrated_iters      u64
	overhead_per_sample_ns          u64
	has_overhead                    bool
	total_elapsed_ns                u64
	baseline_ns_per_op_summary      analysis.DistributionSummary
	candidate_ns_per_op_summary     analysis.DistributionSummary
	baseline_alloc_bytes_summary    analysis.DistributionSummary
	candidate_alloc_bytes_summary   analysis.DistributionSummary
	baseline_quality                QualityObservation
	candidate_quality               QualityObservation
	work_sink                       u64
	has_counters                    bool
	valid                           bool
mut:
	blocks_data              []PairedBlockRecord
	baseline_counter_deltas  []counters.CounterDelta
	candidate_counter_deltas []counters.CounterDelta
}

fn validate_paired_run_config(baseline Case, candidate Case, cfg PairedRunConfig) !(Label, RunProtocol, EnvCompatibilityReport) {
	corpus_lbl := new_label(cfg.corpus_id) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid corpus_id')
	}
	if !cfg.seed.is_valid() {
		return errors.new_literal(err_invalid_config, .invalid_input, 'paired run requires valid check.Seed')
	}
	if cfg.order_policy !in [.balanced_randomized, .independent_coin] {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid paired order_policy')
	}
	if cfg.warmup_scope !in [.disabled, .once_before_blocks, .per_block] {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid paired warmup_scope')
	}
	if cfg.env_policy == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'unset env_policy')
	}
	if cfg.env_policy == .allow_cross_machine {
		return errors.new_literal(err_invalid_config, .invalid_input, 'paired run requires same-host env_policy (strict_identical or same_arch_and_config)')
	}

	protocol := validate_run_config(baseline, cfg.run_config)!
	_ = validate_run_config(candidate, cfg.run_config)!

	if cfg.warmup_scope == .disabled && cfg.run_config.warmup_policy != .disabled {
		return errors.new_literal(err_invalid_config, .invalid_input, 'warmup_scope .disabled requires warmup_policy .disabled')
	}
	if cfg.warmup_scope != .disabled && cfg.run_config.warmup_policy == .disabled {
		return errors.new_literal(err_invalid_config, .invalid_input, 'active warmup_scope requires non-disabled warmup_policy')
	}

	block_count := cfg.run_config.sample_count
	if block_count < 2 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'paired run requires sample_count >= 2')
	}
	if cfg.order_policy == .balanced_randomized && (block_count % 2) != 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'balanced_randomized requires even sample_count >= 2')
	}
	if !memory.check_array_metadata_cap(block_count, u64(sizeof(PairedBlockRecord))) {
		return errors.new_literal(err_invalid_config, .invalid_input, 'block_count exceeds array capacity')
	}

	env_compat := check_environment_compatibility(baseline.env_val, candidate.env_val,
		cfg.env_policy)!
	if !env_compat.compatible {
		return errors.new_literal(err_environment_mismatch, .conflict, 'paired cases have incompatible environments')
	}
	if !baseline.unit_val.compatible_with(candidate.unit_val) {
		return errors.new_literal(err_unit_mismatch, .conflict, 'paired cases have incompatible functional units')
	}

	return corpus_lbl, protocol, env_compat
}

// run_paired executes baseline and candidate in deterministic randomized AB/BA paired blocks,
// recording block index, execution order, corpus/variant identity, and separating warmup from measurement.
pub fn run_paired(baseline Case, candidate Case, cfg PairedRunConfig) !PairedRunReport {
	corpus_lbl, protocol, env_compat := validate_paired_run_config(baseline, candidate,
		cfg)!
	rcfg := cfg.run_config
	block_count := rcfg.sample_count
	has_counters := rcfg.counter_policy == .attach_optional
		|| rcfg.counter_policy == .attach_required
	has_alloc := rcfg.alloc_policy == .attach_tracker

	mut orders := []PairedBlockOrder{len: block_count, cap: block_count}
	defer {
		unsafe { orders.free() }
	}
	mut rng := cfg.seed.rng()!
	mut ab_count := 0
	mut ba_count := 0
	if cfg.order_policy == .balanced_randomized {
		half := block_count / 2
		for i := 0; i < half; i++ {
			orders[i] = .ab
		}
		for i := half; i < block_count; i++ {
			orders[i] = .ba
		}
		for i := block_count - 1; i > 0; i-- {
			j := int(rng.next_u64_bounded(u64(i + 1))!)
			tmp := orders[i]
			orders[i] = orders[j]
			orders[j] = tmp
		}
		ab_count = half
		ba_count = half
	} else {
		for i := 0; i < block_count; i++ {
			coin := rng.next_u64_bounded(u64(2))!
			if coin == 0 {
				orders[i] = .ab
				ab_count++
			} else {
				orders[i] = .ba
				ba_count++
			}
		}
	}

	mut blocks_data := []PairedBlockRecord{cap: block_count}
	mut base_counter_deltas := if has_counters {
		[]counters.CounterDelta{cap: block_count}
	} else {
		[]counters.CounterDelta{}
	}
	mut cand_counter_deltas := if has_counters {
		[]counters.CounterDelta{cap: block_count}
	} else {
		[]counters.CounterDelta{}
	}
	mut ok := false
	defer {
		if !ok {
			unsafe {
				blocks_data.free()
				base_counter_deltas.free()
				cand_counter_deltas.free()
			}
		}
	}

	mut base_ns_buf := []f64{len: block_count, cap: block_count}
	defer {
		unsafe { base_ns_buf.free() }
	}
	mut cand_ns_buf := []f64{len: block_count, cap: block_count}
	defer {
		unsafe { cand_ns_buf.free() }
	}
	mut base_alloc_buf := if has_alloc {
		[]f64{len: block_count, cap: block_count}
	} else {
		[]f64{}
	}
	defer {
		if base_alloc_buf.len > 0 {
			unsafe { base_alloc_buf.free() }
		}
	}
	mut cand_alloc_buf := if has_alloc {
		[]f64{len: block_count, cap: block_count}
	} else {
		[]f64{}
	}
	defer {
		if cand_alloc_buf.len > 0 {
			unsafe { cand_alloc_buf.free() }
		}
	}
	mut base_outlier_buf := []analysis.OutlierSeverity{len: block_count, cap: block_count}
	defer {
		unsafe { base_outlier_buf.free() }
	}
	mut cand_outlier_buf := []analysis.OutlierSeverity{len: block_count, cap: block_count}
	defer {
		unsafe { cand_outlier_buf.free() }
	}

	run_start_ns := rcfg.clock.now_ns()
	mut last_clock_ns := run_start_ns

	mut base_once_done := false
	if baseline.hook_scope == .once_per_run && baseline.setup != unsafe { nil } {
		call_setup(baseline)!
		base_once_done = true
	} else if baseline.hook_scope == .once_per_run {
		base_once_done = true
	}
	defer {
		if base_once_done && baseline.hook_scope == .once_per_run {
			call_teardown(baseline)
		}
	}

	mut cand_once_done := false
	if candidate.hook_scope == .once_per_run && candidate.setup != unsafe { nil } {
		call_setup(candidate)!
		cand_once_done = true
	} else if candidate.hook_scope == .once_per_run {
		cand_once_done = true
	}
	defer {
		if cand_once_done && candidate.hook_scope == .once_per_run {
			call_teardown(candidate)
		}
	}

	mut overhead_ns := u64(0)
	has_overhead := rcfg.overhead_policy != .disabled
	if has_overhead {
		overhead_ns, last_clock_ns = calibrate_overhead(rcfg.clock, rcfg, last_clock_ns)!
	}

	_, last_clock_ns = check_run_budget(rcfg.clock, run_start_ns, last_clock_ns, rcfg.max_total_duration_ns)!

	mut total_sink := u64(0)
	mut base_warmup_iters := u64(0)
	mut cand_warmup_iters := u64(0)

	if cfg.warmup_scope == .once_before_blocks {
		first_ord := orders[0]
		for pos := 0; pos < 2; pos++ {
			is_base := (first_ord == .ab && pos == 0) || (first_ord == .ba && pos == 1)
			target := if is_base { baseline } else { candidate }
			w_exec, next_last, w_sink := run_warmup_once(target, rcfg, run_start_ns, last_clock_ns)!
			last_clock_ns = next_last
			total_sink ^= w_sink
			if is_base {
				base_warmup_iters = add_u64_checked(base_warmup_iters, w_exec)!
			} else {
				cand_warmup_iters = add_u64_checked(cand_warmup_iters, w_exec)!
			}
			_, last_clock_ns = check_run_budget(rcfg.clock, run_start_ns, last_clock_ns,
				rcfg.max_total_duration_ns)!
		}
	}

	mut base_cal_iters := rcfg.iters_per_sample
	mut cand_cal_iters := rcfg.iters_per_sample
	if rcfg.batch_policy == .target_sample_ns {
		first_ord := orders[0]
		for pos := 0; pos < 2; pos++ {
			is_base := (first_ord == .ab && pos == 0) || (first_ord == .ba && pos == 1)
			target := if is_base { baseline } else { candidate }
			cal, next_last, c_sink := calibrate_iters_for_case(target, rcfg, run_start_ns,
				last_clock_ns)!
			last_clock_ns = next_last
			total_sink ^= c_sink
			if is_base {
				base_cal_iters = cal
			} else {
				cand_cal_iters = cal
			}
		}
	}

	mut cs_ptr := unsafe { rcfg.counter_set }
	mut tr_ptr := unsafe { rcfg.alloc_tracker }
	mut base_qa := QualityAccumulator{}
	mut cand_qa := QualityAccumulator{}

	for i := 0; i < block_count; i++ {
		_, last_clock_ns = check_run_budget(rcfg.clock, run_start_ns, last_clock_ns,
			rcfg.max_total_duration_ns)!

		ord := orders[i]
		mut base_sample := Sample{}
		mut cand_sample := Sample{}

		for pos := 0; pos < 2; pos++ {
			_, last_clock_ns = check_run_budget(rcfg.clock, run_start_ns, last_clock_ns,
				rcfg.max_total_duration_ns)!
			is_base := (ord == .ab && pos == 0) || (ord == .ba && pos == 1)
			target := if is_base { baseline } else { candidate }
			target_iters := if is_base { base_cal_iters } else { cand_cal_iters }

			if cfg.warmup_scope == .per_block {
				w_exec, next_last, w_sink := run_warmup_once(target, rcfg, run_start_ns,
					last_clock_ns)!
				last_clock_ns = next_last
				total_sink ^= w_sink
				if is_base {
					base_warmup_iters = add_u64_checked(base_warmup_iters, w_exec)!
				} else {
					cand_warmup_iters = add_u64_checked(cand_warmup_iters, w_exec)!
				}
				_, last_clock_ns = check_run_budget(rcfg.clock, run_start_ns, last_clock_ns,
					rcfg.max_total_duration_ns)!
			}

			mut c_start := counters.CounterSnapshot{}
			if has_counters {
				c_start = cs_ptr.read()!
			}
			mut a_start := counters.unavailable_alloc_snapshot()
			if has_alloc {
				a_start = tr_ptr.snapshot()!
			}

			res := exec_batch(target, rcfg.clock, target_iters, rcfg.quality_policy, last_clock_ns)!
			last_clock_ns = res.last_clock_ns
			total_sink ^= res.sink

			if has_counters {
				c_end := cs_ptr.read()!
				c_delta := counters.diff(c_start, c_end)!
				if rcfg.counter_policy == .attach_required {
					check_required_counters(c_delta)!
				}
				if is_base {
					base_counter_deltas << c_delta
				} else {
					cand_counter_deltas << c_delta
				}
			}

			mut a_delta := counters.unavailable_alloc_delta()
			if has_alloc {
				a_end := tr_ptr.snapshot()!
				a_delta = counters.diff_alloc(a_start, a_end)!
			}

			effective_ns := if rcfg.overhead_policy == .subtract_clamped {
				if res.elapsed_ns > overhead_ns { res.elapsed_ns - overhead_ns } else { u64(0) }
			} else {
				res.elapsed_ns
			}

			s := Sample{
				sample_index:         i
				iters:                target_iters
				raw_elapsed_ns:       res.elapsed_ns
				overhead_ns:          overhead_ns
				has_overhead:         has_overhead
				effective_elapsed_ns: effective_ns
				ops_per_iter:         target.unit_val.ops
				bytes_per_iter:       target.unit_val.bytes
				has_bytes:            target.unit_val.has_bytes_val
				alloc:                a_delta
				quality:              res.quality
				outlier:              .unclassified
				valid:                true
			}
			ns_val := s.ns_per_op()!
			if is_base {
				base_ns_buf[i] = ns_val
				if has_alloc {
					base_alloc_buf[i] = s.alloc_bytes_per_op()!
				}
				base_sample = s
				base_qa.record(res.quality, i)
			} else {
				cand_ns_buf[i] = ns_val
				if has_alloc {
					cand_alloc_buf[i] = s.alloc_bytes_per_op()!
				}
				cand_sample = s
				cand_qa.record(res.quality, i)
			}
		}

		blocks_data << PairedBlockRecord{
			block_index:             i
			order:                   ord
			corpus_id:               corpus_lbl
			baseline_variant:        baseline.name_lbl
			candidate_variant:       candidate.name_lbl
			first_variant:           if ord == .ab { baseline.name_lbl } else { candidate.name_lbl }
			second_variant:          if ord == .ab { candidate.name_lbl } else { baseline.name_lbl }
			baseline_exec_position:  if ord == .ab { 0 } else { 1 }
			candidate_exec_position: if ord == .ab { 1 } else { 0 }
			baseline_sample:         base_sample
			candidate_sample:        cand_sample
			valid:                   true
		}
	}

	total_elapsed_ns, _ := check_run_budget(rcfg.clock, run_start_ns, last_clock_ns,
		rcfg.max_total_duration_ns)!

	base_ns_sum := analysis.summarize(base_ns_buf, rcfg.summary_config)!
	cand_ns_sum := analysis.summarize(cand_ns_buf, rcfg.summary_config)!
	analysis.classify_outliers_into(base_ns_buf, rcfg.summary_config, mut base_outlier_buf)!
	analysis.classify_outliers_into(cand_ns_buf, rcfg.summary_config, mut cand_outlier_buf)!
	for i := 0; i < block_count; i++ {
		prev := blocks_data[i]
		pb := prev.baseline_sample
		pc := prev.candidate_sample
		blocks_data[i] = PairedBlockRecord{
			block_index:             prev.block_index
			order:                   prev.order
			corpus_id:               prev.corpus_id
			baseline_variant:        prev.baseline_variant
			candidate_variant:       prev.candidate_variant
			first_variant:           prev.first_variant
			second_variant:          prev.second_variant
			baseline_exec_position:  prev.baseline_exec_position
			candidate_exec_position: prev.candidate_exec_position
			baseline_sample:         Sample{
				sample_index:         pb.sample_index
				iters:                pb.iters
				raw_elapsed_ns:       pb.raw_elapsed_ns
				overhead_ns:          pb.overhead_ns
				has_overhead:         pb.has_overhead
				effective_elapsed_ns: pb.effective_elapsed_ns
				ops_per_iter:         pb.ops_per_iter
				bytes_per_iter:       pb.bytes_per_iter
				has_bytes:            pb.has_bytes
				alloc:                pb.alloc
				quality:              pb.quality
				outlier:              base_outlier_buf[i]
				valid:                pb.valid
			}
			candidate_sample:        Sample{
				sample_index:         pc.sample_index
				iters:                pc.iters
				raw_elapsed_ns:       pc.raw_elapsed_ns
				overhead_ns:          pc.overhead_ns
				has_overhead:         pc.has_overhead
				effective_elapsed_ns: pc.effective_elapsed_ns
				ops_per_iter:         pc.ops_per_iter
				bytes_per_iter:       pc.bytes_per_iter
				has_bytes:            pc.has_bytes
				alloc:                pc.alloc
				quality:              pc.quality
				outlier:              cand_outlier_buf[i]
				valid:                pc.valid
			}
			valid:                   prev.valid
		}
	}

	base_alloc_sum := if has_alloc {
		analysis.summarize(base_alloc_buf, rcfg.summary_config)!
	} else {
		analysis.DistributionSummary{}
	}
	cand_alloc_sum := if has_alloc {
		analysis.summarize(cand_alloc_buf, rcfg.summary_config)!
	} else {
		analysis.DistributionSummary{}
	}

	base_quality := base_qa.finish(block_count)!
	cand_quality := cand_qa.finish(block_count)!

	ok = true
	return PairedRunReport{
		corpus_id:                       corpus_lbl
		seed:                            cfg.seed
		order_policy:                    cfg.order_policy
		warmup_scope:                    cfg.warmup_scope
		env_compat:                      env_compat
		baseline_name:                   baseline.name_lbl
		candidate_name:                  candidate.name_lbl
		baseline_env:                    baseline.env_val
		candidate_env:                   candidate.env_val
		baseline_unit:                   baseline.unit_val
		candidate_unit:                  candidate.unit_val
		protocol:                        protocol
		ab_block_count:                  ab_count
		ba_block_count:                  ba_count
		baseline_warmup_iters_executed:  base_warmup_iters
		candidate_warmup_iters_executed: cand_warmup_iters
		baseline_calibrated_iters:       base_cal_iters
		candidate_calibrated_iters:      cand_cal_iters
		overhead_per_sample_ns:          overhead_ns
		has_overhead:                    has_overhead
		total_elapsed_ns:                total_elapsed_ns
		baseline_ns_per_op_summary:      base_ns_sum
		candidate_ns_per_op_summary:     cand_ns_sum
		baseline_alloc_bytes_summary:    base_alloc_sum
		candidate_alloc_bytes_summary:   cand_alloc_sum
		baseline_quality:                base_quality
		candidate_quality:               cand_quality
		work_sink:                       total_sink
		has_counters:                    has_counters
		valid:                           true
		blocks_data:                     blocks_data
		baseline_counter_deltas:         base_counter_deltas
		candidate_counter_deltas:        cand_counter_deltas
	}
}

// is_valid reports whether r is a live, valid PairedRunReport.
pub fn (r &PairedRunReport) is_valid() bool {
	return r != unsafe { nil } && r.valid && r.blocks_data.len > 0
}

// block_count returns the number of paired blocks in r (0 when invalid).
pub fn (r &PairedRunReport) block_count() int {
	if !r.is_valid() {
		return 0
	}
	return r.blocks_data.len
}

// block_at returns the PairedBlockRecord at index.
pub fn (r &PairedRunReport) block_at(index int) !PairedBlockRecord {
	if !r.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized paired run report')
	}
	if index < 0 || index >= r.blocks_data.len {
		return errors.new_literal(err_invalid_sample, .invalid_input, 'block index out of bounds')
	}
	return r.blocks_data[index]
}

// blocks_view returns a borrowed non-owning view of the report's block records (never free).
pub fn (r &PairedRunReport) blocks_view() []PairedBlockRecord {
	if !r.is_valid() {
		return []PairedBlockRecord{}
	}
	return r.blocks_data
}

// baseline_sample_at returns the baseline Sample recorded in block index.
pub fn (r &PairedRunReport) baseline_sample_at(index int) !Sample {
	blk := r.block_at(index)!
	return blk.baseline_sample
}

// candidate_sample_at returns the candidate Sample recorded in block index.
pub fn (r &PairedRunReport) candidate_sample_at(index int) !Sample {
	blk := r.block_at(index)!
	return blk.candidate_sample
}

// baseline_counter_delta_at returns the baseline CounterDelta for block index when counters were attached.
pub fn (r &PairedRunReport) baseline_counter_delta_at(index int) !counters.CounterDelta {
	if !r.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized paired run report')
	}
	if !r.has_counters {
		return errors.new_literal(err_metric_unavailable, .unavailable, 'counters not attached to paired run')
	}
	if index < 0 || index >= r.baseline_counter_deltas.len {
		return errors.new_literal(err_invalid_sample, .invalid_input, 'counter delta index out of bounds')
	}
	return r.baseline_counter_deltas[index]
}

// candidate_counter_delta_at returns the candidate CounterDelta for block index when counters were attached.
pub fn (r &PairedRunReport) candidate_counter_delta_at(index int) !counters.CounterDelta {
	if !r.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized paired run report')
	}
	if !r.has_counters {
		return errors.new_literal(err_metric_unavailable, .unavailable, 'counters not attached to paired run')
	}
	if index < 0 || index >= r.candidate_counter_deltas.len {
		return errors.new_literal(err_invalid_sample, .invalid_input, 'counter delta index out of bounds')
	}
	return r.candidate_counter_deltas[index]
}

// copy_paired_metric_into validates all paired samples and both destination buffers before writing.
pub fn (r &PairedRunReport) copy_paired_metric_into(metric MetricKind, mut baseline_dst []f64, mut candidate_dst []f64) !int {
	if !r.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized paired run report')
	}
	if metric == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'unset metric kind')
	}
	n := r.blocks_data.len
	if baseline_dst.len < n || candidate_dst.len < n {
		return errors.new_literal(err_buffer_too_small, .invalid_input, 'destination buffer smaller than block_count')
	}
	span_bytes := u64(n) * u64(sizeof(f64))
	base_start := u64(uint(baseline_dst.data))
	cand_start := u64(uint(candidate_dst.data))
	dist := if base_start >= cand_start { base_start - cand_start } else { cand_start - base_start }
	if dist < span_bytes {
		return errors.new_literal(err_invalid_config, .invalid_input, 'baseline_dst and candidate_dst must not overlap')
	}
	for i := 0; i < n; i++ {
		_ = sample_metric_value(r.blocks_data[i].baseline_sample, metric)!
		_ = sample_metric_value(r.blocks_data[i].candidate_sample, metric)!
	}
	for i := 0; i < n; i++ {
		baseline_dst[i] = sample_metric_value(r.blocks_data[i].baseline_sample, metric)!
		candidate_dst[i] = sample_metric_value(r.blocks_data[i].candidate_sample, metric)!
	}
	return n
}

// destroy frees owned paired block/counter buffers and zeroes r idempotently.
pub fn (mut r PairedRunReport) destroy() {
	if r.blocks_data.len > 0 || r.blocks_data.cap > 0 {
		unsafe { r.blocks_data.free() }
	}
	if r.baseline_counter_deltas.len > 0 || r.baseline_counter_deltas.cap > 0 {
		unsafe { r.baseline_counter_deltas.free() }
	}
	if r.candidate_counter_deltas.len > 0 || r.candidate_counter_deltas.cap > 0 {
		unsafe { r.candidate_counter_deltas.free() }
	}
	r = PairedRunReport{}
}

// is_valid reports whether r is a live, valid RunReport.
pub fn (r &RunReport) is_valid() bool {
	return r != unsafe { nil } && r.valid && r.samples_data.len > 0
}

// sample_count returns the number of samples in r (0 when invalid).
pub fn (r &RunReport) sample_count() int {
	if !r.is_valid() {
		return 0
	}
	return r.samples_data.len
}

// sample_at returns the Sample at index.
pub fn (r &RunReport) sample_at(index int) !Sample {
	if !r.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized run report')
	}
	if index < 0 || index >= r.samples_data.len {
		return errors.new_literal(err_invalid_sample, .invalid_input, 'sample index out of bounds')
	}
	return r.samples_data[index]
}

// counter_delta_at returns the CounterDelta at index when counters were attached.
pub fn (r &RunReport) counter_delta_at(index int) !counters.CounterDelta {
	if !r.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized run report')
	}
	if !r.has_counters {
		return errors.new_literal(err_metric_unavailable, .unavailable, 'counters not attached to run')
	}
	if index < 0 || index >= r.counter_deltas.len {
		return errors.new_literal(err_invalid_sample, .invalid_input, 'counter delta index out of bounds')
	}
	return r.counter_deltas[index]
}

// samples_view returns a borrowed non-owning view of the report's samples (never free).
pub fn (r &RunReport) samples_view() []Sample {
	if !r.is_valid() {
		return []Sample{}
	}
	return r.samples_data
}

fn sample_metric_value(s Sample, metric MetricKind) !f64 {
	return match metric {
		.ns_per_op { s.ns_per_op() }
		.ops_per_sec { s.ops_per_sec() }
		.bytes_per_sec { s.bytes_per_sec() }
		.alloc_bytes_per_op { s.alloc_bytes_per_op() }
		.allocs_per_op { s.allocs_per_op() }
		.unset { errors.new_literal(err_invalid_config, .invalid_input, 'unset metric kind') }
	}
}

// copy_ns_per_op_into copies ns_per_op for all samples into dst atomically.
pub fn (r &RunReport) copy_ns_per_op_into(mut dst []f64) !int {
	return r.copy_metric_into(.ns_per_op, mut dst)
}

// copy_metric_into validates all samples and dst.len before writing any value to dst.
pub fn (r &RunReport) copy_metric_into(metric MetricKind, mut dst []f64) !int {
	if !r.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized run report')
	}
	if metric == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'unset metric kind')
	}
	n := r.samples_data.len
	if dst.len < n {
		return errors.new_literal(err_buffer_too_small, .invalid_input, 'destination buffer smaller than sample_count')
	}
	for i := 0; i < n; i++ {
		_ = sample_metric_value(r.samples_data[i], metric)!
	}
	for i := 0; i < n; i++ {
		dst[i] = sample_metric_value(r.samples_data[i], metric)!
	}
	return n
}

// destroy frees owned sample/counter buffers and zeroes r idempotently.
pub fn (mut r RunReport) destroy() {
	if r.samples_data.len > 0 || r.samples_data.cap > 0 {
		unsafe { r.samples_data.free() }
	}
	if r.counter_deltas.len > 0 || r.counter_deltas.cap > 0 {
		unsafe { r.counter_deltas.free() }
	}
	r = RunReport{}
}
