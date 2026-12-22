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
 * Store a byte into every byte of an existing file through a shared
 * mapping, and exit without syncing it, leaving the file's pages dirty in
 * the page cache for writeback to find.  The file's size is not changed.
 *
 * usage: mmap_dirty <file> <byte>
 *
 * <byte> is a number from 0 to 255 (strtol base 0, so 0xa5 works).  Exits
 * 0 once every page was stored into, and 2 on errors.
 */

#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

static __attribute__((noreturn)) void
fail(const char *what)
{
	perror(what);
	exit(2);
}

int
main(int argc, char *argv[])
{
	struct stat st;
	char *end;
	long byte;
	char *p;
	int fd;

	if (argc != 3) {
		(void) fprintf(stderr, "usage: mmap_dirty <file> <byte>\n");
		exit(2);
	}
	byte = strtol(argv[2], &end, 0);
	if (*argv[2] == '\0' || *end != '\0' || byte < 0 || byte > 255) {
		(void) fprintf(stderr, "mmap_dirty: bad byte '%s'\n", argv[2]);
		exit(2);
	}

	if ((fd = open(argv[1], O_RDWR)) < 0)
		fail("open");
	if (fstat(fd, &st) != 0)
		fail("fstat");
	if (st.st_size == 0) {
		(void) fprintf(stderr, "mmap_dirty: %s is empty\n", argv[1]);
		exit(2);
	}

	p = mmap(NULL, st.st_size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
	if (p == MAP_FAILED)
		fail("mmap");
	(void) memset(p, (int)byte, st.st_size);
	if (munmap(p, st.st_size) != 0)
		fail("munmap");
	(void) close(fd);

	return (0);
}
