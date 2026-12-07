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
 * Call zfs_show_diffs() with the write end of a pipe and leave it to
 * libzfs to close it, as some programs do.  Then print what is in the pipe.
 * The reader has to get end-of-file, whether the diff worked or not.
 *
 * The output has to fit in the pipe, since it is read after the call.
 *
 * usage: zfs_diff_pipe <fs@snapshot> [fs@snapshot]
 * exit status: 0 if the diff worked, 1 if it failed, 2 if end-of-file
 * didn't come or for any other error
 */

#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include <libzfs.h>

int
main(int argc, char *argv[])
{
	char fs[ZFS_MAX_DATASET_NAME_LEN], buf[4096];
	libzfs_handle_t *hdl;
	zfs_handle_t *zhp;
	int fds[2], err;
	ssize_t n;

	if (argc < 2 || argc > 3) {
		fprintf(stderr, "usage: %s <fs@snapshot> [fs@snapshot]\n",
		    argv[0]);
		return (2);
	}

	(void) strlcpy(fs, argv[1], sizeof (fs));
	fs[strcspn(fs, "@")] = '\0';

	if ((hdl = libzfs_init()) == NULL) {
		fprintf(stderr, "libzfs_init failed\n");
		return (2);
	}
	libzfs_print_on_error(hdl, B_TRUE);
	if ((zhp = zfs_open(hdl, fs, ZFS_TYPE_FILESYSTEM)) == NULL)
		return (2);

	if (pipe(fds) != 0 || fcntl(fds[0], F_SETFL, O_NONBLOCK) != 0) {
		perror("pipe");
		return (2);
	}

	err = zfs_show_diffs(zhp, fds[1], argv[1], argc > 2 ? argv[2] : NULL,
	    ZFS_DIFF_PARSEABLE);

	while ((n = read(fds[0], buf, sizeof (buf))) > 0)
		(void) fwrite(buf, 1, n, stdout);
	if (n != 0) {
		perror("no end-of-file");
		return (2);
	}

	zfs_close(zhp);
	libzfs_fini(hdl);
	return (err != 0);
}
