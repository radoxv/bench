module counters

import base.errors
import check
import math

fn oracle_add_mod_width(a u64, b u64, width u8) u64 {
	if width == 64 {
		return a + b
	}
	mask := (u64(1) << u64(width)) - 1
	return ((a & mask) + (b & mask)) & mask
}

fn oracle_delta_mod_width(start u64, end u64, width u8) u64 {
	if width == 64 {
		return end - start
	}
	limit := u64(1) << u64(width)
	return (end + limit - start) & (limit - 1)
}

fn test_law_width_wraparound_modular_identity() {
	seed := check.new_seed(0x9e3779b97f4a7c15, 0x243f6a8885a308d3, .xoshiro256ss_v1) or {
		errors.destroy_error(err)
		assert false
		return
	}
	mut rng := seed.rng() or {
		errors.destroy_error(err)
		assert false
		return
	}

	widths := [u8(1), 8, 16, 32, 40, 48, 63, 64]!
	for w in widths {
		for _ in 0 .. 100 {
			mut start := rng.next_u64() or {
				errors.destroy_error(err)
				assert false
				return
			}
			mut end := rng.next_u64() or {
				errors.destroy_error(err)
				assert false
				return
			}
			if w < 64 {
				mask := (u64(1) << u64(w)) - 1
				start &= mask
				end &= mask
			}

			delta, wrapped := diff_counter_width(start, end, w, .single_wrap) or {
				errors.destroy_error(err)
				assert false
				return
			}
			expected_delta := oracle_delta_mod_width(start, end, w)
			assert delta == expected_delta
			assert wrapped == (end < start)
			assert oracle_add_mod_width(start, delta, w) == end

			if end >= start {
				d_rb, w_rb := diff_counter_width(start, end, w, .reject_backward) or {
					errors.destroy_error(err)
					assert false
					return
				}
				assert d_rb == end - start
				assert !w_rb
			} else {
				if _, _ := diff_counter_width(start, end, w, .reject_backward) {
					assert false
				} else {
					errors.destroy_error(err)
				}
			}
		}
	}
}

fn test_law_multiplexing_scaling_rational_oracle() {
	seed := check.new_seed(0x123456789abcdef0, 0x0fedcba987654321, .xoshiro256ss_v1) or {
		errors.destroy_error(err)
		assert false
		return
	}
	mut rng := seed.rng() or {
		errors.destroy_error(err)
		assert false
		return
	}

	for _ in 0 .. 150 {
		s_en := rng.next_u64_bounded(1000000) or {
			errors.destroy_error(err)
			assert false
			return
		}
		s_run := rng.next_u64_bounded(s_en + 1) or {
			errors.destroy_error(err)
			assert false
			return
		}
		en_d := (rng.next_u64_bounded(1000000) or {
			errors.destroy_error(err)
			assert false
			return
		}) + 1
		run_d := rng.next_u64_bounded(en_d + 1) or {
			errors.destroy_error(err)
			assert false
			return
		}
		raw_d := rng.next_u64_bounded(100000000) or {
			errors.destroy_error(err)
			assert false
			return
		}

		mut s_entries := [max_counters_per_set]CounterEntry{}
		s_entries[0] = CounterEntry{
			kind:            .cpu_cycles
			bit_width:       64
			wrap_policy:     .single_wrap
			availability:    .available
			raw_value:       100
			time_enabled_ns: s_en
			time_running_ns: s_run
		}
		s := CounterSnapshot{
			id:      1
			count:   1
			entries: s_entries
			valid:   true
		}
		mut e_entries := [max_counters_per_set]CounterEntry{}
		e_entries[0] = CounterEntry{
			kind:            .cpu_cycles
			bit_width:       64
			wrap_policy:     .single_wrap
			availability:    .available
			raw_value:       100 + raw_d
			time_enabled_ns: s_en + en_d
			time_running_ns: s_run + run_d
		}
		e := CounterSnapshot{
			id:      1
			count:   1
			entries: e_entries
			valid:   true
		}

		d := diff(s, e) or {
			errors.destroy_error(err)
			assert false
			return
		}
		ent := d.at(0) or {
			errors.destroy_error(err)
			assert false
			return
		}
		if run_d == 0 {
			assert ent.availability == .unavailable
			assert !ent.has_value()
		} else if run_d == en_d {
			assert ent.availability == .available
			assert ent.is_exact()
			assert ent.raw() or { 0 } == raw_d
			assert ent.coverage_ratio == 1.0
		} else {
			assert ent.availability == .multiplexed
			assert !ent.is_exact()
			assert ent.has_value()
			expected := f64(raw_d) * (f64(en_d) / f64(run_d))
			diff_val := math.abs((ent.value() or { -1.0 }) - expected)
			assert diff_val <= 1e-12 * math.max(1.0, expected)
		}
	}
}

fn test_law_alloc_conservation_and_error_atomicity() {
	seed := check.new_seed(0xa5a5a5a55a5a5a5a, 0x0102030405060708, .xoshiro256ss_v1) or {
		errors.destroy_error(err)
		assert false
		return
	}
	mut rng := seed.rng() or {
		errors.destroy_error(err)
		assert false
		return
	}

	mut tr := new_alloc_tracker() or {
		errors.destroy_error(err)
		assert false
		return
	}
	mut model_allocs := u64(0)
	mut model_frees := u64(0)
	mut model_bytes_alloc := u64(0)
	mut model_bytes_freed := u64(0)
	mut model_live := u64(0)
	mut model_peak := u64(0)

	for _ in 0 .. 300 {
		do_alloc := rng.next_bool() or {
			errors.destroy_error(err)
			assert false
			return
		}
		if do_alloc {
			sz := (rng.next_u64_bounded(4096) or {
				errors.destroy_error(err)
				assert false
				return
			}) + 1
			tr.record_alloc(sz) or {
				errors.destroy_error(err)
				assert false
				return
			}
			model_allocs++
			model_bytes_alloc += sz
			model_live += sz
			if model_live > model_peak {
				model_peak = model_live
			}
		} else {
			// Sometimes intentionally attempt an invalid underflow free
			bad := rng.next_bool() or {
				errors.destroy_error(err)
				assert false
				return
			}
			if bad || model_live == 0 {
				bad_sz := model_live + 1
				if _ := tr.record_free(bad_sz) {
					assert false
				} else {
					errors.destroy_error(err)
				}
			} else {
				sz := (rng.next_u64_bounded(model_live) or {
					errors.destroy_error(err)
					assert false
					return
				}) + 1
				tr.record_free(sz) or {
					errors.destroy_error(err)
					assert false
					return
				}
				model_frees++
				model_bytes_freed += sz
				model_live -= sz
			}
		}

		snap := tr.snapshot() or {
			errors.destroy_error(err)
			assert false
			return
		}
		assert snap.alloc_count == model_allocs
		assert snap.free_count == model_frees
		assert snap.bytes_allocated == model_bytes_alloc
		assert snap.bytes_freed == model_bytes_freed
		assert snap.live_bytes == snap.bytes_allocated - snap.bytes_freed
		assert snap.live_bytes == model_live
		assert snap.peak_live_bytes == model_peak
		assert snap.peak_live_bytes >= snap.live_bytes
	}
}
