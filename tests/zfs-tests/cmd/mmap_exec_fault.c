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
 * mmap_exec_fault <ready>
 *
 * Run from a copy of this program on the filesystem under test.  Its
 * function far_away() sits on a page of its own, 256 KiB from the rest
 * of the code, so starting the program does not read that page in.  The
 * program checks with mincore() that the page is not cached, creates
 * <ready>, waits for SIGUSR1 and then calls far_away(): an instruction
 * fetch that faults that page of the executable in.  It prints "far_away
 * ran" and exits 0 when the call returns the expected value.
 *
 * Exit codes: 0 ok, 1 error, 2 usage, 3 the page was already cached (the
 * fault would not have needed the filesystem).
 */

#include <fcntl.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include <sys/mman.h>

#define	FAR_ALIGN	(1 << 18)

static int far_away(int)
    __attribute__((noinline, aligned(FAR_ALIGN),
    section(".text.mmap_exec_fault_far")));

static int
far_away(int x)
{
	return (x * 3 + 1);
}

int
main(int argc, char **argv)
{
	long pagesize = sysconf(_SC_PAGESIZE);
	int (*volatile fn)(int) = far_away;
	uintptr_t page = (uintptr_t)fn & ~(uintptr_t)(pagesize - 1);
#if defined(__FreeBSD__)
	char vec = 0;
#else
	unsigned char vec = 0;
#endif
	sigset_t set;
	int sig, fd;

	if (argc != 2) {
		(void) fprintf(stderr, "usage: %s <ready>\n", argv[0]);
		return (2);
	}

	if (mincore((void *)page, pagesize, (void *)&vec) != 0) {
		perror("mincore");
		return (1);
	}
	if (vec & 1) {
		(void) fprintf(stderr, "the page of far_away() is cached\n");
		return (3);
	}

	(void) sigemptyset(&set);
	(void) sigaddset(&set, SIGUSR1);
	if (sigprocmask(SIG_BLOCK, &set, NULL) != 0) {
		perror("sigprocmask");
		return (1);
	}
	if ((fd = open(argv[1], O_WRONLY | O_CREAT, 0644)) == -1) {
		perror("open ready file");
		return (1);
	}
	(void) close(fd);
	if (sigwait(&set, &sig) != 0) {
		perror("sigwait");
		return (1);
	}

	if (fn(14) != 43) {
		(void) fprintf(stderr, "far_away() returned a wrong value\n");
		return (1);
	}
	(void) printf("far_away ran\n");
	return (0);
}
