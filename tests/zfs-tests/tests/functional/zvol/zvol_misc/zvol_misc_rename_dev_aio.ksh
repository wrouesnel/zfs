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
#	Renaming a volume with volmode=dev closes it, even if a process has
#	it open.  Asynchronous I/O that was started before must be done with
#	the volume by then.
#
# STRATEGY:
#	1. Create a volume with volmode=dev and primarycache=none, so that
#	   reads take a while.  Use a pool on a file: on the test disks, I/O
#	   was much less often still queued when the volume was closed.
#	2. Keep asynchronous reads outstanding on its device, which fail when
#	   the volume is renamed.  Then open the new device, and go on.
#	3. Rename the volume back and forth meanwhile.  Whether a read is
#	   still queued when a rename closes the volume is up to chance, so
#	   do this for a while.
#	4. Do the same with writes.
#	5. Check that no wrong data was read, and that the volume can be
#	   destroyed.
#

verify_runnable "global"

typeset POOL=rename_dev_aio_pool
typeset VDEV=$TEST_BASE_DIR/rename_dev_aio.vdev
typeset VOL=$POOL/vol
typeset NEW=$POOL/new
typeset OUT=$TEST_BASE_DIR/rename_dev_aio.out
typeset hung=

function cleanup
{
	# If something hangs, so would everything below.
	[[ -n $hung ]] && return
	wait
	poolexists $POOL && destroy_pool $POOL
	rm -f $OUT $VDEV
}

#
# A process that hangs can't be killed.  It must not have the output of the
# test open, or the test runner would wait for it.
#
function check_exit # pid what
{
	typeset -i i

	for ((i = 0; i < 6000; i++)); do
		kill -0 $1 2>/dev/null || return
		sleep 0.01
	done
	hung=yes
	log_fail "$2 hangs"
}

function rename_volume # from to
{
	typeset -i i

	zfs rename $1 $2 >/dev/null 2>&1 &
	check_exit $! "zfs rename $1 $2"
	# "zfs rename" doesn't wait for the device.
	for ((i = 0; i < 6000; i++)); do
		[[ -c $ZVOL_DEVDIR/$2 ]] && return
		sleep 0.01
	done
	hung=yes
	log_fail "$ZVOL_DEVDIR/$2 doesn't appear"
}

function rename_during # read|write seconds
{
	typeset -i pid n=0

	aio_reopen $1 $2 $ZVOL_DEVDIR/$VOL $ZVOL_DEVDIR/$NEW >$OUT 2>&1 &
	pid=$!
	while kill -0 $pid 2>/dev/null; do
		((n > 10000)) && break
		rename_volume $VOL $NEW
		sleep 0.2
		rename_volume $NEW $VOL
		sleep 0.2
		((n += 2))
	done
	check_exit $pid "aio_reopen"
	wait $pid || log_fail "aio_reopen failed: $(<$OUT)"
	log_note "$n renames, $(<$OUT)"
	# It must have been interrupted, or nothing was tested.
	grep -q "opened 1 times" $OUT && log_fail "no rename closed the device"
}

log_onexit cleanup

log_assert "A volume with volmode=dev can be renamed during asynchronous I/O"

log_must truncate -s 1G $VDEV
log_must zpool create -f -O mountpoint=none $POOL $VDEV
log_must zfs create -V 64M -o volmode=dev -o primarycache=none $VOL
block_device_wait $ZVOL_DEVDIR/$VOL
log_must aio_reopen write 1 $ZVOL_DEVDIR/$VOL $ZVOL_DEVDIR/$NEW

rename_during read 90
rename_during write 15

log_must aio_reopen read 1 $ZVOL_DEVDIR/$VOL $ZVOL_DEVDIR/$NEW
log_must zfs destroy $VOL

log_pass "A volume with volmode=dev can be renamed during asynchronous I/O"
