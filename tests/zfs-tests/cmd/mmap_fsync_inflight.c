// SPDX-License-Identifier: CDDL-1.0
/*
 * This file and its contents are supplied under the terms of the
 * Common Development and Distribution License ("CDDL"), version 1.0.
 * You may only use this file in accordance with the terms of version
 * 1.0 of the CDDL.
 *
 * A full copy of the text of the CDDL should have accompanied this
 * source.  A copy of the CDDL is also available via the Internet at
 * https://opensource.org/license/CDDL-1.0.
 */

/*
 * fsync(), fdatasync() and msync(MS_SYNC) must not return while an
 * asynchronous writeback of a page in their range has not logged the page.
 * Based on the reproducer by @shreeve in openzfs/zfs#20195.
 *
 * usage: mmap_fsync_inflight FILE prep
 *        mmap_fsync_inflight FILE run fdatasync|fsync|msync [wait]
 *        mmap_fsync_inflight FILE check C
 *
 * prep writes page 0 of FILE with 'A' and fsyncs it.
 *
 * run stores 'B' over page 0 through a MAP_SHARED mapping.  A filler thread
 * writes FILE.fill with write(2) until one write has been blocked for
 * $FSGAP_BLOCK_MS (default 50) ms (FSGAP_CHUNK bytes each, default 1M),
 * so that dmu_tx_assign() waits (the
 * caller arranges the reason: the dirty data limit with a slow vdev, or a
 * refquota).  A second thread starts an asynchronous (WB_SYNC_NONE)
 * writeback of page 0 with sync_file_range(SYNC_FILE_RANGE_WRITE); its
 * zfs_putpage() clears the page's dirty bit, sets writeback and waits in
 * dmu_tx_assign().  Once /proc/kpageflags shows page 0 clean and under
 * writeback, the sync call runs.  When it returns, $FSGAP_HOOK runs (the
 * test copies the frozen pool's vdevs there, as a crash image).  "wait"
 * then waits for page 0's writeback to end and calls fdatasync() again.
 *
 * Prints "SYNC_RET <ret> errno <errno>" and GAP or NO_GAP.  Exits 1 if the
 * sync call returned 0 while page 0 was still under writeback, 3 if it
 * returned an error, 2 on a setup error and 0 otherwise.
 *
 * check exits 0 if page 0 of FILE is all C, 1 if not.
 */

#ifndef _GNU_SOURCE
#define	_GNU_SOURCE
#endif
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#define	PG		4096
#define	KPF_DIRTY	4
#define	KPF_WRITEBACK	8
#define	NOFLAGS		(~0ULL)

static char *map;
static int fd;
static int ffd;
static volatile int fill_stop;
static volatile uint64_t write_start;
static size_t fill_chunk = 1 << 20;
static off_t fill_span = 1L << 30;
static uint64_t t0;

static uint64_t
now(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return ((uint64_t)ts.tv_sec * 1000000000ULL + ts.tv_nsec);
}

static double
ms(void)
{
	return ((now() - t0) / 1e6);
}

/* Page flags of the page mapped at addr, from /proc/kpageflags. */
static uint64_t
pflags(void *addr)
{
	static int pm = -1;
	static int kf = -1;
	uint64_t e, f, pfn;

	if (pm < 0)
		pm = open("/proc/self/pagemap", O_RDONLY);
	if (kf < 0)
		kf = open("/proc/kpageflags", O_RDONLY);
	if (pread(pm, &e, 8, (uintptr_t)addr / PG * 8) != 8 ||
	    !((e >> 63) & 1))
		return (NOFLAGS);
	pfn = e & ((1ULL << 55) - 1);
	if (pfn == 0 || pread(kf, &f, 8, pfn * 8) != 8)
		return (NOFLAGS);
	return (f);
}

static int
wb(uint64_t f)
{
	return (f != NOFLAGS && ((f >> KPF_WRITEBACK) & 1));
}

static int
dirty(uint64_t f)
{
	return (f != NOFLAGS && ((f >> KPF_DIRTY) & 1));
}

static void *
filler(void *arg)
{
	(void) arg;
	char *buf = malloc(fill_chunk);
	off_t off;
	ssize_t n;

	for (size_t i = 0; i < fill_chunk; i++)
		buf[i] = (char)(rand() >> 7);
	for (off = 0; !fill_stop; off = (off + fill_chunk) % fill_span) {
		write_start = now();
		n = pwrite(ffd, buf, fill_chunk, off);
		write_start = 0;
		if (n < 0) {
			/* EDQUOT under the refquota: stop filling */
			printf("%9.3f ms  filler: pwrite: %s\n", ms(),
			    strerror(errno));
			fflush(stdout);
			break;
		}
		buf[0]++;
	}
	free(buf);
	return (NULL);
}

static void *
pusher(void *arg)
{
	(void) arg;
	printf("%9.3f ms  pusher: sync_file_range(page 0, WRITE)\n", ms());
	fflush(stdout);
	if (sync_file_range(fd, 0, PG, SYNC_FILE_RANGE_WRITE) != 0)
		perror("sync_file_range");
	printf("%9.3f ms  pusher: sync_file_range returned\n", ms());
	fflush(stdout);
	return (NULL);
}

static int
do_sync(const char *sync)
{
	if (strcmp(sync, "fsync") == 0)
		return (fsync(fd));
	if (strcmp(sync, "msync") == 0)
		return (msync(map, PG, MS_SYNC));
	return (fdatasync(fd));
}

static int
run(const char *file, const char *sync, int dowait)
{
	char fill[4096];
	pthread_t ft, pt;
	uint64_t block_ms = 50;
	uint64_t f, limit, s, t, w;
	const char *hook;
	char *e;
	int r, r1, err, gap;

	if ((e = getenv("FSGAP_BLOCK_MS")) != NULL)
		block_ms = strtoull(e, NULL, 10);
	if ((e = getenv("FSGAP_CHUNK")) != NULL)
		fill_chunk = strtoull(e, NULL, 10);

	(void) snprintf(fill, sizeof (fill), "%s.fill", file);
	if ((ffd = open(fill, O_RDWR | O_CREAT, 0644)) < 0) {
		perror("open fill");
		return (2);
	}
	map = mmap(NULL, PG, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
	if (map == MAP_FAILED) {
		perror("mmap");
		return (2);
	}
	memset(map, 'B', PG);
	if ((f = pflags(map)) == NOFLAGS) {
		fprintf(stderr, "cannot read page flags\n");
		return (2);
	}
	printf("%9.3f ms  stored 'B' over page 0 (dirty=%d writeback=%d)\n",
	    ms(), dirty(f), wb(f));

	/* Dirty data until a write(2) waits in dmu_tx_assign(). */
	pthread_create(&ft, NULL, filler, NULL);
	limit = now() + 120ULL * 1000000000ULL;
	for (;;) {
		w = write_start;
		if (w != 0 && now() > w + block_ms * 1000000ULL)
			break;
		if (now() > limit) {
			printf("filler never blocked\n");
			return (2);
		}
		usleep(1000);
	}
	printf("%9.3f ms  filler: a write(2) has been blocked %llu ms\n",
	    ms(), (unsigned long long)block_ms);

	/* Start an async writeback of page 0 and catch it in progress. */
	pthread_create(&pt, NULL, pusher, NULL);
	limit = now() + 20ULL * 1000000000ULL;
	for (;;) {
		f = pflags(map);
		if (wb(f) && !dirty(f))
			break;
		if (now() > limit) {
			printf("page 0 never went under write-back "
			    "(dirty=%d writeback=%d)\n", dirty(f), wb(f));
			return (2);
		}
	}
	printf("%9.3f ms  page 0 clean and under write-back\n", ms());
	printf("%9.3f ms  %s()\n", ms(), sync);
	fflush(stdout);

	s = now();
	r = do_sync(sync);
	err = (r == -1) ? errno : 0;
	t = now();
	f = pflags(map);
	gap = (r == 0 && wb(f));
	r1 = r;
	printf("%9.3f ms  %s returned %d (errno %d %s) after %.3f ms; "
	    "page 0 dirty=%d writeback=%d\n", ms(), sync, r, err,
	    err ? strerror(err) : "", (t - s) / 1e6, dirty(f), wb(f));
	printf("SYNC_RET %d errno %d\n", r, err);
	fflush(stdout);

	if ((hook = getenv("FSGAP_HOOK")) != NULL && system(hook) != 0)
		fprintf(stderr, "hook failed\n");
	printf("%9.3f ms  after the hook\n", ms());
	if (gap)
		printf("GAP: %s returned 0 while page 0's write-back was "
		    "still under way\n", sync);
	else
		printf("NO_GAP\n");
	fflush(stdout);

	fill_stop = 1;
	if (dowait) {
		while (wb(pflags(map)))
			usleep(1000);
		f = pflags(map);
		printf("%9.3f ms  page 0 write-back ended: dirty=%d\n", ms(),
		    dirty(f));
		pthread_join(pt, NULL);
		r = fdatasync(fd);
		printf("%9.3f ms  second fdatasync returned %d (errno %d)\n",
		    ms(), r, r == -1 ? errno : 0);
		fflush(stdout);
	}
	if (gap)
		return (1);
	return (r1 != 0 ? 3 : 0);
}

int
main(int argc, char **argv)
{
	char buf[PG];
	char c;
	int i, nc;

	if (argc < 3) {
		fprintf(stderr, "usage: mmap_fsync_inflight FILE "
		    "prep|run SYNC [wait]|check C\n");
		return (2);
	}
	t0 = now();
	if ((fd = open(argv[1], O_RDWR | O_CREAT, 0644)) < 0) {
		perror("open");
		return (2);
	}

	if (strcmp(argv[2], "prep") == 0) {
		memset(buf, 'A', PG);
		if (pwrite(fd, buf, PG, 0) != PG || fsync(fd) != 0) {
			perror("prep");
			return (2);
		}
		return (0);
	}
	if (strcmp(argv[2], "check") == 0) {
		c = argc > 3 ? argv[3][0] : 'B';
		if (pread(fd, buf, PG, 0) != PG) {
			perror("pread");
			return (2);
		}
		for (i = 0, nc = 0; i < PG; i++)
			nc += (buf[i] == c);
		printf("page 0: first byte '%c', %d/%d bytes '%c'\n",
		    buf[0], nc, PG, c);
		return (nc == PG ? 0 : 1);
	}
	if (strcmp(argv[2], "run") == 0 && argc > 3) {
		int rc = run(argv[1], argv[3],
		    argc > 4 && strcmp(argv[4], "wait") == 0);
		/* Threads may still be in the kernel: don't wait for them. */
		fflush(stdout);
		_exit(rc);
	}
	return (2);
}
