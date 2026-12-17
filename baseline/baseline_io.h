#ifndef RADOXV_BENCH_BASELINE_IO_H
#define RADOXV_BENCH_BASELINE_IO_H

#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#if !defined(_WIN32) && !((defined(__GNUC__) || defined(__clang__)) && !defined(__TINYC__)) && !(defined(__TINYC__) && (defined(__x86_64__) || defined(__i386__))) && defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L && !defined(__STDC_NO_ATOMICS__)
#include <stdatomic.h>
#endif

#ifdef _WIN32
#include <direct.h>
#include <io.h>
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#else
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#endif

#define BENCH_IO_OK 0
#define BENCH_IO_ERR 1
#define BENCH_IO_TOO_LARGE 2
#define BENCH_IO_EXISTS 3

static inline uint64_t bench_baseline_pid(void) {
#ifdef _WIN32
	return (uint64_t)GetCurrentProcessId();
#else
	return (uint64_t)(unsigned long)getpid();
#endif
}

static inline uint64_t bench_baseline_next_seq(void) {
#ifdef _WIN32
	static volatile LONG64 seq = 0;
	LONG64 cur = InterlockedCompareExchange64(&seq, 0, 0);
	for (;;) {
		LONG64 prev = InterlockedCompareExchange64(&seq, cur + 1, cur);
		if (prev == cur) {
			return (uint64_t)(cur + 1);
		}
		cur = prev;
	}
#elif (defined(__GNUC__) || defined(__clang__)) && !defined(__TINYC__)
	static uint64_t seq = 0u;
	return __atomic_add_fetch(&seq, 1u, __ATOMIC_RELAXED);
#elif defined(__TINYC__) && defined(__x86_64__)
	static uint64_t seq = 0u;
	uint64_t inc = 1u;
	__asm__ __volatile__("lock xaddq %0, %1" : "+r"(inc), "+m"(seq) : : "memory");
	return inc + 1u;
#elif defined(__TINYC__) && defined(__i386__)
	static uint32_t seq = 0u;
	uint32_t inc = 1u;
	__asm__ __volatile__("lock xaddl %0, %1" : "+r"(inc), "+m"(seq) : : "memory");
	return (uint64_t)(inc + 1u);
#elif defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L && !defined(__STDC_NO_ATOMICS__)
	static _Atomic uint64_t seq = 0u;
	return atomic_fetch_add_explicit(&seq, 1u, memory_order_relaxed) + 1u;
#else
	uint64_t salt = (uint64_t)(uintptr_t)&salt;
	return salt;
#endif
}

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
#ifdef _WIN32
	HANDLE h = CreateFileA(
		tmp_path,
		GENERIC_WRITE,
		0u,
		NULL,
		CREATE_NEW,
		FILE_ATTRIBUTE_NORMAL,
		NULL
	);
	if (h == INVALID_HANDLE_VALUE) {
		return (GetLastError() == ERROR_FILE_EXISTS) ? BENCH_IO_EXISTS : BENCH_IO_ERR;
	}
	uint64_t written = 0u;
	while (written < len) {
		uint64_t rem = len - written;
		DWORD chunk = rem > (uint64_t)65536u ? (DWORD)65536u : (DWORD)rem;
		DWORD w = 0u;
		if (!WriteFile(h, data + written, chunk, &w, NULL) || w == 0u) {
			(void)CloseHandle(h);
			(void)bench_baseline_remove_file(tmp_path);
			return BENCH_IO_ERR;
		}
		written += (uint64_t)w;
	}
	if (!CloseHandle(h)) {
		(void)bench_baseline_remove_file(tmp_path);
		return BENCH_IO_ERR;
	}
	if (!MoveFileExA(tmp_path, path, MOVEFILE_REPLACE_EXISTING)) {
		(void)bench_baseline_remove_file(tmp_path);
		return BENCH_IO_ERR;
	}
	return BENCH_IO_OK;
#else
#ifdef O_CLOEXEC
	int open_flags = O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC;
#else
	int open_flags = O_WRONLY | O_CREAT | O_EXCL;
#endif
	int fd = open(tmp_path, open_flags, 0666);
	if (fd < 0) {
		return (errno == EEXIST) ? BENCH_IO_EXISTS : BENCH_IO_ERR;
	}
	uint64_t written = 0u;
	while (written < len) {
		uint64_t rem = len - written;
		size_t chunk = rem > (uint64_t)65536u ? (size_t)65536u : (size_t)rem;
		ssize_t w = write(fd, data + written, chunk);
		if (w < 0) {
			if (errno == EINTR) {
				continue;
			}
			(void)close(fd);
			(void)bench_baseline_remove_file(tmp_path);
			return BENCH_IO_ERR;
		}
		if (w == 0) {
			(void)close(fd);
			(void)bench_baseline_remove_file(tmp_path);
			return BENCH_IO_ERR;
		}
		written += (uint64_t)w;
	}
	if (close(fd) != 0) {
		(void)bench_baseline_remove_file(tmp_path);
		return BENCH_IO_ERR;
	}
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
