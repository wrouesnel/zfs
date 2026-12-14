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
. $STF_SUITE/include/kstat.shlib

#
# DESCRIPTION:
#	fsync() of an indirect write must flush the write cache of the data
#	vdev that holds the block, not only the log device.
#
#	An indirect log record points at a block on a data vdev.  Until that
#	vdev's cache is flushed, a power loss can lose the block, and log
#	claim then stops at that record, losing it and every later one.
#	dmu_sync() records the block's vdevs in the log block so the commit
#	flushes them; a Direct I/O write is logged without dmu_sync() and
#	must record them too.
#
# STRATEGY:
#	1. Create a pool with one data vdev and a separate log device, and
#	   stop txgs from syncing on their own
#	2. Count the flushes the data vdev receives (a zinject handler that
#	   matches every flush and practically never fails one) while NREC
#	   full-block writes are each followed by fsync():
#	   a. buffered writes with logbias=throughput (indirect, dmu_sync())
#	   b. Direct I/O writes
#	3. Each case must flush the data vdev at least once per fsync()
#

verify_runnable "global"

function cleanup_fs
{
	zinject -c all
	restore_tunable TXG_TIMEOUT
	cleanup
}

log_assert "fsync() of an indirect write flushes the data vdev."
log_onexit cleanup_fs
log_must setup
log_must save_tunable TXG_TIMEOUT

typeset file=/$TESTPOOL/$TESTFS/file
typeset -i NREC=8
typeset -i i
set -A vdevs $VDIR/big $VDIR/e

log_must truncate -s 1g ${vdevs[0]}
log_must zpool create $TESTPOOL ${vdevs[0]} log ${vdevs[1]}
log_must zfs create -o compression=off -o recordsize=128k $TESTPOOL/$TESTFS

log_must mkdir -p $TESTDIR
log_must dd if=/dev/urandom of=$TESTDIR/blk bs=128k count=1
log_must dd if=/dev/zero of=$file bs=128k count=$NREC

# Create the ZIL header now, so that the fsyncs below don't sync a txg.
log_must dd if=/dev/zero of=/$TESTPOOL/$TESTFS/sync \
    oflag=sync bs=1 count=1
log_must sync_pool $TESTPOOL

# Stop txgs from syncing on their own.  The sync thread picks up the new
# timeout after the next txg.
log_must set_tunable32 TXG_TIMEOUT 3600
log_must sync_pool $TESTPOOL

#
# Write and fsync() each block of the file, and set flushes to the number
# of flushes the data vdev received.  $1 is "-D" for Direct I/O.
#
typeset -i flushes
function count_flushes
{
	typeset dio=$1
	typeset -i n

	log_must zinject -d ${vdevs[0]} -e io -T flush -f 0.0001 $TESTPOOL
	for ((n = 0; n < NREC; n++)); do
		stride_dd -i $TESTDIR/blk -o $file -b 131072 -c 1 -k $n \
		    $dio || log_fail "write $n failed"
		dd if=/dev/null of=$file conv=notrunc,fsync 2>/dev/null || \
		    log_fail "fsync $n failed"
	done
	flushes=$(zinject | awk '$1 ~ /^[0-9]+$/ && $4 == "flush" { print $7 }')
	log_must zinject -c all
	log_must sync_pool $TESTPOOL
}

#
# a. Buffered indirect writes, logged through dmu_sync().
#
log_must zfs set logbias=throughput $TESTPOOL/$TESTFS
count_flushes
log_note "buffered, logbias=throughput: $flushes data vdev flushes" \
    "for $NREC fsyncs"
((flushes >= NREC)) || log_fail "buffered indirect writes:" \
    "$flushes data vdev flushes for $NREC fsyncs"

#
# b. Direct I/O writes.
#
log_must zfs set logbias=latency $TESTPOOL/$TESTFS
typeset -i before=$(kstat_pool $TESTPOOL iostats.direct_write_count)
count_flushes -D
typeset -i after=$(kstat_pool $TESTPOOL iostats.direct_write_count)
log_note "Direct I/O: $((after - before)) direct writes," \
    "$flushes data vdev flushes for $NREC fsyncs"
((after - before >= NREC)) || log_fail "the writes did not use Direct I/O"
((flushes >= NREC)) || log_fail "Direct I/O writes:" \
    "$flushes data vdev flushes for $NREC fsyncs"

log_pass "fsync() of an indirect write flushes the data vdev."
