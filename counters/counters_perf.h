#ifndef RADOXV_BENCH_COUNTERS_PERF_H
#define RADOXV_BENCH_COUNTERS_PERF_H

#if defined(__linux__)
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#endif

#include <stdint.h>

#define BENCH_PERF_OK 0
#define BENCH_PERF_PERMISSION_DENIED 1
#define BENCH_PERF_UNSUPPORTED 2
#define BENCH_PERF_UNAVAILABLE 3

#define BENCH_PERF_KIND_CPU_CYCLES 1u
#define BENCH_PERF_KIND_INSTRUCTIONS 2u
#define BENCH_PERF_KIND_CACHE_REFERENCES 3u
#define BENCH_PERF_KIND_CACHE_MISSES 4u
#define BENCH_PERF_KIND_BRANCH_INSTRUCTIONS 5u
#define BENCH_PERF_KIND_BRANCH_MISSES 6u
#define BENCH_PERF_KIND_TASK_CLOCK_NS 7u
#define BENCH_PERF_KIND_PAGE_FAULTS 8u
#define BENCH_PERF_KIND_CONTEXT_SWITCHES 9u

#if defined(__linux__)
#include <errno.h>
#include <linux/perf_event.h>
#include <string.h>
#include <sys/syscall.h>
#include <sys/types.h>
#include <unistd.h>

#ifndef PERF_FLAG_FD_CLOEXEC
#define PERF_FLAG_FD_CLOEXEC (1UL << 3)
#endif

static inline int32_t bench_perf_map_errno(int err) {
	if (err == EACCES || err == EPERM) {
		return BENCH_PERF_PERMISSION_DENIED;
	}
	if (err == ENOENT || err == ENODEV || err == EOPNOTSUPP || err == EINVAL || err == ENOSYS) {
		return BENCH_PERF_UNSUPPORTED;
	}
	return BENCH_PERF_UNAVAILABLE;
}

static inline int32_t bench_perf_open(uint32_t kind_id, int32_t *out_fd) {
	if (!out_fd) {
		return BENCH_PERF_UNAVAILABLE;
	}
	*out_fd = -1;

	struct perf_event_attr attr;
	memset(&attr, 0, sizeof(attr));
	attr.size = (uint32_t)sizeof(attr);
	attr.disabled = 0;
	attr.inherit = 0;
	attr.read_format = PERF_FORMAT_TOTAL_TIME_ENABLED | PERF_FORMAT_TOTAL_TIME_RUNNING;

	switch (kind_id) {
	case BENCH_PERF_KIND_CPU_CYCLES:
		attr.type = PERF_TYPE_HARDWARE;
		attr.config = PERF_COUNT_HW_CPU_CYCLES;
		attr.exclude_kernel = 1;
		attr.exclude_hv = 1;
		break;
	case BENCH_PERF_KIND_INSTRUCTIONS:
		attr.type = PERF_TYPE_HARDWARE;
		attr.config = PERF_COUNT_HW_INSTRUCTIONS;
		attr.exclude_kernel = 1;
		attr.exclude_hv = 1;
		break;
	case BENCH_PERF_KIND_CACHE_REFERENCES:
		attr.type = PERF_TYPE_HARDWARE;
		attr.config = PERF_COUNT_HW_CACHE_REFERENCES;
		attr.exclude_kernel = 1;
		attr.exclude_hv = 1;
		break;
	case BENCH_PERF_KIND_CACHE_MISSES:
		attr.type = PERF_TYPE_HARDWARE;
		attr.config = PERF_COUNT_HW_CACHE_MISSES;
		attr.exclude_kernel = 1;
		attr.exclude_hv = 1;
		break;
	case BENCH_PERF_KIND_BRANCH_INSTRUCTIONS:
		attr.type = PERF_TYPE_HARDWARE;
		attr.config = PERF_COUNT_HW_BRANCH_INSTRUCTIONS;
		attr.exclude_kernel = 1;
		attr.exclude_hv = 1;
		break;
	case BENCH_PERF_KIND_BRANCH_MISSES:
		attr.type = PERF_TYPE_HARDWARE;
		attr.config = PERF_COUNT_HW_BRANCH_MISSES;
		attr.exclude_kernel = 1;
		attr.exclude_hv = 1;
		break;
	case BENCH_PERF_KIND_TASK_CLOCK_NS:
		attr.type = PERF_TYPE_SOFTWARE;
		attr.config = PERF_COUNT_SW_TASK_CLOCK;
		attr.exclude_kernel = 0;
		attr.exclude_hv = 0;
		break;
	case BENCH_PERF_KIND_PAGE_FAULTS:
		attr.type = PERF_TYPE_SOFTWARE;
		attr.config = PERF_COUNT_SW_PAGE_FAULTS;
		attr.exclude_kernel = 0;
		attr.exclude_hv = 0;
		break;
	case BENCH_PERF_KIND_CONTEXT_SWITCHES:
		attr.type = PERF_TYPE_SOFTWARE;
		attr.config = PERF_COUNT_SW_CONTEXT_SWITCHES;
		attr.exclude_kernel = 0;
		attr.exclude_hv = 0;
		break;
	default:
		return BENCH_PERF_UNSUPPORTED;
	}

	errno = 0;
	long fd = syscall(__NR_perf_event_open, &attr, (pid_t)0, -1, -1, PERF_FLAG_FD_CLOEXEC);
	if (fd < 0) {
		return bench_perf_map_errno(errno);
	}
	*out_fd = (int32_t)fd;
	return BENCH_PERF_OK;
}

static inline int32_t bench_perf_read(int32_t fd, uint64_t *out_value, uint64_t *out_enabled_ns, uint64_t *out_running_ns) {
	if (fd < 0 || !out_value || !out_enabled_ns || !out_running_ns) {
		return BENCH_PERF_UNAVAILABLE;
	}
	uint64_t buf[3] = {0ull, 0ull, 0ull};
	ssize_t n = 0;
	for (;;) {
		n = read((int)fd, buf, sizeof(buf));
		if (n < 0 && errno == EINTR) {
			continue;
		}
		break;
	}
	if (n != (ssize_t)sizeof(buf)) {
		return BENCH_PERF_UNAVAILABLE;
	}
	*out_value = buf[0];
	*out_enabled_ns = buf[1];
	*out_running_ns = buf[2];
	return BENCH_PERF_OK;
}

static inline void bench_perf_close(int32_t fd) {
	if (fd >= 0) {
		(void)close((int)fd);
	}
}

#else

static inline int32_t bench_perf_open(uint32_t kind_id, int32_t *out_fd) {
	(void)kind_id;
	if (out_fd) {
		*out_fd = -1;
	}
	return BENCH_PERF_UNSUPPORTED;
}

static inline int32_t bench_perf_read(int32_t fd, uint64_t *out_value, uint64_t *out_enabled_ns, uint64_t *out_running_ns) {
	(void)fd;
	if (out_value) {
		*out_value = 0ull;
	}
	if (out_enabled_ns) {
		*out_enabled_ns = 0ull;
	}
	if (out_running_ns) {
		*out_running_ns = 0ull;
	}
	return BENCH_PERF_UNSUPPORTED;
}

static inline void bench_perf_close(int32_t fd) {
	(void)fd;
}

#endif

#endif
