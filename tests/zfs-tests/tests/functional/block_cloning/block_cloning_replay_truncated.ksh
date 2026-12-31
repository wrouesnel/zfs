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

#
# DESCRIPTION:
# A file that was extended and truncated to zero in one txg must be
# synced with a maxblkid of 0.  If the extending write's maxblkid stays
# on disk, a clone that grows the file's block size is logged, but its
# replay after a crash can't grow the block and fails with EINVAL.  Log
# replay stops there, so that clone and every record after it are lost
# although fsync had returned success.  See openzfs/zfs#18322.
#
# STRATEGY:
# 1. Create a pool with a log and a file with 128K blocks to clone.
# 2. With the txg held open, write 16 blocks of 4K to a second file and
#    truncate it to zero, then sync.
# 3. Freeze the pool, so that what follows is only in the intent log.
# 4. Clone the first file into the second and fsync it, then write a
#    third file and fsync it.
# 5. Unmount, check that the log holds the clone and the write of the third
#    file, and export the pool.
# 6. Import the pool, which replays the log.
# 7. Check the contents of the clone and of the third file.
#

verify_runnable "global"

export VDIR=$TEST_BASE_DIR/disk-bclone
typeset src=/$TESTPOOL/$TESTFS/src
typeset dst=/$TESTPOOL/$TESTFS/dst
typeset after=/$TESTPOOL/$TESTFS/after
typeset src_copy=$TEST_BASE_DIR/replay_truncated.src
typeset after_copy=$TEST_BASE_DIR/replay_truncated.after
typeset records=$TEST_BASE_DIR/replay_truncated.log

function cleanup
{
	[[ -n "$txg_timeout" ]] && set_tunable64 TXG_TIMEOUT $txg_timeout
	datasetexists $TESTPOOL && destroy_pool $TESTPOOL
	rm -rf $VDIR
	rm -f $src_copy $after_copy $records
}

log_onexit cleanup
log_assert "A clone into a file truncated in the txg that extended it is" \
	"replayed, and so is what was logged after it"

typeset txg_timeout=$(get_tunable TXG_TIMEOUT)

log_must mkdir -p $VDIR
log_must truncate -s $MINVDEVSIZE $VDIR/a $VDIR/log
log_must dd if=/dev/urandom of=$src_copy bs=128k count=8
log_must dd if=/dev/urandom of=$after_copy bs=128k count=2

log_must zpool create -o feature@block_cloning=enabled $TESTPOOL \
	$VDIR/a log $VDIR/log
log_must zfs create -o recordsize=128k $TESTPOOL/$TESTFS
log_must dd if=$src_copy of=$src bs=128k
log_must zfs set recordsize=4k $TESTPOOL/$TESTFS

# Keep the writes and the truncate in one txg.
log_must set_tunable64 TXG_TIMEOUT 3600
log_must zpool sync $TESTPOOL
log_must dd if=/dev/urandom of=$dst bs=4k count=16
log_must truncate -s 0 $dst
log_must set_tunable64 TXG_TIMEOUT $txg_timeout
log_must zpool sync $TESTPOOL
typeset obj=$(get_objnum $dst)
log_note "synced: $(zdb -dddd $TESTPOOL/$TESTFS $obj | grep maxblkid)"
log_must zfs set recordsize=128k $TESTPOOL/$TESTFS
log_must zpool sync $TESTPOOL

# ZIL records are only written while the pool is frozen if a ZIL header
# exists already.  Write a file synchronously to create it.
log_must dd if=/dev/zero of=/$TESTPOOL/$TESTFS/sync \
    conv=fdatasync,fsync bs=1 count=1

log_must zpool freeze $TESTPOOL
log_must clonefile -f $src $dst 0 0 1048576
log_must dd if=/dev/null of=$dst conv=notrunc,fsync
log_must dd if=$after_copy of=$after bs=128k conv=fsync
log_must cmp $src_copy $dst
log_must cmp $after_copy $after
typeset after_obj=$(get_objnum $after)

log_must zfs unmount /$TESTPOOL/$TESTFS
log_must eval "zdb -iii $TESTPOOL/$TESTFS >$records"
log_must grep "foid $obj, offset 0, length 100000, blksize 20000" $records
log_must grep "foid $after_obj, offset 0, length" $records
log_must zpool export $TESTPOOL
log_must zpool import -f -d $VDIR $TESTPOOL

log_note "replayed: $(ls -l /$TESTPOOL/$TESTFS)"
log_must cmp $src_copy $dst
log_must cmp $after_copy $after
log_must cmp $src_copy $src

log_must zpool sync $TESTPOOL
log_must zdb -b $TESTPOOL

log_pass "A clone into a file truncated in the txg that extended it is" \
	"replayed, and so is what was logged after it"
