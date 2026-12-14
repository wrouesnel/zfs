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

#
# Copyright (c) 2026 OpenZFS contributors.
#

#
# DESCRIPTION:
#	A fast dedup entry born before a pool checkpoint is not extended
#	with more copies while the checkpoint exists, so freeing it does
#	not put space allocated after the checkpoint in the checkpoint's
#	space map.
#	Without a checkpoint, entries are still extended.
#
# STRATEGY:
#	1. Write blocks with copies=1 and dedup=on, then checkpoint the pool.
#	2. Write the same blocks with copies=2, then free both files.
#	3. Verify that the checkpoint holds only the first copies, and that
#	   zdb can check the checkpoint of the exported pool.
#	4. Discard the checkpoint and repeat steps 1 and 2 without it.
#	5. Verify that the second write extended the entries.
#

. $STF_SUITE/include/libtest.shlib

verify_runnable "global"

TPOOL=dedupextckpt
VDEVDIR=$TEST_BASE_DIR/dedup_extend_checkpoint
MNTDIR=$VDEVDIR/mnt

function cleanup
{
	if ! poolexists $TPOOL; then
		zpool import -d $VDEVDIR $TPOOL >/dev/null 2>&1
	fi
	poolexists $TPOOL && destroy_pool $TPOOL
	rm -rf $VDEVDIR
	log_must restore_tunable DEDUP_LOG_TXG_MAX
	log_must restore_tunable DEDUP_LOG_FLUSH_ENTRIES_MIN
}

log_assert "Fast dedup entries are not extended across a pool checkpoint"
log_must save_tunable DEDUP_LOG_TXG_MAX
log_must save_tunable DEDUP_LOG_FLUSH_ENTRIES_MIN
log_onexit cleanup

# With fast dedup, an entry's blocks are freed only when the DDT log
# flushes it.  Flush the log every txg, so that the frees reach the
# checkpoint before the pool is exported.
log_must set_tunable32 DEDUP_LOG_TXG_MAX 1
log_must set_tunable32 DEDUP_LOG_FLUSH_ENTRIES_MIN 100000

log_must mkdir -p $VDEVDIR
log_must truncate -s 512M $VDEVDIR/vdev1
log_must zpool create -f -o feature@fast_dedup=enabled -o cachefile=none \
    -O dedup=on -O compression=off -O mountpoint=$MNTDIR \
    $TPOOL $VDEVDIR/vdev1
log_must zfs create -o copies=1 $TPOOL/a
log_must zfs create -o copies=2 $TPOOL/b

log_must dd if=/dev/urandom of=$MNTDIR/a/f1 bs=128k count=256
sync_pool $TPOOL
log_must zpool checkpoint $TPOOL

log_must dd if=$MNTDIR/a/f1 of=$MNTDIR/b/f1 bs=128k
sync_pool $TPOOL
log_must rm $MNTDIR/a/f1 $MNTDIR/b/f1
# The frees are logged in this txg and flushed in the next; one more sync
# is margin.
for i in 1 2 3; do
	sync_pool $TPOOL
done

# The checkpointed state held one copy of f1 (32 MiB).  The second copies
# were allocated after the checkpoint, so freeing them must not add them
# to the checkpoint's space.
typeset ckpt=$(get_pool_prop checkpoint $TPOOL)
log_note "checkpoint space after freeing both files: $ckpt"
(( ckpt < 48 * 1024 * 1024 )) || \
    log_fail "checkpoint holds $ckpt bytes, more than its 32 MiB"

log_must zpool export $TPOOL
log_must zdb -e -p $VDEVDIR $TPOOL
log_must zpool import -d $VDEVDIR $TPOOL
log_must zpool checkpoint -dw $TPOOL

# Without a checkpoint, the copies=2 write extends each entry instead of
# writing another block, so each entry is referenced twice.
log_must dd if=/dev/urandom of=$MNTDIR/a/f2 bs=128k count=256
sync_pool $TPOOL
log_must dd if=$MNTDIR/a/f2 of=$MNTDIR/b/f2 bs=128k
sync_pool $TPOOL
ratio=$(get_pool_prop dedupratio $TPOOL)
log_note "dedupratio after the copy without a checkpoint: $ratio"
[[ "$ratio" == "2.00" ]] || log_fail "entries not extended: dedupratio $ratio"

log_pass "Fast dedup entries are not extended across a pool checkpoint"
