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
 * Helper for the tests that check that pages cached through mmap() do not
 * outlive a rollback or a forced receive (openzfs #10931).
 *
 *   mmap_stale_check touch <file>
 *       fault in every page through a read-only mapping
 *   mmap_stale_check csum <file>
 *       print a checksum of the contents, using pread()
 *   mmap_stale_check msum <file>
 *       print the same checksum, using a read-only mapping
 *   mmap_stale_check fault <file> <ready>
 *       map the file read-only, create <ready>, wait for SIGUSR1, then
 *       fault in every page
 *   mmap_stale_check dirty <file> <ready>
 *       map the file shared and writable, dirty every page, create
 *       <ready>, wait for SIGUSR1, then write the pages back with msync()
 *   mmap_stale_check readahead <file> <ready>
 *       map the file read-only with MADV_HUGEPAGE, so that a fault reads
 *       ahead a batch of pages (Linux), create <ready>, wait for SIGUSR1,
 *       then fault in a page in the middle of the file and then every page
 *       (exits 4 if the kernel refuses MADV_HUGEPAGE)
 *
 * The mapping created by "touch" is gone when the program exits, but the
 * pages it faulted in stay resident in the page cache.
 */

#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <unistd.h>
#include <fcntl.h>
#include <signal.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/types.h>

#define	FNV_OFFSET	0xcbf29ce484222325ULL
#define	FNV_PRIME	0x100000001b3ULL
#define	CHUNK		(1024 * 1024)

static uint64_t
fnv1a(uint64_t h, const unsigned char *p, size_t n)
{
	for (size_t i = 0; i < n; i++) {
		h ^= p[i];
		h *= FNV_PRIME;
	}
	return (h);
}

static void *
map_file(int fd, size_t size)
{
	void *map = mmap(NULL, size, PROT_READ, MAP_SHARED, fd, 0);

	if (map == MAP_FAILED) {
		perror("mmap");
		exit(1);
	}
	return (map);
}

static void
do_touch(int fd, size_t size)
{
	long pagesize = sysconf(_SC_PAGESIZE);
	const volatile unsigned char *map = map_file(fd, size);
	unsigned char sink = 0;

	for (size_t off = 0; off < size; off += pagesize)
		sink ^= map[off];

	(void) munmap((void *)map, size);
	(void) sink;
}

/*
 * Create the ready file, then wait for SIGUSR1.  The caller opens and maps
 * the file before it starts a rollback, so that only the page faults or
 * the writeback, which hold page locks, happen while the filesystem is
 * suspended.
 */
static void
wait_go(const char *ready)
{
	sigset_t set;
	int sig, fd;

	(void) sigemptyset(&set);
	(void) sigaddset(&set, SIGUSR1);
	if (sigprocmask(SIG_BLOCK, &set, NULL) != 0) {
		perror("sigprocmask");
		exit(1);
	}
	if ((fd = open(ready, O_WRONLY | O_CREAT, 0644)) == -1) {
		perror("open ready file");
		exit(1);
	}
	(void) close(fd);
	if (sigwait(&set, &sig) != 0) {
		perror("sigwait");
		exit(1);
	}
}

static void
do_fault(int fd, size_t size, const char *ready)
{
	long pagesize = sysconf(_SC_PAGESIZE);
	const volatile unsigned char *map = map_file(fd, size);
	unsigned char sink = 0;

	wait_go(ready);
	for (size_t off = 0; off < size; off += pagesize)
		sink ^= map[off];

	(void) munmap((void *)map, size);
	(void) sink;
}

static void
do_dirty(int fd, size_t size, const char *ready)
{
	long pagesize = sysconf(_SC_PAGESIZE);
	unsigned char *map = mmap(NULL, size, PROT_READ | PROT_WRITE,
	    MAP_SHARED, fd, 0);

	if (map == MAP_FAILED) {
		perror("mmap");
		exit(1);
	}
	for (size_t off = 0; off < size; off += pagesize)
		map[off] ^= 0xff;

	wait_go(ready);
	/* Writeback may fail once the file is rolled back; that's fine. */
	(void) msync(map, size, MS_SYNC);
	(void) munmap(map, size);
}

static void
do_readahead(int fd, size_t size, const char *ready)
{
	long pagesize = sysconf(_SC_PAGESIZE);
	const volatile unsigned char *map = map_file(fd, size);
	unsigned char sink = 0;

#ifdef MADV_HUGEPAGE
	if (madvise((void *)map, size, MADV_HUGEPAGE) != 0) {
		perror("madvise(MADV_HUGEPAGE)");
		exit(4);
	}
#else
	(void) fprintf(stderr, "MADV_HUGEPAGE not available\n");
	exit(4);
#endif
	wait_go(ready);
	sink ^= map[(size / 2) & ~(size_t)(pagesize - 1)];
	for (size_t off = 0; off < size; off += pagesize)
		sink ^= map[off];

	(void) munmap((void *)map, size);
	(void) sink;
}

static uint64_t
do_csum(int fd, size_t size)
{
	unsigned char *buf = malloc(CHUNK);
	uint64_t h = FNV_OFFSET;
	size_t off = 0;

	if (buf == NULL) {
		perror("malloc");
		exit(1);
	}
	while (off < size) {
		size_t len = size - off < CHUNK ? size - off : CHUNK;
		ssize_t n = pread(fd, buf, len, off);

		if (n <= 0) {
			perror("pread");
			exit(1);
		}
		h = fnv1a(h, buf, n);
		off += n;
	}
	free(buf);
	return (h);
}

static uint64_t
do_msum(int fd, size_t size)
{
	void *map = map_file(fd, size);
	uint64_t h = fnv1a(FNV_OFFSET, map, size);

	(void) munmap(map, size);
	return (h);
}

int
main(int argc, char **argv)
{
	struct stat st;
	int fd;

	int wait = argc == 4 && (strcmp(argv[1], "fault") == 0 ||
	    strcmp(argv[1], "dirty") == 0 ||
	    strcmp(argv[1], "readahead") == 0);

	if (!wait && (argc != 3 || (strcmp(argv[1], "touch") != 0 &&
	    strcmp(argv[1], "csum") != 0 && strcmp(argv[1], "msum") != 0))) {
		(void) fprintf(stderr,
		    "usage: %s touch|csum|msum <file>\n"
		    "       %s fault|dirty|readahead <file> <ready>\n",
		    argv[0], argv[0]);
		exit(2);
	}

	if ((fd = open(argv[2], strcmp(argv[1], "dirty") == 0 ?
	    O_RDWR : O_RDONLY)) == -1) {
		perror("open");
		exit(1);
	}
	if (fstat(fd, &st) == -1 || st.st_size == 0) {
		(void) fprintf(stderr, "%s: cannot stat or empty file\n",
		    argv[2]);
		exit(1);
	}

	if (strcmp(argv[1], "touch") == 0) {
		do_touch(fd, st.st_size);
	} else if (strcmp(argv[1], "fault") == 0) {
		do_fault(fd, st.st_size, argv[3]);
	} else if (strcmp(argv[1], "dirty") == 0) {
		do_dirty(fd, st.st_size, argv[3]);
	} else if (strcmp(argv[1], "readahead") == 0) {
		do_readahead(fd, st.st_size, argv[3]);
	} else {
		uint64_t h = strcmp(argv[1], "csum") == 0 ?
		    do_csum(fd, st.st_size) : do_msum(fd, st.st_size);

		(void) printf("%016llx\n", (unsigned long long)h);
	}

	(void) close(fd);
	return (0);
}
