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
 * Keep POSIX asynchronous reads or writes outstanding on a file or device
 * that is renamed back and forth between two names.  After an error, open
 * whichever name exists, and go on.  Writes always write the same data, and
 * reads check it.  For FreeBSD, as it uses aio_waitcomplete(2).
 */

#include <sys/types.h>

#include <aio.h>
#include <err.h>
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define	REQS	16
#define	SIZE	65536
#define	WORDS	(SIZE / sizeof (uint64_t))
/* Check a word in each 4 KiB: more would leave fewer requests outstanding. */
#define	STEP	(4096 / sizeof (uint64_t))

static uint64_t buf[REQS][WORDS] __attribute__((aligned(4096)));
static struct aiocb cb[REQS];
static int writing;

static uint64_t
word(int req, size_t i)
{
	return ((req * WORDS + i + 1) * 0x9e3779b97f4a7c15ULL);
}

static int
start(int fd, int req)
{
	memset(&cb[req], 0, sizeof (cb[req]));
	cb[req].aio_fildes = fd;
	cb[req].aio_buf = buf[req];
	cb[req].aio_nbytes = SIZE;
	cb[req].aio_offset = (off_t)req * SIZE;
	for (size_t i = 0; !writing && i < WORDS; i += STEP)
		buf[req][i] = 0;
	return (writing ? aio_write(&cb[req]) : aio_read(&cb[req]));
}

static void
check(int req)
{
	for (size_t i = 0; i < WORDS; i += STEP) {
		if (buf[req][i] != word(req, i))
			errx(1, "wrong data in block %d at %zu", req,
			    i * sizeof (uint64_t));
	}
}

int
main(int argc, char **argv)
{
	unsigned long done = 0, failed = 0, opens = 0;

	if (argc != 5 || (strcmp(argv[1], "read") != 0 &&
	    strcmp(argv[1], "write") != 0)) {
		fprintf(stderr, "usage: %s read|write SECONDS NAME1 NAME2\n",
		    argv[0]);
		return (2);
	}
	writing = strcmp(argv[1], "write") == 0;
	time_t end = time(NULL) + atoi(argv[2]);

	for (int req = 0; req < REQS; req++) {
		for (size_t i = 0; i < WORDS; i++)
			buf[req][i] = word(req, i);
	}

	for (int name = 0; time(NULL) < end; name ^= 1) {
		int live = 0, stop = 0;

		int fd = open(argv[3 + name], writing ? O_RDWR : O_RDONLY);
		if (fd < 0)
			continue;
		opens++;

		for (int req = 0; req < REQS; req++) {
			if (start(fd, req) == 0) {
				live++;
			} else {
				failed++;
				stop = 1;
			}
		}
		while (live > 0) {
			struct aiocb *cbp = NULL;
			ssize_t n = aio_waitcomplete(&cbp, NULL);

			if (cbp == NULL) {
				if (errno == EINTR)
					continue;
				err(1, "aio_waitcomplete");
			}
			live--;
			if (time(NULL) >= end)
				stop = 1;
			if (n != SIZE) {
				failed++;
				stop = 1;
				continue;
			}
			done++;
			if (!writing)
				check(cbp - cb);
			if (stop)
				continue;
			if (start(fd, cbp - cb) == 0) {
				live++;
			} else {
				failed++;
				stop = 1;
			}
		}
		(void) close(fd);
	}

	printf("%s: %lu done, %lu failed, opened %lu times\n", argv[1], done,
	    failed, opens);
	return (done > 0 ? 0 : 1);
}
