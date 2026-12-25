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
. $STF_SUITE/include/blkdev.shlib

#
# DESCRIPTION:
# 'zpool status -v' keeps the error log entry of a damaged block that only
# an older snapshot still holds, after the live file was rewritten and a
# newer snapshot was taken.  It lists the damaged files of the older
# snapshot, and the entry leaves the log only once no snapshot or clone
# holds the block any more.
#
# With feature@head_errlog, 'zpool status -v' resolves each entry through
# the snapshots of its dataset and drops the entries it finds in none of
# them.  Those snapshots are walked newest first, and the walk must skip a
# snapshot taken after the block was rewritten rather than stop at it.
#
# STRATEGY:
# 1. Create a pool on one file vdev and a dataset with files of one block
#    each, and take snapshot @old1, then @old2.
# 2. Damage every block of those files on disk; a scrub logs them all.
# 3. Case A, a rewrite and no newer snapshot: rewrite the files of one
#    dataset; 'zpool status -v' must keep every entry and list
#    @old2's files.
# 4. Case B: rewrite the files of a second dataset and take @new1 and
#    @new2.  'zpool status -v' twice, with txgs between: every entry must
#    stay, @old2's files must be listed, and they must still fail to read.
#    The same with a clone of @old1.
# 5. Destroy @new1 and @new2: every entry stays.  Destroy the clone,
#    @old1 and @old2: the entries of that dataset leave the log.
#

verify_runnable "global"

TESTPOOL2=testpool_errsnap
VDEV=$TEST_BASE_DIR/vdev_errsnap
typeset -r NF=10
typeset -r BS=65536

function cleanup
{
	destroy_pool $TESTPOOL2
	rm -f $VDEV
}

log_assert "'zpool status -v' keeps entries that only an older snapshot holds"
log_onexit cleanup

function data_errors
{
	typeset n=$(zpool status $TESTPOOL2 | \
	    sed -n 's/^errors: \([0-9][0-9]*\) data errors.*/\1/p')
	if [[ -z "$n" ]]; then
		zpool status $TESTPOOL2 | \
		    grep -q '^errors: No known data errors' && n=0
	fi
	echo ${n:--1}
}

# 'zpool status -v' twice, two txgs after each (dropped entries are
# removed from the log in syncing context).
function status_v
{
	typeset i
	for i in 1 2; do
		log_must eval "zpool status -v $TESTPOOL2 > /dev/null"
		log_must zpool sync $TESTPOOL2
		log_must zpool sync $TESTPOOL2
	done
}

function listed # snapshot-path-prefix
{
	zpool status -v $TESTPOOL2 | grep -c "$1"
}

log_must rm -f $VDEV
log_must truncate -s $MINVDEVSIZE $VDEV
log_must zpool create -O compression=off -O recordsize=$BS $TESTPOOL2 $VDEV
log_must test "$(get_pool_prop feature@head_errlog $TESTPOOL2)" = "active"

for d in fsa fsb; do
	log_must zfs create $TESTPOOL2/$d
	mnt=$(get_prop mountpoint $TESTPOOL2/$d)
	for i in $(seq $NF); do
		log_must dd if=/dev/urandom of=$mnt/f$i bs=$BS count=1
	done
	log_must zpool sync $TESTPOOL2
	log_must zfs snapshot $TESTPOOL2/$d@old1
	log_must zpool sync $TESTPOOL2
	log_must zfs snapshot $TESTPOOL2/$d@old2
done
log_must zfs clone $TESTPOOL2/fsb@old1 $TESTPOOL2/clone

for d in fsa fsb; do
	mnt=$(get_prop mountpoint $TESTPOOL2/$d)
	for i in $(seq $NF); do
		corrupt_blocks_at_level $mnt/f$i 0
	done
done
log_must zpool export $TESTPOOL2
log_must zpool import -d $TEST_BASE_DIR $TESTPOOL2
log_must zpool scrub -w $TESTPOOL2
typeset -i n=$(data_errors)
log_note "a scrub logged $n errors"
((n >= 2 * NF)) || log_fail "setup: only $n errors logged"

#
# Case A: rewrite without a newer snapshot.
#
mnt=$(get_prop mountpoint $TESTPOOL2/fsa)
for i in $(seq $NF); do
	log_must dd if=/dev/urandom of=$mnt/f$i bs=$BS count=1 conv=notrunc
done
log_must zpool sync $TESTPOOL2
status_v
typeset -i got=$(data_errors)
((got == n)) || log_fail "rewrite, no newer snapshot: $got errors left of $n"
((NF <= $(listed "$TESTPOOL2/fsa@old2:"))) || \
    log_fail "rewrite, no newer snapshot: fsa@old2's files not listed"

#
# Case B: rewrite, then newer snapshots.
#
mnt=$(get_prop mountpoint $TESTPOOL2/fsb)
for i in $(seq $NF); do
	log_must dd if=/dev/urandom of=$mnt/f$i bs=$BS count=1 conv=notrunc
done
log_must zpool sync $TESTPOOL2
for d in fsa fsb; do
	log_must zfs snapshot $TESTPOOL2/$d@new1
	log_must zpool sync $TESTPOOL2
	log_must zfs snapshot $TESTPOOL2/$d@new2
done
status_v
got=$(data_errors)
((got == n)) || \
    log_fail "rewrite, newer snapshots: $got errors left of $n"
for d in fsa fsb; do
	((NF <= $(listed "$TESTPOOL2/$d@old2:"))) || \
	    log_fail "rewrite, newer snapshots: $d@old2's files not listed"
done
((NF <= $(listed "$TESTPOOL2/clone/"))) || \
    log_fail "rewrite, newer snapshots: the clone's files not listed"
for i in $(seq $NF); do
	log_mustnot eval "cat /$TESTPOOL2/fsb/.zfs/snapshot/old2/f$i > /dev/null"
done

#
# Destroying the newer snapshots changes nothing; destroying everything
# that holds fsb's damaged blocks removes its entries.
#
log_must zfs destroy $TESTPOOL2/fsb@new1
log_must zfs destroy $TESTPOOL2/fsb@new2
status_v
got=$(data_errors)
((got == n)) || log_fail "newer snapshots destroyed: $got errors left of $n"

log_must zfs destroy $TESTPOOL2/clone
log_must zfs destroy $TESTPOOL2/fsb@old1
log_must zfs destroy $TESTPOOL2/fsb@old2
status_v
got=$(data_errors)
log_note "after destroying fsb's old snapshots: $got errors left"
((got < n)) || \
    log_fail "fsb's damaged blocks are gone, but $got of $n errors stay"
((0 == $(listed "$TESTPOOL2/fsb"))) || \
    log_fail "fsb's entries are still listed after its blocks are gone"
((NF <= $(listed "$TESTPOOL2/fsa@old2:"))) || \
    log_fail "fsa@old2's files are no longer listed"

log_pass "'zpool status -v' keeps entries that only an older snapshot holds"
