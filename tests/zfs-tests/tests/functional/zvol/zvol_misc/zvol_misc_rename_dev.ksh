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
#	Renaming a volume with volmode=dev replaces its device.  This must
#	work when the old device is open, when it is being opened, and when
#	a receive into the volume is about to finish.
#
# STRATEGY:
#	1. Open a volume with volmode=dev, and rename it.
#	2. Check that a read and a write on the open file fail, that the new
#	   device has the data, and that nothing holds the volume afterwards:
#	   it can be destroyed.
#	3. Rename another volume back and forth while two processes open and
#	   close it under both names.  "zfs rename" doesn't wait for the
#	   device to be renamed, so a rename that got stuck only shows at the
#	   end: check that the device is there then, with the right data.
#	4. Receive into a volume that nothing has open, but hold back the end
#	   of the stream.  Slow down the disk and keep txgs going, so that
#	   what comes next is likely to be in one txg: send the end of the
#	   stream, and rename the parent of the volume.  The rename of the
#	   device then starts before the receive is done.  Check that the
#	   receive finishes, and that the device is there afterwards, with
#	   the right data.  Do this at least five times, and until a receive
#	   succeeded.
#

verify_runnable "global"

typeset VOL=$TESTPOOL/rename_dev
typeset NEW=$TESTPOOL/rename_dev_new
typeset PARENT=$TESTPOOL/rename_dev_parent
typeset NEWPARENT=$TESTPOOL/rename_dev_parent_new
typeset DATA=$TEST_BASE_DIR/rename_dev.data
typeset FULL=$TEST_BASE_DIR/rename_dev.full
typeset INCR=$TEST_BASE_DIR/rename_dev.incr
typeset STOP=$TEST_BASE_DIR/rename_dev.stop
typeset FINISH=$TEST_BASE_DIR/rename_dev.finish
typeset OUT=$TEST_BASE_DIR/rename_dev.out
typeset hung=

function cleanup
{
	zinject -c all >/dev/null
	touch $STOP $FINISH
	# If something hangs, so would everything below.
	[[ -n $hung ]] && return
	wait
	for ds in $VOL $NEW $PARENT $NEWPARENT; do
		datasetexists $ds && destroy_dataset $ds -r
	done
	rm -f $DATA $FULL $INCR $STOP $FINISH $OUT
}

function wait_for_exit # pid seconds
{
	typeset -i i

	for ((i = 0; i < $2 * 10; i++)); do
		kill -0 $1 2>/dev/null || return 0
		sleep 0.1
	done
	return 1
}

#
# A process that hangs can't be killed.  It must not have the output of the
# test open, or the test runner would wait for it.
#
function check_exit # pid what
{
	if ! wait_for_exit $1 60; then
		hung=yes
		log_fail "$2 hangs"
	fi
}

function rename_dataset # from to
{
	typeset pid

	zfs rename $1 $2 >$OUT 2>&1 &
	pid=$!
	check_exit $pid "zfs rename $1 $2"
	wait $pid || log_fail "zfs rename $1 $2 failed: $(<$OUT)"
}

function feed_stream # file
{
	typeset -i size=$(stat_size $1)

	# The last record, DRR_END, has 312 bytes.
	head -c $((size - 312)) $1
	while [[ ! -e $FINISH ]]; do
		sleep 0.1
	done
	tail -c 312 $1
}

log_onexit cleanup

log_assert "A volume with volmode=dev can be renamed while it is in use"

log_must dd if=/dev/urandom of=$DATA bs=1M count=4
log_must rm -f $STOP $FINISH

log_must zfs create -V 16M -o volmode=dev $VOL
block_device_wait $ZVOL_DEVDIR/$VOL
log_must dd if=$DATA of=$ZVOL_DEVDIR/$VOL bs=1M

exec 9<>$ZVOL_DEVDIR/$VOL
rename_dataset $VOL $NEW
block_device_wait $ZVOL_DEVDIR/$NEW
log_mustnot eval "dd bs=1M count=1 <&9 >/dev/null"
log_mustnot eval "dd if=/dev/zero bs=1M count=1 >&9"
exec 9<&-
log_mustnot test -e $ZVOL_DEVDIR/$VOL
log_must eval "dd if=$ZVOL_DEVDIR/$NEW bs=1M count=4 | cmp - $DATA"
log_must zfs destroy $NEW

log_must zfs create -V 16M -o volmode=dev $VOL
block_device_wait $ZVOL_DEVDIR/$VOL
log_must dd if=$DATA of=$ZVOL_DEVDIR/$VOL bs=1M
typeset openers=
for i in 1 2; do
	while [[ ! -e $STOP ]]; do
		true <$ZVOL_DEVDIR/$VOL
		true <$ZVOL_DEVDIR/$NEW
	done >/dev/null 2>&1 &
	openers="$openers $!"
done
typeset -i end=$((SECONDS + 30)) count=0
while ((SECONDS < end)); do
	rename_dataset $VOL $NEW
	rename_dataset $NEW $VOL
	((count += 2))
done
log_note "$count renames"
log_must touch $STOP
for pid in $openers; do
	check_exit $pid "opening the volume"
done

block_device_wait $ZVOL_DEVDIR/$VOL
log_must eval "dd if=$ZVOL_DEVDIR/$VOL bs=1M count=4 | cmp - $DATA"

log_must zfs snapshot $VOL@full
log_must zfs create -o mountpoint=none -o volmode=dev $PARENT
log_must eval "zfs send $VOL@full >$FULL"
log_must eval "zfs receive $PARENT/vol <$FULL"
log_must dd if=/dev/urandom of=$DATA bs=1M count=4
log_must dd if=$DATA of=$ZVOL_DEVDIR/$VOL bs=1M
log_must zfs snapshot $VOL@incr
log_must eval "zfs send -i @full $VOL@incr >$INCR"

typeset -i received=0 rounds=0 status
typeset recv sets
while ((rounds < 5 || (received == 0 && rounds < 15))); do
	((rounds += 1))
	log_must rm -f $STOP $FINISH
	feed_stream $INCR | zfs receive -F $PARENT/vol >/dev/null 2>&1 &
	recv=$!
	sleep 1

	log_must zinject -d ${DISKS%% *} -D 30:1 $TESTPOOL
	# One txg is syncing and one is waiting for that.  Only then does the
	# open one stay open for a while.
	sets=
	for j in 1 2 3; do
		while [[ ! -e $STOP ]]; do
			zfs set test:rename$j=$RANDOM $VOL
		done >/dev/null 2>&1 &
		sets="$sets $!"
	done
	sleep 2

	log_must touch $FINISH
	sleep 0.3
	rename_dataset $PARENT $NEWPARENT
	log_must touch $STOP
	check_exit $recv "zfs receive"
	wait $recv
	status=$?
	wait $sets
	log_must zinject -c all

	block_device_wait $ZVOL_DEVDIR/$NEWPARENT/vol
	log_mustnot test -e $ZVOL_DEVDIR/$PARENT/vol
	# The receive fails if the rename came first.
	if ((status == 0)); then
		((received++))
		log_must eval "dd if=$ZVOL_DEVDIR/$NEWPARENT/vol bs=1M count=4 |
		    cmp - $DATA"
	fi
	rename_dataset $NEWPARENT $PARENT
	block_device_wait $ZVOL_DEVDIR/$PARENT/vol
	log_must zfs rollback -r $PARENT/vol@full
done
log_note "$received of $rounds receives succeeded"
log_must test $received -gt 0
log_must zfs destroy -r $PARENT
log_must zfs destroy -r $VOL

log_pass "A volume with volmode=dev can be renamed while it is in use"
