module bench

import base.errors
import base.realtime
import kernels.cpu

pub enum BuildProfile {
	unset
	debug
	release_prod
	sanitizer
}

pub enum ClockKind {
	unset
	os_monotonic
	manual_virtual
}

pub enum EnvCompatibilityPolicy {
	unset
	strict_identical
	same_arch_and_config
	allow_cross_machine
}

pub struct EnvironmentConfig {
pub:
	os_label        string
	toolchain_label string
	memory_mode     realtime.MemoryMode
	build_profile   BuildProfile
	clock_kind      ClockKind
	machine_tag     string
}

pub struct EnvironmentSpec {
pub:
	arch             cpu.Arch
	cpu_feature_bits u64
	logical_cores    int
	physical_cores   int
	physical_known   bool
	is_uniform       bool
	uniform_known    bool
	cache_line_bytes u32
	cache_line_known bool
	l1d_bytes        u64
	l1d_known        bool
	l2_bytes         u64
	l2_known         bool
	l3_bytes         u64
	l3_known         bool
	pointer_bits     int
	is_little_endian bool
	os_label         string
	toolchain_label  string
	memory_mode      realtime.MemoryMode
	build_profile    BuildProfile
	clock_kind       ClockKind
	machine_tag      string
}

pub struct Environment {
	arch_val             cpu.Arch
	cpu_feature_bits_val u64
	logical_cores_val    int
	physical_cores_val   int
	physical_known_val   bool
	is_uniform_val       bool
	uniform_known_val    bool
	cache_line_bytes_val u32
	cache_line_known_val bool
	l1d_bytes_val        u64
	l1d_known_val        bool
	l2_bytes_val         u64
	l2_known_val         bool
	l3_bytes_val         u64
	l3_known_val         bool
	pointer_bits_val     int
	is_little_endian_val bool
	os_lbl               Label
	toolchain_lbl        Label
	mem_mode             realtime.MemoryMode
	build_prof           BuildProfile
	clk_kind             ClockKind
	mach_tag             Label
	valid                bool
}

pub struct EnvCompatibilityReport {
pub:
	compatible           bool
	arch_match           bool
	isa_match            bool
	topology_match       bool
	cache_match          bool
	pointer_endian_match bool
	os_match             bool
	toolchain_match      bool
	memory_mode_match    bool
	build_profile_match  bool
	clock_kind_match     bool
	machine_tag_match    bool
}

// compiled_memory_mode returns .gc_default under Boehm GC and .gc_none under -gc none.
pub fn compiled_memory_mode() realtime.MemoryMode {
	$if gcboehm ? {
		return .gc_default
	} $else {
		return .gc_none
	}
}

fn env_required_label(text string) !Label {
	return new_label(text) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_environment, .invalid_input, 'invalid required environment label')
	}
}

fn env_optional_label(text string) !Label {
	return new_optional_label(text) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_environment, .invalid_input, 'invalid optional environment label')
	}
}

fn is_valid_cache_line(bytes u32) bool {
	return bytes >= 16 && (bytes & (bytes - 1)) == 0
}

// capture_environment probes host CPU/topology/cache geometry and binds explicit build/clock metadata.
pub fn capture_environment(cfg EnvironmentConfig) !Environment {
	if cfg.memory_mode == .unset || cfg.memory_mode != compiled_memory_mode() {
		return errors.new_literal(err_invalid_environment, .invalid_input, 'memory_mode does not match compiled memory mode')
	}
	if cfg.build_profile == .unset || cfg.clock_kind == .unset {
		return errors.new_literal(err_invalid_environment, .invalid_input, 'unset build_profile or clock_kind')
	}
	os_lbl := env_required_label(cfg.os_label)!
	tc_lbl := env_required_label(cfg.toolchain_label)!
	mach_lbl := env_optional_label(cfg.machine_tag)!

	feats := cpu.features()
	topo := cpu.topology()
	cache := cpu.cache_info()

	logical := if topo.logical_cores > 0 { topo.logical_cores } else { 1 }
	phys_known := topo.physical_known && topo.physical_cores >= 1 && topo.physical_cores <= logical
	phys := if phys_known { topo.physical_cores } else { 0 }
	unif_known := topo.uniform_known
	is_unif := unif_known && topo.is_uniform

	mut cache_line_bytes := u32(0)
	mut cache_line_known := false
	if ls := cache.line_size() {
		if is_valid_cache_line(ls) {
			cache_line_bytes = ls
			cache_line_known = true
		}
	}

	mut l1d_bytes := u64(0)
	mut l1d_known := false
	if v := cache.l1d() {
		if v > 0 {
			l1d_bytes = v
			l1d_known = true
		}
	}

	mut l2_bytes := u64(0)
	mut l2_known := false
	if v := cache.l2() {
		if v > 0 {
			l2_bytes = v
			l2_known = true
		}
	}

	mut l3_bytes := u64(0)
	mut l3_known := false
	if v := cache.l3() {
		if v > 0 {
			l3_bytes = v
			l3_known = true
		}
	}

	ptr_bits := feats.pointer_bits()
	if ptr_bits != 32 && ptr_bits != 64 {
		return errors.new_literal(err_invalid_environment, .invalid_input, 'unsupported pointer bit width')
	}

	return Environment{
		arch_val:             feats.arch()
		cpu_feature_bits_val: feats.bits()
		logical_cores_val:    logical
		physical_cores_val:   phys
		physical_known_val:   phys_known
		is_uniform_val:       is_unif
		uniform_known_val:    unif_known
		cache_line_bytes_val: cache_line_bytes
		cache_line_known_val: cache_line_known
		l1d_bytes_val:        l1d_bytes
		l1d_known_val:        l1d_known
		l2_bytes_val:         l2_bytes
		l2_known_val:         l2_known
		l3_bytes_val:         l3_bytes
		l3_known_val:         l3_known
		pointer_bits_val:     ptr_bits
		is_little_endian_val: feats.is_little_endian()
		os_lbl:               os_lbl
		toolchain_lbl:        tc_lbl
		mem_mode:             cfg.memory_mode
		build_prof:           cfg.build_profile
		clk_kind:             cfg.clock_kind
		mach_tag:             mach_lbl
		valid:                true
	}
}

// synthetic_environment constructs a validated Environment from explicit EnvironmentSpec fields.
pub fn synthetic_environment(spec EnvironmentSpec) !Environment {
	if spec.logical_cores < 1 {
		return errors.new_literal(err_invalid_environment, .invalid_input, 'logical_cores must be >= 1')
	}
	if spec.pointer_bits != 32 && spec.pointer_bits != 64 {
		return errors.new_literal(err_invalid_environment, .invalid_input, 'pointer_bits must be 32 or 64')
	}
	if spec.physical_known {
		if spec.physical_cores < 1 || spec.physical_cores > spec.logical_cores {
			return errors.new_literal(err_invalid_environment, .invalid_input, 'physical_cores out of range')
		}
	} else if spec.physical_cores != 0 {
		return errors.new_literal(err_invalid_environment, .invalid_input, 'physical_cores must be 0 when unknown')
	}
	if !spec.uniform_known && spec.is_uniform {
		return errors.new_literal(err_invalid_environment, .invalid_input, 'is_uniform must be false when unknown')
	}
	if spec.cache_line_known {
		if !is_valid_cache_line(spec.cache_line_bytes) {
			return errors.new_literal(err_invalid_environment, .invalid_input, 'invalid cache_line_bytes')
		}
	} else if spec.cache_line_bytes != 0 {
		return errors.new_literal(err_invalid_environment, .invalid_input, 'cache_line_bytes must be 0 when unknown')
	}
	if (spec.l1d_known && spec.l1d_bytes == 0) || (!spec.l1d_known && spec.l1d_bytes != 0) {
		return errors.new_literal(err_invalid_environment, .invalid_input, 'invalid l1d_bytes/l1d_known pair')
	}
	if (spec.l2_known && spec.l2_bytes == 0) || (!spec.l2_known && spec.l2_bytes != 0) {
		return errors.new_literal(err_invalid_environment, .invalid_input, 'invalid l2_bytes/l2_known pair')
	}
	if (spec.l3_known && spec.l3_bytes == 0) || (!spec.l3_known && spec.l3_bytes != 0) {
		return errors.new_literal(err_invalid_environment, .invalid_input, 'invalid l3_bytes/l3_known pair')
	}
	if spec.memory_mode == .unset || spec.build_profile == .unset || spec.clock_kind == .unset {
		return errors.new_literal(err_invalid_environment, .invalid_input, 'unset environment enum field')
	}
	os_lbl := env_required_label(spec.os_label)!
	tc_lbl := env_required_label(spec.toolchain_label)!
	mach_lbl := env_optional_label(spec.machine_tag)!

	return Environment{
		arch_val:             spec.arch
		cpu_feature_bits_val: spec.cpu_feature_bits
		logical_cores_val:    spec.logical_cores
		physical_cores_val:   spec.physical_cores
		physical_known_val:   spec.physical_known
		is_uniform_val:       spec.is_uniform
		uniform_known_val:    spec.uniform_known
		cache_line_bytes_val: spec.cache_line_bytes
		cache_line_known_val: spec.cache_line_known
		l1d_bytes_val:        spec.l1d_bytes
		l1d_known_val:        spec.l1d_known
		l2_bytes_val:         spec.l2_bytes
		l2_known_val:         spec.l2_known
		l3_bytes_val:         spec.l3_bytes
		l3_known_val:         spec.l3_known
		pointer_bits_val:     spec.pointer_bits
		is_little_endian_val: spec.is_little_endian
		os_lbl:               os_lbl
		toolchain_lbl:        tc_lbl
		mem_mode:             spec.memory_mode
		build_prof:           spec.build_profile
		clk_kind:             spec.clock_kind
		mach_tag:             mach_lbl
		valid:                true
	}
}

// is_valid reports whether e is a validly constructed Environment.
pub fn (e Environment) is_valid() bool {
	return e.valid && e.logical_cores_val >= 1
		&& (e.pointer_bits_val == 32 || e.pointer_bits_val == 64) && !e.os_lbl.is_empty()
		&& !e.toolchain_lbl.is_empty() && e.mem_mode != .unset && e.build_prof != .unset
		&& e.clk_kind != .unset
}

// arch returns the CPU architecture family.
pub fn (e Environment) arch() cpu.Arch {
	return e.arch_val
}

// cpu_feature_bits returns the verified CPU ISA feature bitmask.
pub fn (e Environment) cpu_feature_bits() u64 {
	return e.cpu_feature_bits_val
}

// logical_cores returns the logical CPU core count.
pub fn (e Environment) logical_cores() int {
	return e.logical_cores_val
}

// physical_cores returns the physical CPU core count (0 when unknown).
pub fn (e Environment) physical_cores() int {
	return e.physical_cores_val
}

// physical_known reports whether physical_cores is known.
pub fn (e Environment) physical_known() bool {
	return e.physical_known_val
}

// is_uniform reports whether the CPU topology is uniform (false when unknown).
pub fn (e Environment) is_uniform() bool {
	return e.is_uniform_val
}

// uniform_known reports whether topology uniformity is known.
pub fn (e Environment) uniform_known() bool {
	return e.uniform_known_val
}

// cache_line_bytes returns the cache line size in bytes (0 when unknown).
pub fn (e Environment) cache_line_bytes() u32 {
	return e.cache_line_bytes_val
}

// cache_line_known reports whether cache_line_bytes is known.
pub fn (e Environment) cache_line_known() bool {
	return e.cache_line_known_val
}

// l1d_bytes returns the L1 data cache size in bytes (0 when unknown).
pub fn (e Environment) l1d_bytes() u64 {
	return e.l1d_bytes_val
}

// l1d_known reports whether l1d_bytes is known.
pub fn (e Environment) l1d_known() bool {
	return e.l1d_known_val
}

// l2_bytes returns the L2 cache size in bytes (0 when unknown).
pub fn (e Environment) l2_bytes() u64 {
	return e.l2_bytes_val
}

// l2_known reports whether l2_bytes is known.
pub fn (e Environment) l2_known() bool {
	return e.l2_known_val
}

// l3_bytes returns the L3 cache size in bytes (0 when unknown).
pub fn (e Environment) l3_bytes() u64 {
	return e.l3_bytes_val
}

// l3_known reports whether l3_bytes is known.
pub fn (e Environment) l3_known() bool {
	return e.l3_known_val
}

// pointer_bits returns the pointer width in bits (32 or 64).
pub fn (e Environment) pointer_bits() int {
	return e.pointer_bits_val
}

// is_little_endian reports whether the target is little-endian.
pub fn (e Environment) is_little_endian() bool {
	return e.is_little_endian_val
}

// os_label returns the OS label.
pub fn (e Environment) os_label() Label {
	return e.os_lbl
}

// toolchain_label returns the toolchain label.
pub fn (e Environment) toolchain_label() Label {
	return e.toolchain_lbl
}

// memory_mode returns the V memory management mode.
pub fn (e Environment) memory_mode() realtime.MemoryMode {
	return e.mem_mode
}

// build_profile returns the build profile.
pub fn (e Environment) build_profile() BuildProfile {
	return e.build_prof
}

// clock_kind returns the clock kind.
pub fn (e Environment) clock_kind() ClockKind {
	return e.clk_kind
}

// machine_tag returns the optional machine tag label.
pub fn (e Environment) machine_tag() Label {
	return e.mach_tag
}

// check_environment_compatibility evaluates base vs cand under policy and reports honest field matches.
pub fn check_environment_compatibility(base Environment, cand Environment, policy EnvCompatibilityPolicy) !EnvCompatibilityReport {
	if policy == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'unset environment compatibility policy')
	}
	if !base.is_valid() || !cand.is_valid() {
		return errors.new_literal(err_invalid_environment, .invalid_input, 'invalid environment')
	}

	arch_match := base.arch_val == cand.arch_val
	isa_match := base.cpu_feature_bits_val == cand.cpu_feature_bits_val
	topology_match := base.logical_cores_val == cand.logical_cores_val
		&& base.physical_known_val == cand.physical_known_val
		&& base.physical_cores_val == cand.physical_cores_val
		&& base.uniform_known_val == cand.uniform_known_val
		&& base.is_uniform_val == cand.is_uniform_val
	cache_match := base.cache_line_known_val == cand.cache_line_known_val
		&& base.cache_line_bytes_val == cand.cache_line_bytes_val
		&& base.l1d_known_val == cand.l1d_known_val && base.l1d_bytes_val == cand.l1d_bytes_val
		&& base.l2_known_val == cand.l2_known_val && base.l2_bytes_val == cand.l2_bytes_val
		&& base.l3_known_val == cand.l3_known_val && base.l3_bytes_val == cand.l3_bytes_val
	pointer_endian_match := base.pointer_bits_val == cand.pointer_bits_val
		&& base.is_little_endian_val == cand.is_little_endian_val
	os_match := base.os_lbl.equals(cand.os_lbl)
	toolchain_match := base.toolchain_lbl.equals(cand.toolchain_lbl)
	memory_mode_match := base.mem_mode == cand.mem_mode
	build_profile_match := base.build_prof == cand.build_prof
	clock_kind_match := base.clk_kind == cand.clk_kind
	machine_tag_match := !base.mach_tag.is_empty() && !cand.mach_tag.is_empty()
		&& base.mach_tag.equals(cand.mach_tag)

	compatible := match policy {
		.strict_identical {
			arch_match && isa_match && topology_match && cache_match && pointer_endian_match
				&& os_match && toolchain_match && memory_mode_match && build_profile_match
				&& clock_kind_match && machine_tag_match
		}
		.same_arch_and_config {
			arch_match && isa_match && pointer_endian_match && os_match && toolchain_match
				&& memory_mode_match && build_profile_match && clock_kind_match
		}
		.allow_cross_machine {
			true
		}
		.unset {
			false
		}
	}

	return EnvCompatibilityReport{
		compatible:           compatible
		arch_match:           arch_match
		isa_match:            isa_match
		topology_match:       topology_match
		cache_match:          cache_match
		pointer_endian_match: pointer_endian_match
		os_match:             os_match
		toolchain_match:      toolchain_match
		memory_mode_match:    memory_mode_match
		build_profile_match:  build_profile_match
		clock_kind_match:     clock_kind_match
		machine_tag_match:    machine_tag_match
	}
}
