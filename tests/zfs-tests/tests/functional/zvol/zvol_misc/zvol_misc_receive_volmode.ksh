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
# https://www.illumos.org/license/CDDL.
#

#
# Copyright (c) 2026 by Will Rouesnel. All rights reserved.
#

. $STF_SUITE/include/libtest.shlib

#
# DESCRIPTION:
# "zfs receive" into a volume must not hang when the volmode of the volume
# is changed meanwhile, and the devices of what was received are there
# afterwards.
#
# The receive suspends the volume and creates the devices.  Both that and
# the change of volmode are tasks of the pool's only zvol thread, and the
# latter waits until the volume is no longer suspended.
#
# STRATEGY:
# 1. Receive into a volume in one loop, and change its volmode in another.
# 2. Verify that neither hangs.
# 3. Verify that the volume and its snapshot have a device and the right
#    content after a receive, and after a recursive one.
# 4. Verify that the volume can still be used after a receive that fails.
#

verify_runnable "global"

typeset SRC=$TESTPOOL/recv_src
typeset DST=$TESTPOOL/recv_dst
typeset DEV=$ZVOL_DEVDIR/$DST
typeset TMP=$TEST_BASE_DIR/recv_volmode
typeset -i DURATION=20
typeset pids=

function cleanup
{
	rm -f $TMP.run
	wait
	for ds in $SRC $DST; do
		datasetexists $ds && destroy_dataset $ds -R
	done
	rm -f $TMP.*
}

function receive_volume
{
	zfs receive -F $DST/a <$TMP.inc && zfs rollback -r $DST/a@one
}

function change_volmode
{
	zfs set volmode=dev $DST/a && zfs set volmode=full $DST/a
}

function repeat # name command
{
	typeset -i n=0

	while [[ -e $TMP.run ]]; do
		$2 >/dev/null 2>&1 && ((n += 1))
		echo $n >$TMP.$1
	done
}

function check_device # volume or snapshot below $DST, data
{
	block_device_wait $DEV/$1
	log_must eval "dd if=$DEV/$1 bs=1M count=4 | cmp - $TMP.$2"
}

log_onexit cleanup

log_assert "Receiving into a volume doesn't hang while its volmode changes"

log_must zfs create $SRC
log_must zfs create $DST
for vol in a b; do
	log_must zfs create -V 16M -o volmode=dev $SRC/$vol
	block_device_wait $ZVOL_DEVDIR/$SRC/$vol
done
for data in one two; do
	log_must dd if=/dev/urandom of=$TMP.$data bs=1M count=4
	for vol in a b; do
		log_must dd if=$TMP.$data of=$ZVOL_DEVDIR/$SRC/$vol bs=1M \
		    conv=fsync,notrunc
	done
	log_must zfs snapshot -r $SRC@$data
done
log_must eval "zfs send $SRC/a@one >$TMP.full"
log_must eval "zfs send -i @one $SRC/a@two >$TMP.inc"
log_must eval "zfs send -R $SRC@two >$TMP.all"
log_must eval "zfs receive -o volmode=dev $DST/a <$TMP.full"

# 1. and 2. The two loops
log_must touch $TMP.run
repeat receive receive_volume &
pids="$pids $!"
repeat volmode change_volmode &
pids="$pids $!"
sleep $DURATION
log_must rm $TMP.run
typeset -i end=$((SECONDS + 60))
for pid in $pids; do
	while kill -0 $pid 2>/dev/null; do
		((SECONDS > end)) &&
		    log_fail "one of the loops hangs"
		sleep 1
	done
done
log_note "$(<$TMP.receive) receives, $(<$TMP.volmode) changes of volmode"
log_must test $(<$TMP.receive) -gt 0
log_must test $(<$TMP.volmode) -gt 0

# 3. The devices, also of the snapshots
log_must zfs set volmode=dev $DST/a
log_must zfs set snapdev=visible $DST
log_must eval "zfs receive -F $DST/a <$TMP.inc"
check_device a two
check_device a@one one
check_device a@two two

log_must eval "zfs receive -F -o snapdev=visible $DST/all <$TMP.all"
for vol in a b; do
	check_device all/$vol two
	check_device all/$vol@one one
	check_device all/$vol@two two
done

# 4. A receive that fails, with the volume open
log_must zfs rollback -r $DST/a@one
log_must truncate -s 1M $TMP.inc
exec 9<$DEV/a
log_mustnot eval "zfs receive -F $DST/a <$TMP.inc"
exec 9<&-
log_mustnot datasetexists $DST/a@two
check_device a one
log_must dd if=$TMP.two of=$DEV/a bs=1M conv=fsync,notrunc
check_device a two

log_pass "Receiving into a volume doesn't hang while its volmode changes"
