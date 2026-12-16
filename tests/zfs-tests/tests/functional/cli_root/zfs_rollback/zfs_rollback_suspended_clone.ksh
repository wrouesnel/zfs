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
#	Block cloning (FICLONE, copy_file_range and FIDEDUPERANGE) must not
#	read zfsvfs->z_os before it takes the teardown lock, because a
#	rollback or receive of the mounted filesystem replaces z_os.  The
#	Linux entry points checked the pool's block_cloning feature through
#	z_os first.
#
# STRATEGY:
#	1. Create a filesystem with two identical files, and snapshot it.
#	2. For each of clone, copy and dedupe: open both files, pause a
#	   rollback of the mounted filesystem at rollback:suspended, and run
#	   the operation on the open descriptors.
#	3. Let the rollback go on.  Check that it succeeds, that the
#	   operation finishes and succeeds, and that the kernel reported no
#	   error.
#

verify_runnable "global"

is_linux || log_unsupported "Linux-only test"
verify_inject_points
[[ "$(get_tunable BCLONE_ENABLED)" == "1" ]] ||
    log_unsupported "block cloning is disabled (zfs_bclone_enabled=0)"
[[ "$(get_pool_prop feature@block_cloning $TESTPOOL)" != "disabled" ]] ||
    log_unsupported "the block_cloning feature is disabled"

typeset fs=$TESTPOOL/$TESTFS/suspended_clone
typeset mnt=$TESTDIR/suspended_clone
typeset snap=$fs@s
typeset out=$TEST_BASE_DIR/suspended_clone.$$

function cleanup
{
	touch $out.go
	suspended_rollback_cleanup
	wait
	datasetexists $fs && destroy_dataset $fs -r
	rm -f $out.*
}

log_assert "Block cloning does not read the objset of a suspended filesystem"
log_onexit cleanup

log_must zfs create -o recordsize=128k -o mountpoint=$mnt $fs
log_must dd if=/dev/urandom of=$mnt/a bs=128k count=1
log_must cp $mnt/a $mnt/b
log_must zfs snapshot $snap
log_must zpool sync $TESTPOOL

suspended_mark_kmsg
for op in clone copy dedupe; do
	rm -f $out.go
	suspended_fd_op $op $mnt/a $mnt/b $out.go $out.$op
	suspended_wait_file $out.$op.ready ||
	    log_fail "the $op helper did not start"

	suspended_rollback_start $TESTPOOL $snap
	log_must touch $out.go
	suspended_rollback_finish

	suspended_wait_file $out.$op
	log_note "$op: $(cat $out.$op 2>/dev/null)"
	suspended_check_kmsg
	log_must test "$(cat $out.$op 2>/dev/null)" = "ok"
	wait
done

log_pass "Block cloning does not read the objset of a suspended filesystem"
