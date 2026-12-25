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
#	work when the old device is open, and when it is being opened.
#
# STRATEGY:
#	1. Open a volume with volmode=dev, and rename it.
#	2. Check that the open file fails, that the new device has the data,
#	   and that nothing holds the volume afterwards: it can be destroyed.
#	3. Rename another volume back and forth while two processes open and
#	   close it under both names.  Check that each rename finishes, and
#	   that the volume still works.
#

verify_runnable "global"

typeset VOL=$TESTPOOL/rename_dev
typeset NEW=$TESTPOOL/rename_dev_new
typeset DATA=$TEST_BASE_DIR/rename_dev.data
typeset STOP=$TEST_BASE_DIR/rename_dev.stop

function cleanup
{
	touch $STOP
	wait
	for vol in $VOL $NEW; do
		datasetexists $vol && destroy_dataset $vol
	done
	rm -f $DATA $STOP
}

function rename_volume # from to
{
	typeset -i i
	typeset pid

	zfs rename $1 $2 &
	pid=$!
	for ((i = 0; i < 600; i++)); do
		kill -0 $pid 2>/dev/null || break
		sleep 0.1
	done
	kill -0 $pid 2>/dev/null && log_fail "zfs rename $1 $2 hangs"
	wait $pid || log_fail "zfs rename $1 $2 failed"
}

log_onexit cleanup

log_assert "A volume with volmode=dev can be renamed while it is in use"

log_must dd if=/dev/urandom of=$DATA bs=1M count=4
log_must rm -f $STOP

log_must zfs create -V 16M -o volmode=dev $VOL
block_device_wait $ZVOL_DEVDIR/$VOL
log_must dd if=$DATA of=$ZVOL_DEVDIR/$VOL bs=1M

exec 9<$ZVOL_DEVDIR/$VOL
rename_volume $VOL $NEW
block_device_wait $ZVOL_DEVDIR/$NEW
log_mustnot eval "dd bs=1M count=1 <&9 >/dev/null"
exec 9<&-
log_mustnot test -e $ZVOL_DEVDIR/$VOL
log_must eval "dd if=$ZVOL_DEVDIR/$NEW bs=1M count=4 | cmp - $DATA"
log_must zfs destroy $NEW

log_must zfs create -V 16M -o volmode=dev $VOL
block_device_wait $ZVOL_DEVDIR/$VOL
log_must dd if=$DATA of=$ZVOL_DEVDIR/$VOL bs=1M
for i in 1 2; do
	while [[ ! -e $STOP ]]; do
		true <$ZVOL_DEVDIR/$VOL
		true <$ZVOL_DEVDIR/$NEW
	done 2>/dev/null &
done
typeset -i end=$((SECONDS + 30)) count=0
while ((SECONDS < end)); do
	rename_volume $VOL $NEW
	rename_volume $NEW $VOL
	((count += 2))
done
log_note "$count renames"
log_must touch $STOP
wait

block_device_wait $ZVOL_DEVDIR/$VOL
log_must eval "dd if=$ZVOL_DEVDIR/$VOL bs=1M count=4 | cmp - $DATA"
log_must zfs destroy $VOL

log_pass "A volume with volmode=dev can be renamed while it is in use"
