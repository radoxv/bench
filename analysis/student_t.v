module analysis

import base.errors
import math

const min_student_t_df = 1e-6
const max_student_t_df = 1e12
const max_beta_cf_iters = 200
const lanczos_g = 7.0
const lanczos_coeffs = [
	0.99999999999980993,
	676.5203681218851,
	-1259.1392167224028,
	771.32342877765313,
	-176.61502916214059,
	12.507343278686905,
	-0.13857109526572012,
	9.9843695780195716e-6,
	1.5056327351493116e-7,
]!

fn validate_df(df f64) ! {
	if !math.is_finite(df) {
		return errors.new_literal(err_nan_or_inf, .invalid_input, 'non-finite degrees of freedom')
	}
	if df > max_student_t_df {
		return errors.new_literal(err_overflow, .invalid_input, 'degrees of freedom exceed 1e12')
	}
	if df < min_student_t_df {
		return errors.new_literal(err_invalid_config, .invalid_input, 'degrees of freedom below 1e-6')
	}
}

fn lgamma_pos(z f64) f64 {
	zm1 := z - 1.0
	mut x := lanczos_coeffs[0]
	for i := 1; i < 9; i++ {
		x += lanczos_coeffs[i] / (zm1 + f64(i))
	}
	t := zm1 + lanczos_g + 0.5
	return 0.5 * math.log(2.0 * math.pi) + (zm1 + 0.5) * math.log(t) - t + math.log(x)
}

fn lgamma_lanczos(z f64) f64 {
	if z < 0.5 {
		return math.log(math.pi / math.sin(math.pi * z)) - lgamma_pos(1.0 - z)
	}
	return lgamma_pos(z)
}

fn betacf(a f64, b f64, x f64) f64 {
	fpmin := 1e-300
	eps := 3e-14
	qab := a + b
	qap := a + 1.0
	qam := a - 1.0
	mut c := 1.0
	mut d := 1.0 - qab * x / qap
	if math.abs(d) < fpmin {
		d = fpmin
	}
	d = 1.0 / d
	mut h := d
	for m := 1; m <= max_beta_cf_iters; m++ {
		mf := f64(m)
		m2 := 2.0 * mf
		mut aa := mf * (b - mf) * x / ((qam + m2) * (a + m2))
		d = 1.0 + aa * d
		if math.abs(d) < fpmin {
			d = fpmin
		}
		c = 1.0 + aa / c
		if math.abs(c) < fpmin {
			c = fpmin
		}
		d = 1.0 / d
		h *= d * c
		aa = -(a + mf) * (qab + mf) * x / ((a + m2) * (qap + m2))
		d = 1.0 + aa * d
		if math.abs(d) < fpmin {
			d = fpmin
		}
		c = 1.0 + aa / c
		if math.abs(c) < fpmin {
			c = fpmin
		}
		d = 1.0 / d
		del := d * c
		h *= del
		if math.abs(del - 1.0) < eps {
			break
		}
	}
	return h
}

fn lgamma_half_diff(a f64) f64 {
	if a >= 64.0 {
		inv_a := 1.0 / a
		inv_a2 := inv_a * inv_a
		return 0.5 * math.log(a) +
			inv_a * (-0.125 + inv_a2 * ((1.0 / 192.0) + inv_a2 * ((-1.0 / 640.0) + inv_a2 * (17.0 / 14336.0))))
	}
	return lgamma_lanczos(a + 0.5) - lgamma_lanczos(a)
}

fn student_t_two_sided_p_unchecked(t f64, df f64) f64 {
	if t == 0.0 {
		return 1.0
	}
	abs_t := math.abs(t)
	// Fisher / Abramowitz-Stegun 26.7.5 asymptotic expansion avoids lgamma and 1-x cancellation at large df.
	if df >= 1e6 && abs_t <= 40.0 {
		x2 := abs_t * abs_t
		if x2 * x2 <= 0.005 * df {
			phi := math.exp(-0.5 * x2) / math.sqrt(2.0 * math.pi)
			g1 := abs_t * (x2 + 1.0) / 4.0
			g2 := abs_t * (((3.0 * x2 - 7.0) * x2 - 5.0) * x2 - 3.0) / 96.0
			g3 := abs_t * (((((x2 - 11.0) * x2 + 14.0) * x2 + 6.0) * x2 - 3.0) * x2 - 15.0) / 384.0
			inv_df := 1.0 / df
			corr := 2.0 * phi * inv_df * (g1 + inv_df * (g2 + inv_df * g3))
			p := math.erfc(abs_t / math.sqrt(2.0)) + corr
			return math.min(1.0, math.max(0.0, p))
		}
	}
	r := abs_t / math.sqrt(df)
	if r == 0.0 {
		return 1.0
	}
	a := 0.5 * df
	b := 0.5
	if r > 1e100 {
		log_x := math.log(df) - 2.0 * math.log(abs_t)
		log_p := a * log_x - math.log(a) + lgamma_half_diff(a) - 0.5 * math.log(math.pi)
		if log_p < -745.0 {
			return 0.0
		}
		return math.min(1.0, math.max(0.0, math.exp(log_p)))
	}
	r2 := r * r
	x := 1.0 / (1.0 + r2)
	y := r2 / (1.0 + r2)
	log_bt := lgamma_half_diff(a) - 0.5 * math.log(math.pi) - (a + 0.5) * math.log1p(r2) +
		math.log(r)
	bt := if log_bt < -745.0 { 0.0 } else { math.exp(log_bt) }
	mut p := if r2 * (a + 1.0) > 1.5 {
		bt * betacf(a, b, x) / a
	} else {
		1.0 - bt * betacf(b, a, y) / b
	}
	if p < 0.0 {
		p = 0.0
	}
	if p > 1.0 {
		p = 1.0
	}
	return p
}

fn student_t_cdf_unchecked(t f64, df f64) f64 {
	if t == 0.0 {
		return 0.5
	}
	half_tail := 0.5 * student_t_two_sided_p_unchecked(t, df)
	if t > 0.0 {
		return 1.0 - half_tail
	}
	return half_tail
}

// student_t_two_sided_p returns the two-sided Student-t p-value P(|T| >= |t|) for df in [1e-6, 1e12].
pub fn student_t_two_sided_p(t f64, df f64) !f64 {
	if !math.is_finite(t) {
		return errors.new_literal(err_nan_or_inf, .invalid_input, 'non-finite t statistic')
	}
	validate_df(df)!
	return student_t_two_sided_p_unchecked(t, df)
}

// student_t_cdf returns the cumulative distribution function P(T <= t) for df in [1e-6, 1e12].
pub fn student_t_cdf(t f64, df f64) !f64 {
	if !math.is_finite(t) {
		return errors.new_literal(err_nan_or_inf, .invalid_input, 'non-finite t statistic')
	}
	validate_df(df)!
	return student_t_cdf_unchecked(t, df)
}

fn student_t_log_half_tail(t f64, df f64) f64 {
	if t == 0.0 {
		return -math.ln2
	}
	abs_t := math.abs(t)
	r := abs_t / math.sqrt(df)
	a := 0.5 * df
	b := 0.5
	if r > 1e100 {
		log_x := math.log(df) - 2.0 * math.log(abs_t)
		return a * log_x - math.log(a) + lgamma_half_diff(a) - 0.5 * math.log(math.pi) - math.ln2
	}
	p := student_t_two_sided_p_unchecked(abs_t, df)
	if p >= 1e-290 {
		return math.log(0.5 * p)
	}
	r2 := r * r
	x := 1.0 / (1.0 + r2)
	log_bt := lgamma_half_diff(a) - 0.5 * math.log(math.pi) - (a + 0.5) * math.log1p(r2) +
		math.log(r)
	return log_bt + math.log(0.5 * betacf(a, b, x) / a)
}

fn student_t_half_tail_gt(t f64, df f64, tail f64, use_log bool, log_tail f64) bool {
	if use_log {
		return student_t_log_half_tail(t, df) > log_tail
	}
	return 0.5 * student_t_two_sided_p_unchecked(t, df) > tail
}

// student_t_critical returns the inverse Student-t CDF for prob strictly in (0.0, 1.0).
pub fn student_t_critical(prob f64, df f64) !f64 {
	if !math.is_finite(prob) || prob <= 0.0 || prob >= 1.0 {
		return errors.new_literal(err_invalid_confidence, .invalid_input, 'probability must be in (0.0, 1.0)')
	}
	validate_df(df)!
	if prob == 0.5 {
		return 0.0
	}
	sign := if prob < 0.5 { -1.0 } else { 1.0 }
	tail := if prob < 0.5 { prob } else { 1.0 - prob }
	use_log := tail < 1e-290
	log_tail := if use_log { math.log(tail) } else { 0.0 }
	mut lo := 0.0
	mut hi := 1.0
	for _ in 0 .. 1100 {
		if !student_t_half_tail_gt(hi, df, tail, use_log, log_tail) {
			break
		}
		lo = hi
		if hi >= math.max_f64 {
			return errors.new_literal(err_overflow, .invalid_input, 'student_t_critical quantile exceeds representable range')
		}
		if hi > math.max_f64 * 0.5 {
			hi = math.max_f64
		} else {
			hi *= 2.0
		}
	}
	if student_t_half_tail_gt(hi, df, tail, use_log, log_tail) {
		return errors.new_literal(err_overflow, .invalid_input, 'student_t_critical quantile exceeds representable range')
	}
	for _ in 0 .. 120 {
		mid := lo + 0.5 * (hi - lo)
		if mid == lo || mid == hi {
			break
		}
		if student_t_half_tail_gt(mid, df, tail, use_log, log_tail) {
			lo = mid
		} else {
			hi = mid
		}
		if hi - lo <= 1e-12 * math.max(1.0, hi) {
			break
		}
	}
	return sign * (lo + 0.5 * (hi - lo))
}
