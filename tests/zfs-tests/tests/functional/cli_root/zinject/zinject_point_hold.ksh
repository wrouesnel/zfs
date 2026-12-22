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
# DESCRIPTION:
#	'zinject -n POINT -A pause' at a ZINJECT_POINT_HOLD() point holds
#	each matching I/O, without blocking the thread that reached it,
#	until the handler is cleared; the I/O then completes normally.
#	zio:vdev_io_start is such a point, and -d, -T and -Q pick the I/O
#	by vdev, type and priority.
#
# STRATEGY:
#	1. Create a pool on a file, write a file, and export and import the
#	   pool so that nothing of the file is cached.  Disable prefetch.
#	2. Hold sync reads to the vdev, read a block of the file, and check
#	   that the read is held, and that the listing shows the filter.
#	3. Clear the handler, and check that the read completes and the
#	   file is intact.
#	4. Hold only async reads, and check that a demand read is not held.
#	5. Hold a read while zpool add, which holds the pool namespace lock,
#	   waits for it, with a handler bound to the pool before the hold,
#	   and check that 'zinject -c all' returns and the add and the read
#	   complete.
#	6. Check that -d, -T and -Q are rejected with -n other than with
#	   '-A pause', that -Q requires -n, and that a bad priority is
#	   rejected.
#

. $STF_SUITE/include/libtest.shlib

verify_runnable "global"
verify_inject_points

typeset VDEV=$TEST_BASE_DIR/zinject_point_hold.dat
typeset VDEV2=$TEST_BASE_DIR/zinject_point_hold2.dat
typeset addpid=""
typeset POOL=zinject_point_hold
typeset POINT=zio:vdev_io_start
typeset pid=""

function cleanup
{
	zinject -c all
	[[ -n "$pid" ]] && wait $pid
	[[ -n "$addpid" ]] && wait $addpid
	restore_tunable PREFETCH_DISABLE
	poolexists $POOL || zpool import -d $TEST_BASE_DIR $POOL
	destroy_pool $POOL
	rm -f $VDEV $VDEV2
}

function cold_import
{
	log_must zpool export $POOL
	log_must zpool import -d $TEST_BASE_DIR $POOL
}

log_onexit cleanup

log_assert "zinject -n -A pause holds I/O at a hold point"

log_must save_tunable PREFETCH_DISABLE
log_must set_tunable32 PREFETCH_DISABLE 1

log_must truncate -s $MINVDEVSIZE $VDEV
log_must zpool create -O compression=off $POOL $VDEV
log_must file_write -b 131072 -c 64 -o create -d R -f /$POOL/file
typeset sum=$(xxh128digest /$POOL/file)
log_must test -n "$sum"
cold_import

#
# A demand read of the cold file needs sync reads from the vdev, so it is
# held there.  The thread that issued the I/O is not blocked: the reader
# waits for the I/O, as it would for a slow disk.
#
typeset id=$(zinject -q -n $POINT -A pause -d $VDEV -T read -Q sync_read \
    $POOL)
log_must test -n "$id"
log_must test "$(inject_point_field $id ACTION)" = "pause"
[[ "$(inject_point_field $id FILTER)" == "read,sync_read,vdev="* ]] ||
    log_fail "filter not listed: $(inject_point_field $id FILTER)"

dd if=/$POOL/file of=/dev/null bs=128k count=1 skip=8 2>/dev/null &
pid=$!
wait_inject_point $id 1 60 || log_fail "no read reached $POINT"
log_must sleep 3
kill -0 $pid 2>/dev/null || log_fail "the read was not held"

log_must zinject -c $id
wait $pid || log_fail "the held read failed"
pid=""
log_must test "$(xxh128digest /$POOL/file)" = "$sum"
log_must check_pool_status $POOL "errors" "No known data errors"

#
# A handler for async reads leaves a demand read alone.
#
cold_import
id=$(zinject -q -n $POINT -A pause -T read -Q async_read $POOL)
log_must test -n "$id"
log_must timeout 60 dd if=/$POOL/file of=/dev/null bs=128k count=1 skip=16
log_must zinject -c $id

#
# Clearing handlers doesn't wait for a thread that holds the pool namespace
# lock.  zpool add holds it while it waits for the held read, and the delay
# handler, which is bound to the pool, comes before the hold, so
# 'zinject -c all' clears it first.
#
cold_import
typeset bound=$(zinject -q -d $VDEV -T write -D 1:1 $POOL)
log_must test -n "$bound"
id=$(zinject -q -n $POINT -A pause -d $VDEV -T read $POOL)
log_must test -n "$id"
dd if=/$POOL/file of=/dev/null bs=128k count=1 skip=32 2>/dev/null &
pid=$!
wait_inject_point $id 1 60 || log_fail "no read reached $POINT"
log_must truncate -s $MINVDEVSIZE $VDEV2
zpool add -f $POOL $VDEV2 &
addpid=$!
log_must sleep 3
kill -0 $addpid || log_fail "zpool add did not wait for the held read"
zinject -c all &
typeset clrpid=$!
typeset -i i=0
while kill -0 $clrpid 2>/dev/null && ((i++ < 60)); do
	sleep 1
done
if kill -0 $clrpid 2>/dev/null; then
	zinject -c $id
	wait $clrpid
	log_fail "'zinject -c all' waited for the thread the hold blocked"
fi
wait $clrpid || log_fail "'zinject -c all' failed"
wait $addpid || log_fail "zpool add failed"
addpid=""
wait $pid || log_fail "the held read failed"
pid=""
log_must test "$(xxh128digest /$POOL/file)" = "$sum"

log_mustnot zinject -n $POINT -d $VDEV -e io $POOL
log_mustnot zinject -n $POINT -T read -D 10 $POOL
log_mustnot zinject -n $POINT -Q sync_read $POOL
log_mustnot zinject -d $VDEV -Q sync_read $POOL
log_mustnot zinject -n $POINT -A pause -Q bogus $POOL
[[ "$(zinject)" == "No handlers registered."* ]] ||
    log_fail "a rejected handler was registered"

log_pass "zinject -n -A pause holds I/O at a hold point"
