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

. $STF_SUITE/tests/functional/slog/slog.kshlib

#
# DESCRIPTION:
#	When the source of a write can't be read for a moment, the copy stops
#	with EFAULT, and the write goes on from there once it can be read
#	again.  The part copied before that must be logged like the rest.
#
# STRATEGY:
#	1. Write and sync a file in a dataset with sync=standard, and one in
#	   a dataset with sync=always.  Their blocks stay cached, so a failed
#	   copy keeps what it has copied.
#	2. Freeze the pool, so that nothing but the ZIL reaches the disks.
#	3. Overwrite each file with one 1M write(2) whose first copy fails
#	   once.  write(2) must succeed.  fsync(2) the first file.
#	4. Export and import the pool, which replays the ZIL.  Both files must
#	   have the new data.
#

verify_runnable "global"

function cleanup_fault
{
	zinject -c all >/dev/null 2>&1
	cleanup
}

log_assert "The part of a write copied before a fault is logged."
log_onexit cleanup_fault
log_must setup
verify_inject_points

log_must zpool create $TESTPOOL $VDEV log mirror $LDEV
log_must mkdir -p $TESTDIR
log_must dd if=/dev/urandom of=$TESTDIR/old bs=1048576 count=1
log_must dd if=/dev/urandom of=$TESTDIR/new bs=1048576 count=1

for sync in standard always; do
	log_must zfs create -o compression=off -o recordsize=128k \
	    -o sync=$sync $TESTPOOL/$sync
	# The fsync makes sure the dataset has a ZIL header before freezing.
	log_must dd if=$TESTDIR/old of=/$TESTPOOL/$sync/file bs=1048576 \
	    count=1 conv=fsync
done
log_must zpool sync $TESTPOOL
log_must zpool freeze $TESTPOOL

for sync in standard always; do
	conv=notrunc
	[[ $sync == standard ]] && conv=notrunc,fsync
	# io-prefail is zinject's name for EFAULT.
	id=$(zinject -q -n dmu:write_uio -e io-prefail $TESTPOOL)
	[[ $id == +([0-9]) ]] || log_fail "zinject failed: $id"
	log_must dd if=$TESTDIR/new of=/$TESTPOOL/$sync/file bs=1048576 \
	    count=1 conv=$conv
	# The handler removes itself when it injects the error.
	[[ -z $(inject_point_field $id MATCH) ]] || \
	    log_fail "sync=$sync: the copy didn't fail"
	log_must cmp $TESTDIR/new /$TESTPOOL/$sync/file
done

log_must zpool export $TESTPOOL
log_must zpool import -f -d $VDIR $TESTPOOL

typeset -i lost=0
for sync in standard always; do
	if ! cmp $TESTDIR/new /$TESTPOOL/$sync/file; then
		log_note "sync=$sync: part of the write is lost after replay"
		lost+=1
	fi
done
(( lost == 0 )) || log_fail "$lost of 2 writes weren't logged in full"

log_pass "The part of a write copied before a fault is logged."
