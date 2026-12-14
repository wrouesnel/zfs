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
 * usage: mmap_fsync_inflight FILE prep [BYTES]
 *        mmap_fsync_inflight FILE run fdatasync|fsync|msync [wait]
 *        mmap_fsync_inflight FILE late fdatasync|fsync|msync
 *        mmap_fsync_inflight FILE check C
 *
 * prep writes the first BYTES (default one page) of FILE with 'A' and
 * fsyncs it.
 *
 * run creates FILE.fill, then stores 'B' over page 0 through a MAP_SHARED
 * mapping.  A filler thread writes FILE.fill with write(2) until one write
 * has been blocked for $FSGAP_BLOCK_MS (default 50) ms (FSGAP_CHUNK bytes
 * each, default 1M), so that dmu_tx_assign() waits (the caller arranges the
 * reason: the dirty data limit with a slow vdev, or a refquota).  A second
 * thread starts an asynchronous (WB_SYNC_NONE) writeback of page 0 with
 * sync_file_range(SYNC_FILE_RANGE_WRITE); its zfs_putpage() clears the
 * page's dirty bit, sets writeback and waits in dmu_tx_assign().  Once
 * /proc/kpageflags shows page 0 clean and under writeback, the sync call
 * runs.  When it returns, $FSGAP_HOOK runs (the test copies the frozen
 * pool's vdevs there, as a crash image).  "wait" then waits for page 0's
 * writeback to end and calls fdatasync() again.
 *
 * Prints "SYNC_RET <ret> errno <errno>" and GAP or NO_GAP.  Exits 1 if the
 * sync call returned 0 while page 0 was still under writeback, 3 if it
 * returned an error, 2 on a setup error and 0 otherwise.
 *
 * late is for a writeback that starts after the sync call has begun.  It
 * stores 'B' over page 0 and over page N, the first page of the second
 * record ($FSGAP_REC bytes, default 128K), runs $FSGAP_ARM, and starts the
 * filler as run does.  The caller sets the tunables so that each tx is
 * delayed by the most, one after another (dmu_tx_delay()), once a little
 * data is dirty.  It starts an async writeback of page N, whose tx waits
 * for its turn, and once page N is under writeback the sync call runs.
 * $FSGAP_LATE_MS (default 20) ms later, while the sync call is still
 * waiting for page N, an async writeback of page 0 starts.  Its tx gets
 * its turn after page N's, so page 0 is logged after page N's writeback
 * has ended and the sync call has moved on.  When the sync call returns,
 * $FSGAP_HOOK runs.  Prints "SYNC_RET <ret> errno <errno>".  Exits 2 if
 * page 0's writeback did not start while page N was still under writeback
 * (a setup miss), 3 if the sync call returned an error and 0 otherwise.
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
	off_t off = (off_t)(uintptr_t)arg;

	printf("%9.3f ms  pusher: sync_file_range(page %lld, WRITE)\n", ms(),
	    (long long)(off / PG));
	fflush(stdout);
	if (sync_file_range(fd, off, PG, SYNC_FILE_RANGE_WRITE) != 0)
		perror("sync_file_range");
	printf("%9.3f ms  pusher: sync_file_range(page %lld) returned\n",
	    ms(), (long long)(off / PG));
	fflush(stdout);
	return (NULL);
}

/*
 * Create FILE.fill.  Do it before storing into the mapping: under the
 * refquota the create's tx can wait for several txgs, and a page left dirty
 * that long can be written back by the flusher (background writeback)
 * before the pusher gets to it, while nothing makes its tx wait yet.
 */
static int
open_fill(const char *file)
{
	char fill[4096];

	(void) snprintf(fill, sizeof (fill), "%s.fill", file);
	if ((ffd = open(fill, O_RDWR | O_CREAT, 0644)) < 0) {
		perror("open fill");
		return (2);
	}
	printf("%9.3f ms  created %s\n", ms(), fill);
	return (0);
}

/* Dirty data until a write(2) waits in dmu_tx_assign(). */
static int
start_filler(void)
{
	pthread_t ft;
	uint64_t block_ms = 50;
	uint64_t limit, w;
	char *e;

	if ((e = getenv("FSGAP_BLOCK_MS")) != NULL)
		block_ms = strtoull(e, NULL, 10);
	if ((e = getenv("FSGAP_CHUNK")) != NULL)
		fill_chunk = strtoull(e, NULL, 10);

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
	return (0);
}

static size_t map_len = PG;

static int
do_sync(const char *sync)
{
	if (strcmp(sync, "fsync") == 0)
		return (fsync(fd));
	if (strcmp(sync, "msync") == 0)
		return (msync(map, map_len, MS_SYNC));
	return (fdatasync(fd));
}

/*
 * Wait up to secs seconds for the page at addr to be clean and under
 * writeback.
 */
static int
wait_taken(char *addr, int secs)
{
	uint64_t f, limit = now() + (uint64_t)secs * 1000000000ULL;

	for (;;) {
		f = pflags(addr);
		if (wb(f) && !dirty(f))
			return (1);
		if (now() > limit)
			return (0);
	}
}

static off_t late_rec = 128 * 1024;
static uint64_t late_ms = 20;
static volatile int late_ok;

/*
 * Start an async writeback of page 0 while the sync call waits for page N,
 * and check that page 0 is taken while page N is still under writeback.
 */
static void *
late(void *arg)
{
	(void) arg;
	pthread_t pt;
	uint64_t fn;

	usleep(late_ms * 1000);
	pthread_create(&pt, NULL, pusher, (void *)(uintptr_t)0);
	if (!wait_taken(map, 20)) {
		printf("%9.3f ms  page 0 never went under write-back\n", ms());
		fflush(stdout);
		return (NULL);
	}
	fn = pflags(map + late_rec);
	late_ok = wb(fn);
	printf("%9.3f ms  page 0 clean and under write-back; page %lld "
	    "writeback=%d\n", ms(), (long long)(late_rec / PG), wb(fn));
	fflush(stdout);
	return (NULL);
}

static int
run_late(const char *file, const char *sync)
{
	pthread_t pt, lt;
	uint64_t f, s, t;
	const char *hook;
	char *e;
	int r, err;

	if ((e = getenv("FSGAP_REC")) != NULL)
		late_rec = strtoull(e, NULL, 10);
	if ((e = getenv("FSGAP_LATE_MS")) != NULL)
		late_ms = strtoull(e, NULL, 10);
	if (open_fill(file) != 0)
		return (2);
	map_len = late_rec + PG;
	map = mmap(NULL, map_len, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
	if (map == MAP_FAILED) {
		perror("mmap");
		return (2);
	}
	memset(map + late_rec, 'B', PG);
	memset(map, 'B', PG);
	if (pflags(map) == NOFLAGS) {
		fprintf(stderr, "cannot read page flags\n");
		return (2);
	}
	printf("%9.3f ms  stored 'B' over pages 0 and %lld\n", ms(),
	    (long long)(late_rec / PG));
	if ((hook = getenv("FSGAP_ARM")) != NULL && system(hook) != 0) {
		fprintf(stderr, "arm hook failed\n");
		return (2);
	}
	fflush(stdout);
	if (start_filler() != 0)
		return (2);

	pthread_create(&pt, NULL, pusher, (void *)(uintptr_t)late_rec);
	if (!wait_taken(map + late_rec, 20)) {
		printf("page %lld never went under write-back\n",
		    (long long)(late_rec / PG));
		return (2);
	}
	f = pflags(map);
	printf("%9.3f ms  page %lld clean and under write-back; page 0 "
	    "dirty=%d writeback=%d\n", ms(), (long long)(late_rec / PG),
	    dirty(f), wb(f));
	if (!dirty(f) || wb(f)) {
		printf("page 0 is not plain dirty\n");
		return (2);
	}
	pthread_create(&lt, NULL, late, NULL);
	printf("%9.3f ms  %s()\n", ms(), sync);
	fflush(stdout);

	s = now();
	r = do_sync(sync);
	err = (r == -1) ? errno : 0;
	t = now();
	f = pflags(map);
	printf("%9.3f ms  %s returned %d (errno %d %s) after %.3f ms; "
	    "page 0 dirty=%d writeback=%d\n", ms(), sync, r, err,
	    err ? strerror(err) : "", (t - s) / 1e6, dirty(f), wb(f));
	printf("SYNC_RET %d errno %d\n", r, err);
	fflush(stdout);

	if ((hook = getenv("FSGAP_HOOK")) != NULL && system(hook) != 0)
		fprintf(stderr, "hook failed\n");
	printf("%9.3f ms  after the hook\n", ms());
	pthread_join(lt, NULL);
	if (!late_ok) {
		printf("page 0's write-back did not start while page %lld was "
		    "under write-back\n", (long long)(late_rec / PG));
		fflush(stdout);
		return (2);
	}
	fflush(stdout);
	return (r != 0 ? 3 : 0);
}

static int
run(const char *file, const char *sync, int dowait)
{
	pthread_t pt;
	uint64_t f, limit, s, t;
	const char *hook;
	int r, r1, err, gap;

	if (open_fill(file) != 0)
		return (2);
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

	if (start_filler() != 0)
		return (2);

	/*
	 * Page 0 must still hold the store: if a writeback took it before a
	 * tx was made to wait, nothing is left for the test to catch.  One
	 * that is still under writeback is caught below, as the pusher's is.
	 */
	f = pflags(map);
	if (!dirty(f) && !wb(f)) {
		printf("page 0 was written back before the push (dirty=%d "
		    "writeback=%d)\n", dirty(f), wb(f));
		return (2);
	}

	/* Start an async writeback of page 0 and catch it in progress. */
	pthread_create(&pt, NULL, pusher, (void *)(uintptr_t)0);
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
	size_t len, n;

	if (argc < 3) {
		fprintf(stderr, "usage: mmap_fsync_inflight FILE "
		    "prep [BYTES]|run SYNC [wait]|late SYNC|check C\n");
		return (2);
	}
	t0 = now();
	if ((fd = open(argv[1], O_RDWR | O_CREAT, 0644)) < 0) {
		perror("open");
		return (2);
	}

	if (strcmp(argv[2], "prep") == 0) {
		len = argc > 3 ? strtoull(argv[3], NULL, 10) : PG;
		memset(buf, 'A', PG);
		for (n = 0; n < len; n += PG) {
			if (pwrite(fd, buf, PG, n) != PG) {
				perror("prep");
				return (2);
			}
		}
		if (fsync(fd) != 0) {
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
	if (strcmp(argv[2], "late") == 0 && argc > 3) {
		int rc = run_late(argv[1], argv[3]);
		fflush(stdout);
		_exit(rc);
	}
	return (2);
}
