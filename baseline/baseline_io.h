#ifndef RADOXV_BENCH_BASELINE_IO_H
#define RADOXV_BENCH_BASELINE_IO_H

#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#ifdef _WIN32
#include <direct.h>
#include <io.h>
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#else
#include <sys/stat.h>
#include <unistd.h>
#endif

#define BENCH_IO_OK 0
#define BENCH_IO_ERR 1
#define BENCH_IO_TOO_LARGE 2

static inline int32_t bench_baseline_mkdir_single(const char *path) {
	if (!path || path[0] == '\0') {
		return BENCH_IO_ERR;
	}
#ifdef _WIN32
	if (_mkdir(path) == 0 || errno == EEXIST) {
		return BENCH_IO_OK;
	}
	return BENCH_IO_ERR;
#else
	if (mkdir(path, 0755) == 0 || errno == EEXIST) {
		return BENCH_IO_OK;
	}
	return BENCH_IO_ERR;
#endif
}

static inline int32_t bench_baseline_remove_file(const char *path) {
	if (!path || path[0] == '\0') {
		return BENCH_IO_ERR;
	}
#ifdef _WIN32
	return (remove(path) == 0) ? BENCH_IO_OK : BENCH_IO_ERR;
#else
	return (unlink(path) == 0) ? BENCH_IO_OK : BENCH_IO_ERR;
#endif
}

static inline int32_t bench_baseline_write_atomic(const char *path, const char *tmp_path, const uint8_t *data, uint64_t len) {
	if (!path || !tmp_path || (!data && len > 0u)) {
		return BENCH_IO_ERR;
	}
	FILE *fp = fopen(tmp_path, "wb");
	if (!fp) {
		return BENCH_IO_ERR;
	}
	uint64_t written = 0u;
	while (written < len) {
		uint64_t rem = len - written;
		size_t chunk = rem > (uint64_t)65536u ? (size_t)65536u : (size_t)rem;
		size_t w = fwrite(data + written, 1, chunk, fp);
		if (w != chunk) {
			(void)fclose(fp);
			(void)bench_baseline_remove_file(tmp_path);
			return BENCH_IO_ERR;
		}
		written += (uint64_t)w;
	}
	if (fclose(fp) != 0) {
		(void)bench_baseline_remove_file(tmp_path);
		return BENCH_IO_ERR;
	}
#ifdef _WIN32
	if (!MoveFileExA(tmp_path, path, MOVEFILE_REPLACE_EXISTING)) {
		(void)bench_baseline_remove_file(tmp_path);
		return BENCH_IO_ERR;
	}
	return BENCH_IO_OK;
#else
	if (rename(tmp_path, path) != 0) {
		(void)bench_baseline_remove_file(tmp_path);
		return BENCH_IO_ERR;
	}
	return BENCH_IO_OK;
#endif
}

static inline int32_t bench_baseline_read_file(const char *path, uint8_t *dst, uint64_t cap, uint64_t *out_len) {
	if (!path || !out_len || (!dst && cap > 0u)) {
		return BENCH_IO_ERR;
	}
	*out_len = 0u;
	FILE *fp = fopen(path, "rb");
	if (!fp) {
		return BENCH_IO_ERR;
	}
	uint64_t total = 0u;
	for (;;) {
		if (total < cap) {
			uint64_t rem = cap - total;
			size_t chunk = rem > (uint64_t)65536u ? (size_t)65536u : (size_t)rem;
			size_t r = fread(dst + total, 1, chunk, fp);
			total += (uint64_t)r;
			if (r < chunk) {
				if (ferror(fp)) {
					(void)fclose(fp);
					return BENCH_IO_ERR;
				}
				break;
			}
		} else {
			uint8_t extra = 0u;
			size_t r = fread(&extra, 1, 1, fp);
			if (r > 0u) {
				(void)fclose(fp);
				return BENCH_IO_TOO_LARGE;
			}
			if (ferror(fp)) {
				(void)fclose(fp);
				return BENCH_IO_ERR;
			}
			break;
		}
	}
	if (fclose(fp) != 0) {
		return BENCH_IO_ERR;
	}
	*out_len = total;
	return BENCH_IO_OK;
}

static inline int32_t bench_baseline_fmt_f64(double v, char *buf, uint32_t cap) {
	if (!buf || cap == 0u) {
		return -1;
	}
	if (v == 0.0) {
		v = 0.0;
	}
	char raw[64];
	int n = snprintf(raw, sizeof(raw), "%.17g", v);
	if (n <= 0 || n >= (int)sizeof(raw)) {
		return -1;
	}
	uint32_t out_len = 0u;
	int i = 0;
	while (i < n) {
		char ch = raw[i];
		if (ch == ',') {
			ch = '.';
		}
		if (out_len + 1u >= cap) {
			return -1;
		}
		buf[out_len++] = ch;
		i++;
		if (ch == 'e' || ch == 'E') {
			if (i < n && (raw[i] == '+' || raw[i] == '-')) {
				if (out_len + 1u >= cap) {
					return -1;
				}
				buf[out_len++] = raw[i++];
			}
			int dig_start = i;
			while (i < n && raw[i] >= '0' && raw[i] <= '9') {
				i++;
			}
			int dig_count = i - dig_start;
			while (dig_count >= 3 && raw[dig_start] == '0') {
				dig_start++;
				dig_count--;
			}
			for (int j = dig_start; j < i; j++) {
				if (out_len + 1u >= cap) {
					return -1;
				}
				buf[out_len++] = raw[j];
			}
		}
	}
	buf[out_len] = '\0';
	return (int32_t)out_len;
}

#endif
