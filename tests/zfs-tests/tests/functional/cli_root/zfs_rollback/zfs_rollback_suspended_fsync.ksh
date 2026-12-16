#!/bin/ksh -p
# SPDX-License-Identifier: CDDL-1.0
#
# This file and its contents are supplied under the terms of the
# Common Development and Distribution License ("CDDL"), version 1.0.
# You may only use this file in accordance with the terms of version
# 1.0 of the CDDL.
#
# A full copy of the text of the CDDL should have accompanied this
# source.  A copy of the CDDL is also available via the Internet at
# https://opensource.org/license/CDDL-1.0.
#

. $STF_SUITE/include/libtest.shlib
. $STF_SUITE/tests/functional/cli_root/zfs_rollback/zfs_rollback_suspended.kshlib

#
# DESCRIPTION:
#	fsync must not read zfsvfs->z_os before it takes the teardown lock,
#	because a rollback or receive of the mounted filesystem replaces
#	z_os.  zfs_fsync() read z_os->os_sync first.
#
# STRATEGY:
#	1. Create a filesystem with a file, and snapshot it.
#	2. Open the file, then pause a rollback of the mounted filesystem at
#	   rollback:suspended, and fsync the open descriptor.
#	3. Let the rollback go on.  Check that it succeeds, that the fsync
#	   finishes and succeeds, and that the kernel reported no error.
#

verify_runnable "global"

is_linux || log_unsupported "Linux-only test"
verify_inject_points

typeset fs=$TESTPOOL/$TESTFS/suspended_fsync
typeset mnt=$TESTDIR/suspended_fsync
typeset snap=$fs@s
typeset out=$TEST_BASE_DIR/suspended_fsync.$$

function cleanup
{
	touch $out.go
	suspended_rollback_cleanup
	wait
	datasetexists $fs && destroy_dataset $fs -r
	rm -f $out.*
}

log_assert "fsync does not read the objset of a suspended filesystem"
log_onexit cleanup

log_must zfs create -o mountpoint=$mnt $fs
log_must dd if=/dev/urandom of=$mnt/file bs=128k count=1
log_must zfs snapshot $snap
log_must zpool sync $TESTPOOL

suspended_fd_op fsync $mnt/file $mnt/file $out.go $out.fsync
suspended_wait_file $out.fsync.ready || log_fail "the fsync helper did not start"

suspended_mark_kmsg
suspended_rollback_start $TESTPOOL $snap
log_must touch $out.go
suspended_rollback_finish

suspended_wait_file $out.fsync
log_note "fsync: $(cat $out.fsync 2>/dev/null)"
suspended_check_kmsg
log_must test "$(cat $out.fsync 2>/dev/null)" = "ok"

log_pass "fsync does not read the objset of a suspended filesystem"
