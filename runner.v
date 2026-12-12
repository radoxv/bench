module bench

import base.context
import base.errors
import bench.analysis
import bench.counters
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
	mut warmup_iters_executed := u64(0)

	if cfg.warmup_policy == .fixed_iters {
		wres := exec_batch(c, cfg.clock, cfg.warmup_iters, .disabled, last_clock_ns)!
		last_clock_ns = wres.last_clock_ns
		total_sink ^= wres.sink
		warmup_iters_executed = cfg.warmup_iters
	} else if cfg.warmup_policy == .fixed_duration_ns {
		mut w_iters := u64(1)
		mut w_elapsed := u64(0)
		for warmup_iters_executed < cfg.warmup_max_iters {
			_, last_clock_ns = check_run_budget(cfg.clock, run_start_ns, last_clock_ns,
				cfg.max_total_duration_ns)!
			rem := cfg.warmup_max_iters - warmup_iters_executed
			batch := if w_iters < rem { w_iters } else { rem }
			wres := exec_batch(c, cfg.clock, batch, .disabled, last_clock_ns)!
			last_clock_ns = wres.last_clock_ns
			total_sink ^= wres.sink
			warmup_iters_executed += batch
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

	_, last_clock_ns = check_run_budget(cfg.clock, run_start_ns, last_clock_ns, cfg.max_total_duration_ns)!

	mut calibrated_iters := cfg.iters_per_sample
	if cfg.batch_policy == .target_sample_ns {
		mut cur_iters := cfg.min_iters_per_sample
		for step := 0; step < 64; step++ {
			_, last_clock_ns = check_run_budget(cfg.clock, run_start_ns, last_clock_ns,
				cfg.max_total_duration_ns)!
			bres := exec_batch(c, cfg.clock, cur_iters, .disabled, last_clock_ns)!
			last_clock_ns = bres.last_clock_ns
			total_sink ^= bres.sink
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

	mut cs_ptr := unsafe { cfg.counter_set }
	mut tr_ptr := unsafe { cfg.alloc_tracker }

	mut any_checked := false
	mut any_failed := false
	mut all_checked := true
	mut all_have_digest := true
	mut common_digest := u64(0)
	mut all_have_score := true
	mut score_sum := 0.0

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

		mut c_delta := counters.empty_delta()
		if has_counters {
			c_end := cs_ptr.read()!
			c_delta = counters.diff(c_start, c_end)!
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

		if res.quality.checked {
			any_checked = true
			if !res.quality.passed {
				any_failed = true
			}
		} else {
			all_checked = false
		}
		if !res.quality.has_digest {
			all_have_digest = false
		} else if i == 0 {
			common_digest = res.quality.output_digest
		} else if res.quality.output_digest != common_digest {
			all_have_digest = false
		}
		if !res.quality.has_score {
			all_have_score = false
		} else {
			score_sum += res.quality.score
		}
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

	mut agg_score := 0.0
	mut agg_has_score := all_have_score
	if agg_has_score {
		agg_score = score_sum / f64(cfg.sample_count)
		if !math.is_finite(agg_score) {
			return errors.new_literal(err_overflow, .invalid_input, 'aggregated quality score overflow')
		}
	}

	agg_checked := (any_checked && any_failed) || all_checked
	agg_passed := !any_failed && all_checked
	agg_quality := QualityObservation{
		checked:       agg_checked
		passed:        agg_passed
		output_digest: if all_have_digest { common_digest } else { u64(0) }
		has_digest:    all_have_digest
		score:         agg_score
		has_score:     agg_has_score
	}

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
