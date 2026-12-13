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
 * mmap_punch_fdatasync FILE SECONDS
 *
 * Four threads, for SECONDS, on a file of one 128 KiB block whose first page
 * is mapped MAP_SHARED:
 *
 *   S  stores into the mapped page, in a loop, so it is always dirty;
 *   C  calls fdatasync(), in a loop;
 *   F  calls fdatasync(), in a loop;
 *   P  pwrite()s the second half of the block (not mapped), then punches
 *      a hole over the mapped page, in a loop.
 *
 * A syncing writeback of the mapped page ends only when its zil_commit() has
 * run, and that commit needs the block's range lock to log P's write (an
 * indirect write, in zfs_get_data()). The punch holds that range lock while
 * it truncates the page from the page cache, which waits for the page's
 * writeback. If they meet, both wait for good.
 *
 * Prints "<n> S=.. C=.. F=.. P=.." once a second, and exits 0 at the end if
 * every thread made progress. If the threads deadlock, the counters stop and
 * the process never exits: the caller must watch it with a time limit.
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
#include <unistd.h>

#define	PS	4096
#define	BLK	(128 * 1024)

static int fd;
static volatile uint64_t *map;
static volatile int stop;
static uint64_t counts[4];

static void
count(int i)
{
	__atomic_fetch_add(&counts[i], 1, __ATOMIC_RELAXED);
}

static void *
storer(void *arg)
{
	(void) arg;
	uint64_t gen = 0;

	while (!stop) {
		gen++;
		map[gen & (PS / sizeof (uint64_t) - 1)] = gen;
		count(0);
	}
	return (NULL);
}

static void *
syncer(void *arg)
{
	int i = (int)(intptr_t)arg;

	while (!stop) {
		if (fdatasync(fd) != 0) {
			perror("fdatasync");
			exit(2);
		}
		count(i);
	}
	return (NULL);
}

static void *
puncher(void *arg)
{
	(void) arg;
	static char buf[BLK / 2];

	while (!stop) {
		buf[0]++;
		if (pwrite(fd, buf, sizeof (buf), BLK / 2) != sizeof (buf)) {
			perror("pwrite");
			exit(2);
		}
		if (fallocate(fd, FALLOC_FL_PUNCH_HOLE | FALLOC_FL_KEEP_SIZE,
		    0, PS) != 0) {
			perror("fallocate");
			exit(2);
		}
		count(3);
	}
	return (NULL);
}

int
main(int argc, char **argv)
{
	static char block[BLK];
	pthread_t t[4];
	void *(*fn[4])(void *) = { storer, syncer, syncer, puncher };
	int secs, i;

	if (argc != 3) {
		(void) fprintf(stderr, "usage: %s FILE SECONDS\n", argv[0]);
		return (2);
	}
	secs = atoi(argv[2]);

	fd = open(argv[1], O_RDWR | O_CREAT | O_TRUNC, 0644);
	if (fd < 0) {
		perror(argv[1]);
		return (2);
	}
	/* One full block, so the file's block size is 128 KiB from here on */
	(void) memset(block, 'z', sizeof (block));
	if (pwrite(fd, block, BLK, 0) != BLK || fdatasync(fd) != 0) {
		perror("prewarm");
		return (2);
	}
	map = mmap(NULL, PS, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
	if (map == MAP_FAILED) {
		perror("mmap");
		return (2);
	}

	for (i = 0; i < 4; i++) {
		if ((errno = pthread_create(&t[i], NULL, fn[i],
		    (void *)(intptr_t)i)) != 0) {
			perror("pthread_create");
			return (2);
		}
	}

	for (i = 1; i <= secs; i++) {
		(void) sleep(1);
		(void) printf("%d S=%llu C=%llu F=%llu P=%llu\n", i,
		    (unsigned long long)counts[0],
		    (unsigned long long)counts[1],
		    (unsigned long long)counts[2],
		    (unsigned long long)counts[3]);
		(void) fflush(stdout);
	}

	stop = 1;
	for (i = 0; i < 4; i++)
		(void) pthread_join(t[i], NULL);

	for (i = 0; i < 4; i++) {
		if (counts[i] == 0) {
			(void) fprintf(stderr, "thread %d made no progress\n",
			    i);
			return (1);
		}
	}
	return (0);
}
