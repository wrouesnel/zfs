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
#	'zinject -A pause' handlers hold each side of the race at a ZIL
#	injection point, which logs the file it was reached on in dbgmsg.
#	1. Create a pool with a slog, two files with data, and freeze the
#	   pool.
#	2. Case A: truncate the first file to zero and back to its size,
#	   then open it O_SYNC.  Hold the open at zil:async_to_sync, after
#	   it has raised the count and before it moves the records, write
#	   the file's first 4K meanwhile, then let the open go on.
#	3. Case B: truncate the second file, holding it at zil:itx_assign
#	   after it has read the count and before its record (TX_TRUNCATE,
#	   or TX_SETATTR on FreeBSD) is assigned,
#	   open the file O_SYNC meanwhile, then let the truncate go on and
#	   write the file.
#	4. fsync(2) both files, copy the devices as a crash would leave
#	   them, and replay the log from the copies.
#	5. Each file must hold the data written after its truncate.
#
#	Where the first O_SYNC open does not move the records through
#	zil_async_to_sync(), case A has nothing to hold, and runs its steps
#	in order.  On FreeBSD the vnode lock keeps case B's truncate and
#	open apart, so only case A races there.
#

verify_runnable "global"
verify_inject_points

typeset -i PAUSE_MS=60000
typeset ids=""
typeset hid=""
typeset orig_dbgmsg=""

function cleanup_fs
{
	typeset id

	for id in $ids; do
		[[ -n "$(inject_point_field $id POINT)" ]] && zinject -c $id
	done
	[[ -d $TESTDIR ]] && touch $TESTDIR/stop.a $TESTDIR/stop.b
	wait
	[[ -n "$orig_dbgmsg" ]] && set_tunable32 DBGMSG_ENABLE $orig_dbgmsg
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

# Pause each thread that reaches injection point $1 in the pool, for at
# most PAUSE_MS, so that a stuck test can't hold the pool forever.  The
# handler's ID is left in hid.
function hold_at # point
{
	hid=$(zinject -q -n $1 -A pause -D $PAUSE_MS $TESTPOOL)
	[[ $hid == +([0-9]) ]] || log_fail "zinject -n $1 failed: $hid"
	ids="$ids $hid"
}

# One thread, and only one, is held by handler hid at point $1, working
# on object $2 (and log record type $3), as dbgmsg logs it.
function check_held # point object [txtype]
{
	typeset want="zinject: handler $hid paused at $1"
	want="$want on objset $osid object $2${3:+ txtype $3}"

	[[ $(inject_point_field $hid MATCH) == 1 ]] || \
	    log_fail "$1 was reached $(inject_point_field $hid MATCH) times"
	kstat dbgmsg | grep -q -- "$want\$" || \
	    log_fail "dbgmsg has no '$want'"
	log_note "held: $want"
}

# Clear handler hid, which lets the thread it holds go on.  The hold must
# not have run out first: a pause that ends that way counts as a further
# injection.
function release
{
	typeset -i m=$(inject_point_field $hid MATCH)
	typeset -i n=$(inject_point_field $hid INJECT)

	log_must zinject -c $hid
	((n == m)) || log_fail "a pause by handler $hid ran out"
	hid=""
}

log_assert "Records made during a first O_SYNC open replay in order."
log_onexit cleanup_fs
log_must setup

typeset fa=/$TESTPOOL/$TESTFS/a
typeset fb=/$TESTPOOL/$TESTFS/b
typeset -i i held
typeset -i trunc_txtype

#
# The truncate's log record: TX_TRUNCATE on Linux.  FreeBSD's setattr
# frees the range without logging it, and logs the new size in its
# TX_SETATTR record.
#
if is_freebsd; then
	trunc_txtype=11		# TX_SETATTR
else
	trunc_txtype=10		# TX_TRUNCATE
fi
typeset pid opid osid obja objb

orig_dbgmsg=$(get_tunable DBGMSG_ENABLE)
log_must set_tunable32 DBGMSG_ENABLE 1

log_must zpool create $TESTPOOL $VDEV log mirror $LDEV
log_must zfs create -o compression=off $TESTPOOL/$TESTFS
osid=$(get_prop objsetid $TESTPOOL/$TESTFS)
log_must mkdir -p $TESTDIR
log_must rm -f $TESTDIR/opened.* $TESTDIR/stop.*
log_must dd if=/dev/urandom of=$TESTDIR/new bs=4k count=1
log_must dd if=/dev/urandom of=$fa bs=64k count=1
log_must dd if=/dev/urandom of=$fb bs=64k count=1
# Before any hold: on FreeBSD stat(1) waits for a held thread's vnode lock.
obja=$(get_objnum $fa)
objb=$(get_objnum $fb)

# Make sure the dataset has a ZIL header before freezing.
log_must dd if=/dev/zero of=/$TESTPOOL/$TESTFS/sync \
    conv=fdatasync,fsync bs=1 count=1
log_must sync_pool $TESTPOOL
log_must zpool freeze $TESTPOOL

#
# 2. Case A: the truncate is pending on the asynchronous list.  The open
#    raises the count and is held before it moves the truncate, and the
#    write meanwhile reads the raised count.
#    The file is opened for writing first, and written with write(2):
#    on FreeBSD an open for writing, or cat(1)'s copy_file_range(2),
#    would wait for the vnode lock, which the O_SYNC open holds shared.
#    Nothing else in the pool moves records while the open is held.
#
log_must truncate -s 0 $fa
log_must truncate -s 64k $fa
exec 5<>$fa
hold_at zil:async_to_sync
sync_open $fa $TESTDIR/opened.a $TESTDIR/stop.a &
opid=$!
held=0
for ((i = 0; i < 60; i++)); do
	if wait_inject_point $hid 1 1; then
		held=1
		break
	fi
	[[ -e $TESTDIR/opened.a ]] && break
done
if ((held)); then
	check_held zil:async_to_sync $obja
	[[ -e $TESTDIR/opened.a ]] && \
	    log_fail "case A: the O_SYNC open returned while held"
	dd if=$TESTDIR/new bs=4k count=1 conv=notrunc >&5 2>/dev/null || \
	    log_fail "case A: the write failed"
	release
else
	[[ -e $TESTDIR/opened.a ]] || \
	    log_fail "case A: the O_SYNC open neither returned nor was held"
	log_note "case A: the O_SYNC open did not reach zil:async_to_sync"
	release
	dd if=$TESTDIR/new bs=4k count=1 conv=notrunc >&5 2>/dev/null || \
	    log_fail "case A: the write failed"
fi
exec 5>&-
log_must wait_file $TESTDIR/opened.a 30
log_must touch $TESTDIR/stop.a
log_must wait $opid
log_must dd if=/dev/null of=$fa conv=notrunc,fsync

#
# 3. Case B: the truncate reads a count of zero and is held before its
#    record is assigned.  The open meanwhile raises the count and moves
#    nothing, then the truncate's record is assigned, and the write
#    follows on the synchronous list.
#    The held truncate holds its transaction group open; the open logs
#    nothing, so no other thread is held meanwhile.
#
hold_at zil:itx_assign
truncate -s 0 $fb &
pid=$!
wait_inject_point $hid 1 30 || \
    log_fail "case B: the truncate was not held before it was logged"
check_held zil:itx_assign $objb $trunc_txtype
if is_freebsd; then
	#
	# The truncate holds the vnode lock, which the open would wait for,
	# so the open follows the truncate.
	#
	log_note "case B: the O_SYNC open would wait for the truncate"
	release
	sync_open $fb $TESTDIR/opened.b $TESTDIR/stop.b &
	opid=$!
else
	sync_open $fb $TESTDIR/opened.b $TESTDIR/stop.b &
	opid=$!
	log_must wait_file $TESTDIR/opened.b 30
	log_note "case B: the O_SYNC open returned while the truncate was held"
	check_held zil:itx_assign $objb $trunc_txtype
	release
fi
log_must wait $pid
log_must wait_file $TESTDIR/opened.b 30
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
