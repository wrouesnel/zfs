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
#	A file's log records must be replayed in the order they were made
#	when another thread changes the file during its first synchronous
#	(O_SYNC) open.
#
#	A file's records go to its own asynchronous list, or to the
#	synchronous list while it has a synchronous open.  Its first
#	synchronous open raises the count and moves the pending records to
#	the synchronous list, and fsync(2) moves whatever is still on the
#	asynchronous list behind the synchronous records.  A record made
#	during the open can end up ahead of older records:
#	A. it reads the raised count, and goes on the synchronous list,
#	   before the open moves the older records there; or
#	B. it reads the old count of zero, the open moves the pending
#	   records, and then the record goes on the asynchronous list,
#	   behind the synchronous records that follow.
#	Replay then applies an older truncate after a newer, fsynced write.
#
# STRATEGY:
#	1. Create a pool with a slog, two files with data, and freeze the
#	   pool.
#	2. Case A: truncate the first file to zero and back to its size,
#	   then open it O_SYNC with the open held between raising the count
#	   and moving the records (zil_async_to_sync_delay_ms), and write
#	   its first 4K meanwhile.
#	3. Case B: truncate the second file with its record held before
#	   it is assigned (zil_itx_assign_delay_ms), open it O_SYNC
#	   meanwhile, then write it.
#	4. fsync(2) both files, copy the devices as a crash would leave
#	   them, and replay the log from the copies.
#	5. Each file must hold the data written after its truncate.
#
#	On FreeBSD the vnode lock keeps case B's truncate and open apart,
#	so only case A races there.
#

verify_runnable "global"

function cleanup_fs
{
	set_tunable32 ZIL_ASYNC_TO_SYNC_DELAY_MS 0
	set_tunable32 ZIL_ITX_ASSIGN_DELAY_MS 0
	[[ -d $TESTDIR ]] && touch $TESTDIR/stop.a $TESTDIR/stop.b
	wait
	cleanup
}

# Open $1 read-only with O_SYNC, create $2 once open(2) has returned, and
# keep it open until $3 exists.
function sync_open # file opened stop
{
	python3 -c '
import os, sys, time
fd = os.open(sys.argv[1], os.O_RDONLY | os.O_SYNC)
open(sys.argv[2], "w").close()
while not os.path.exists(sys.argv[3]):
	time.sleep(0.05)
os.close(fd)
' "$@"
}

# Wait for the one-shot delay tunable $1 to fire, which resets it to zero.
function wait_fired # tunable
{
	typeset -i i
	for ((i = 0; i < 200; i++)); do
		[[ $(get_tunable $1) == 0 ]] && return 0
		sleep 0.05
	done
	return 1
}

# Wait up to $2 seconds for file $1 to exist.
function wait_file # file secs
{
	typeset -i i
	for ((i = 0; i < $2 * 20; i++)); do
		[[ -e $1 ]] && return 0
		sleep 0.05
	done
	return 1
}

log_assert "Records made during a first O_SYNC open replay in order."
log_onexit cleanup_fs
log_must setup

typeset fa=/$TESTPOOL/$TESTFS/a
typeset fb=/$TESTPOOL/$TESTFS/b
typeset -i DELAY_MS=4000
typeset pid opid

log_must zpool create $TESTPOOL $VDEV log mirror $LDEV
log_must zfs create -o compression=off $TESTPOOL/$TESTFS
log_must mkdir -p $TESTDIR
log_must rm -f $TESTDIR/opened.* $TESTDIR/stop.*
log_must dd if=/dev/urandom of=$TESTDIR/new bs=4k count=1
log_must dd if=/dev/urandom of=$fa bs=64k count=1
log_must dd if=/dev/urandom of=$fb bs=64k count=1

# Make sure the dataset has a ZIL header before freezing.
log_must dd if=/dev/zero of=/$TESTPOOL/$TESTFS/sync \
    conv=fdatasync,fsync bs=1 count=1
log_must sync_pool $TESTPOOL
log_must zpool freeze $TESTPOOL

#
# 2. Case A: the truncate is pending on the asynchronous list.  The open
#    raises the count and then waits before it moves the truncate, and
#    the write meanwhile reads the raised count.
#    The file is opened for writing first, and written with write(2):
#    on FreeBSD an open for writing, or cat(1)'s copy_file_range(2),
#    would wait for the vnode lock, which the O_SYNC open holds shared.
#
log_must truncate -s 0 $fa
log_must truncate -s 64k $fa
exec 5<>$fa
log_must set_tunable32 ZIL_ASYNC_TO_SYNC_DELAY_MS $DELAY_MS
sync_open $fa $TESTDIR/opened.a $TESTDIR/stop.a &
opid=$!
log_must wait_fired ZIL_ASYNC_TO_SYNC_DELAY_MS
[[ -e $TESTDIR/opened.a ]] && \
    log_fail "case A: the O_SYNC open did not wait to move the records"
dd if=$TESTDIR/new bs=4k count=1 conv=notrunc >&5 2>/dev/null || \
    log_fail "case A: the write failed"
exec 5>&-
log_must wait_file $TESTDIR/opened.a 30
log_must touch $TESTDIR/stop.a
log_must wait $opid
log_must dd if=/dev/null of=$fa conv=notrunc,fsync

#
# 3. Case B: the truncate reads a count of zero and waits before its
#    record is assigned.  The open meanwhile raises the count and moves
#    nothing, then the truncate's record is assigned, and the write
#    follows on the synchronous list.
#
log_must set_tunable32 ZIL_ITX_ASSIGN_DELAY_MS $DELAY_MS
truncate -s 0 $fb &
pid=$!
log_must wait_fired ZIL_ITX_ASSIGN_DELAY_MS
kill -0 $pid || log_fail "case B: the truncate did not wait to be logged"
sync_open $fb $TESTDIR/opened.b $TESTDIR/stop.b &
opid=$!
log_must wait_file $TESTDIR/opened.b 30
if kill -0 $pid 2>/dev/null; then
	log_note "case B: the O_SYNC open ran while the truncate was logged"
else
	log_note "case B: the O_SYNC open waited for the truncate"
fi
log_must wait $pid
log_must dd if=$TESTDIR/new of=$fb bs=4k count=1 conv=notrunc
log_must dd if=/dev/null of=$fb conv=notrunc,fsync
log_must touch $TESTDIR/stop.b
log_must wait $opid

#
# 4. The log as fsync(2) left it, then replay it from copies of the
#    devices.
#
zdb -ivv $TESTPOOL/$TESTFS 2>&1 | grep -E "TX_(WRITE|TRUNCATE|SETATTR)"
for dev in $VDEV $LDEV; do
	log_must cp $dev $VDIR2/
done
log_must zpool export $TESTPOOL
log_must zpool import -f -d $VDIR2 $TESTPOOL

#
# 5. The first file holds the 4K written over its first 4K of zeros, the
#    second only the 4K written after its truncate.
#
log_must cp $TESTDIR/new $TESTDIR/expect.a
log_must truncate -s 64k $TESTDIR/expect.a
log_must cp $TESTDIR/new $TESTDIR/expect.b
typeset -i bad=0
for f in a b; do
	typeset -i size=$(stat_size /$TESTPOOL/$TESTFS/$f)
	if ! cmp -s /$TESTPOOL/$TESTFS/$f $TESTDIR/expect.$f; then
		log_note "$f: the fsynced write is not there after replay" \
		    "($size bytes)"
		((bad++))
	else
		log_note "$f: the fsynced write survived replay"
	fi
done
((bad == 0)) || log_fail "replay undid $bad fsynced writes"

log_pass "Records made during a first O_SYNC open replay in order."
