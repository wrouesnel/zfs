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
 * Append blocks to a file with one pwrite(2) whose source has a page that
 * can't be read while the file system copies it.
 *
 * With -u the page can never be read, and the write must fail with EFAULT.
 * zfs_write() reads ahead in the first 32M of the source before it writes
 * anything, so the page has to be after that.
 *
 * Without -u the page can be read again right after the copy, and the write
 * must succeed.  Nothing depends on timing.  The source is watched with
 * userfaultfd(2), and the writing thread waits in each fault until handler()
 * has dealt with it:
 *
 * last		zfs_write() reads ahead in the source, in order, before it
 *		copies, so by now it has read bad.  Take bad away again.
 * bad		The copy got here.  Make bad inaccessible, which ends the copy
 *		early.  The write has to start this block again, so take the
 *		block's first page away as well.
 * first	The write reads ahead again.  Make bad accessible.
 *
 * With -n every page can be read.  Exits with 3 if the kernel has no
 * userfaultfd(2).
 */

#include <err.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/userfaultfd.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <unistd.h>

#define	EXIT_NO_UFFD	3

static int uffd;
static size_t pagesize;
static char *buf, *fill, *first, *bad, *last;
static volatile int step;

/* Each page holds its own letter, so that a misplaced one is noticed. */
static void
fill_page(char *dst, const char *page)
{
	memset(dst, 'A' + (page - buf) / pagesize % 26, pagesize);
}

static void
take_page(char *page)
{
	if (madvise(page, pagesize, MADV_DONTNEED) != 0)
		err(2, "madvise");
}

static void
give_page(char *page)
{
	struct uffdio_copy copy = {
		.dst = (uintptr_t)page,
		.src = (uintptr_t)fill,
		.len = pagesize
	};

	fill_page(fill, page);
	if (ioctl(uffd, UFFDIO_COPY, &copy) != 0)
		err(2, "UFFDIO_COPY");
}

static void *
handler(void *arg)
{
	struct uffdio_range range = {
		.start = (uintptr_t)bad,
		.len = pagesize
	};
	struct uffd_msg msg;

	(void) arg;
	while (read(uffd, &msg, sizeof (msg)) == sizeof (msg)) {
		size_t off = msg.arg.pagefault.address - (uintptr_t)buf;
		char *page = buf + off / pagesize * pagesize;

		if (step == 0 && page == last) {
			step = 1;
			take_page(bad);
			give_page(last);
		} else if (step == 1 && page == bad) {
			step = 2;
			take_page(first);
			if (mprotect(bad, pagesize, PROT_NONE) != 0)
				err(2, "mprotect");
			if (ioctl(uffd, UFFDIO_WAKE, &range) != 0)
				err(2, "UFFDIO_WAKE");
		} else if (step == 2 && page == first) {
			step = 3;
			if (mprotect(bad, pagesize,
			    PROT_READ | PROT_WRITE) != 0)
				err(2, "mprotect");
			give_page(bad);
			give_page(first);
		} else {
			errx(2, "unexpected fault at page %zu after step %d",
			    off / pagesize, step);
		}
	}
	err(2, "read userfaultfd");
}

static void
watch_source(size_t len)
{
	struct uffdio_api api = { .api = UFFD_API };
	struct uffdio_register reg = {
		.range = { .start = (uintptr_t)buf, .len = len },
		.mode = UFFDIO_REGISTER_MODE_MISSING
	};
	pthread_t tid;
	int error;

	uffd = syscall(SYS_userfaultfd, O_CLOEXEC);
	if (uffd < 0)
		err(errno == ENOSYS ? EXIT_NO_UFFD : 2, "userfaultfd");
	if (ioctl(uffd, UFFDIO_API, &api) != 0 ||
	    ioctl(uffd, UFFDIO_REGISTER, &reg) != 0)
		err(2, "userfaultfd ioctl");
	error = pthread_create(&tid, NULL, handler, NULL);
	if (error != 0)
		errx(2, "pthread_create: %s", strerror(error));
}

static void __attribute__((noreturn))
usage(void)
{
	errx(2, "usage: write_source_fault [-n | -u] file blocksize nblocks "
	    "badblock");
}

int
main(int argc, char **argv)
{
	size_t blocksize, badblock, len;
	int c, fd, error, no_fault = 0, unreadable = 0;
	ssize_t written;
	off_t offset;

	while ((c = getopt(argc, argv, "nu")) != -1) {
		if (c == 'n')
			no_fault = 1;
		else if (c == 'u')
			unreadable = 1;
		else
			usage();
	}
	argv += optind;
	if (argc - optind != 4)
		usage();
	blocksize = strtoull(argv[1], NULL, 0);
	len = blocksize * strtoull(argv[2], NULL, 0);
	badblock = strtoull(argv[3], NULL, 0);

	pagesize = sysconf(_SC_PAGESIZE);
	if (blocksize < 3 * pagesize || blocksize % pagesize != 0 ||
	    (badblock + 1) * blocksize > len)
		errx(2, "bad block size or number");

	buf = mmap(NULL, len, PROT_READ | PROT_WRITE,
	    MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	fill = mmap(NULL, pagesize, PROT_READ | PROT_WRITE,
	    MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	if (buf == MAP_FAILED || fill == MAP_FAILED)
		err(2, "mmap");
	/* A single page of a huge page can't be taken away. */
	(void) madvise(buf, len, MADV_NOHUGEPAGE);
	for (char *page = buf; page < buf + len; page += pagesize)
		fill_page(page, page);
	first = buf + badblock * blocksize;
	bad = first + pagesize;
	last = buf + len - pagesize;

	fd = open(argv[0], O_WRONLY | O_CREAT, 0644);
	if (fd < 0 || (offset = lseek(fd, 0, SEEK_END)) < 0)
		err(2, "%s", argv[0]);

	if (unreadable) {
		if (mprotect(bad, pagesize, PROT_NONE) != 0)
			err(2, "mprotect");
	} else if (!no_fault) {
		take_page(last);
		watch_source(len);
	}
	written = pwrite(fd, buf, len, offset);
	error = written < 0 ? errno : 0;
	(void) printf("pwrite returned %zd of %zu: %s\n", written, len,
	    strerror(error));
	if (unreadable) {
		if (error != EFAULT)
			errx(1, "the write didn't fail with EFAULT");
		return (0);
	}
	if (written != (ssize_t)len)
		errx(1, "the write didn't write everything");
	if (!no_fault && step != 3)
		errx(1, "the write didn't start the block again (step %d)",
		    step);
	return (0);
}
