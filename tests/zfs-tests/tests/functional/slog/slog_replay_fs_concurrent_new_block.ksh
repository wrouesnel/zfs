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
# Copyright (c) 2026 by Will Rouesnel.
#

. $STF_SUITE/tests/functional/slog/slog.kshlib

#
# DESCRIPTION:
#	Concurrent sync writes into a new block of a new file are logged
#	and replayed with their data, and a hole punched over one of them
#	frees it.
#
#	The first writer to dirty a block past dn_maxblkid publishes its
#	dirty record before it raises dn_maxblkid.  A second writer can
#	find the block already dirty in that window, copy its data in, and
#	read it back for its WR_COPIED log record, or punch a hole over it,
#	while dn_maxblkid still says the block can't exist: the read
#	returns zeros, which the log records and replay writes back, and
#	the free is skipped (openzfs/zfs#19766).
#
#	dbuf_dirty_new_block_delay_ms holds the first writer of each new
#	block in that window, so the other writers always land in it.
#
# STRATEGY:
#	1. Create a pool with a slog, a dataset with a 128K recordsize, and
#	   freeze the pool, so everything after is replayed.
#	2. With dbuf_dirty_new_block_delay_ms set, for each of a few new
#	   O_DSYNC files start 8 threads together, each writing 4K
#	   (WR_COPIED) into the file's second block.  Check from the debug
#	   log that the first writer of every file was held.
#	3. Check the data in the live files, then that no TX_WRITE in the
#	   log has an all-zero payload (zdb).
#	4. Export and import to replay the log; every range must hold the
#	   data written.
#	5. On a new pool, not frozen (in a frozen pool each sync write waits
#	   for its txg, so it can't return while the first writer is held),
#	   repeat with each thread punching a hole over its range as soon as
#	   its write returns.  Every range must read as zeros, in the live
#	   files and after export and import.
#
# On FreeBSD, the VFS range lock that vn_io_fault takes for a write covers
# the whole file until it first sees a conflicting request, so the writers
# of a new file wait for the held one there.  The test turns vn_io_fault
# off while it runs, so the writes reach ZFS together as they do on Linux.
#

verify_runnable "global"

NFILES=8
NTHREADS=8
LEN=4096
BLKSZ=131072
DELAY_MS=250

typeset failures=""
typeset saved_io_fault=""

function cleanup_fs
{
	restore_tunable DBUF_DIRTY_NEW_BLOCK_DELAY_MS
	restore_tunable DBGMSG_ENABLE
	if [[ -n "$saved_io_fault" ]]; then
		log_must sysctl debug.vn_io_fault_enable=$saved_io_fault
	fi
	cleanup
}

function fail_later
{
	log_note "FAILED: $*"
	failures="$failures; $*"
}

#
# Delayed dbuf_dirty() calls for new blocks in this $TESTPOOL so far.  The
# pool's guid tells its messages from those of earlier pools of the same name,
# some of which may have been dropped from the debug log since.
#
function new_block_delays
{
	typeset guid=$(zpool get -Hpo value guid $TESTPOOL)
	kstat dbgmsg | grep -c \
	    "dbuf_dirty: delaying [0-9]* ms: spa $TESTPOOL guid $guid "
}

#
# Check the files in $2 with concurrent_sync_write $1 (-v or -z), saving its
# output in $4; on a mismatch note "$3: N of M ranges differ" as a failure.
#
function check_ranges
{
	typeset vmode=$1
	typeset dir=$2
	typeset what=$3
	typeset out=$4

	concurrent_sync_write $vmode $dir $NFILES $NTHREADS $LEN $BLKSZ >$out
	typeset rc=$?
	head -20 $out
	(( rc == 0 )) || fail_later "$what: $(tail -1 $out)"
}

#
# Create the pool and a directory $1 in it, then freeze the pool if $2 is
# "freeze".
#
function create_pool
{
	typeset name=$1
	typeset freeze=$2

	log_must zpool create $TESTPOOL $VDEV log mirror $LDEV
	log_must zfs create -o compression=off -o recordsize=$BLKSZ \
	    -o logbias=latency $TESTPOOL/$TESTFS
	log_must mkdir -p $TESTDIR
	log_must mkdir /$TESTPOOL/$TESTFS/$name
	if [[ $freeze == "freeze" ]]; then
		# Make sure the dataset has a ZIL header before freezing.
		log_must dd if=/dev/zero of=/$TESTPOOL/$TESTFS/sync \
		    conv=fdatasync,fsync bs=1 count=1
		log_must zpool freeze $TESTPOOL
	fi
}

#
# Run concurrent_sync_write $1 (-w or -p) into $2 with the delay set, and
# check that the first writer of every file was held.
#
function write_held
{
	typeset wmode=$1
	typeset name=$2

	log_must set_tunable32 DBUF_DIRTY_NEW_BLOCK_DELAY_MS $DELAY_MS
	log_must concurrent_sync_write $wmode /$TESTPOOL/$TESTFS/$name \
	    $NFILES $NTHREADS $LEN $BLKSZ
	log_must set_tunable32 DBUF_DIRTY_NEW_BLOCK_DELAY_MS 0
	typeset delays=$(new_block_delays)
	log_note "$name: $delays new blocks were held in dbuf_dirty()"
	# Without this the race wasn't set up and nothing below is tested.
	(( delays >= NFILES )) || log_fail \
	    "$name: only $delays of $NFILES first writers were held"
}

log_assert "Concurrent sync writes into a new block are logged and" \
    "replayed with their data, and a hole punched over them frees them."
log_onexit cleanup_fs

log_must save_tunable DBUF_DIRTY_NEW_BLOCK_DELAY_MS
log_must save_tunable DBGMSG_ENABLE
log_must set_tunable32 DBGMSG_ENABLE 1
if is_freebsd; then
	saved_io_fault=$(sysctl -n debug.vn_io_fault_enable)
	log_must sysctl debug.vn_io_fault_enable=0
fi
log_must setup

typeset ranges=$((NFILES * NTHREADS))
typeset dir=/$TESTPOOL/$TESTFS/write
typeset zdbout=$TESTDIR/zdb.write

create_pool write freeze
write_held -w write
check_ranges -v $dir "write, live files" $TESTDIR/live.write
log_must zfs unmount $TESTPOOL/$TESTFS
log_must eval "zdb -ivvvv $TESTPOOL/$TESTFS >$zdbout"
typeset writes=$(grep -c "TX_WRITE" $zdbout)
log_note "write: $writes TX_WRITE records in the log"
(( writes >= ranges )) || \
    log_fail "write: $writes TX_WRITE records, expected $ranges"
# Each record's payload starts with "file=", never with zeros.
typeset zero=$(awk '/TX_WRITE/ {getline; getline;
    if ($1 == "0" && $2 == "0" && $3 == "0") n++}
    END {print n + 0}' $zdbout)
log_note "write: $zero TX_WRITE records have zero payloads"
(( zero == 0 )) || \
    fail_later "write: $zero TX_WRITE records were logged as zeros"
log_must zpool export $TESTPOOL
log_must zpool import -f -d $VDIR $TESTPOOL
check_ranges -v $dir "write, after replay" $TESTDIR/replay.write
log_must zpool destroy $TESTPOOL

dir=/$TESTPOOL/$TESTFS/punch
create_pool punch
write_held -p punch
check_ranges -z $dir "punch, live files" $TESTDIR/live.punch
log_must zpool export $TESTPOOL
log_must zpool import -d $VDIR $TESTPOOL
check_ranges -z $dir "punch, after import" $TESTDIR/import.punch
log_must zpool destroy $TESTPOOL

[[ -z "$failures" ]] || log_fail "${failures#; }"

log_pass "Concurrent sync writes into a new block are logged and" \
    "replayed with their data, and a hole punched over them frees them."
