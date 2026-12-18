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
. $STF_SUITE/include/blkdev.shlib

#
# DESCRIPTION:
# A single-disk pool whose disk is deleted suspends, rather than retrying
# its writes forever, when ZED isn't running.
#
# Why this test exists:
# When a write to a deleted disk fails, vdev_disk_io_done() sees the dead
# disk and sets vdev_remove_wanted, which skips the vdev probe.  From then
# on every I/O to the vdev fails with ENXIO, but vdev_allocatable() still
# offered it for allocation, so each failed write was reexecuted onto the
# same vdev, tens of thousands of times a second.  The REMOVED state that
# would stop it is set by an async task that runs only after the txg
# syncs, and the txg was waiting on those writes.  The pool stayed ONLINE
# and txg_sync never finished.  With ZED running, its probed removal sets
# vdev_cant_write and the pool suspends, so ZED is stopped here.
#
# Taking the disk offline (suspend_resume_single) doesn't reach this path:
# only a deleted disk is marked dead, which the removal check looks for.
#
# STRATEGY:
# 1. Stop ZED.
# 2. Create a pool on a scsi_debug disk and write a file to it.
# 3. Delete the disk and write another file.
# 4. The pool suspends within 30 seconds, with few write errors, and the
#    error count stops growing.
# 5. Bring the disk back, clear the pool, and check that it resumes,
#    syncs and kept both files.
#
# On a build without the fix, step 4 fails and the pool keeps retrying:
# cleanup leaves it imported, since clearing or destroying it would hang.
# The test machine needs a reboot after that.
#

verify_runnable "global"

DATAFILE=$(mktemp)
DATAFILE2=$(mktemp)
livelocked=0

function cleanup
{
	if ((livelocked)); then
		log_note "$TESTPOOL never suspended; leaving it imported, as" \
		    "clearing or destroying it would hang (reboot needed)"
	else
		poolexists $TESTPOOL && zpool clear $TESTPOOL
		if poolexists $TESTPOOL && \
		    [[ $(kstat_pool $TESTPOOL state) == "SUSPENDED" ]]; then
			log_note "$TESTPOOL is still suspended; leaving it" \
			    "imported, as destroying it would hang"
		else
			destroy_pool $TESTPOOL
			unload_scsi_debug
		fi
	fi
	rm -f $DATAFILE $DATAFILE2
	zed_start
}

# Print the WRITE error count of the pool's one leaf vdev.
function write_errors
{
	zpool status -p $TESTPOOL | awk -v d=${byid##*/} \
	    '$1 ~ "^"d {print $4; exit}'
}

log_onexit cleanup

log_assert "a single-disk pool suspends when its disk is deleted"

log_must zed_stop
log_must zpool events -c

log_must dd if=/dev/urandom of=$DATAFILE bs=128K count=8
log_must dd if=/dev/urandom of=$DATAFILE2 bs=128K count=8
typeset sum1=$(xxh128digest $DATAFILE)
typeset sum2=$(xxh128digest $DATAFILE2)

unload_scsi_debug
load_scsi_debug 256 1 1 1 '512b'
sd=$(get_debug_device)

# The disk comes back under a new name (ZFS still holds the old one), so
# build the pool on its by-id link, which follows it.
byid=$(ls -l /dev/disk/by-id/ | awk -v d="../../$sd" '$NF == d {print $9}' | \
    grep '^wwn-' | head -1)
[[ -n $byid ]] || log_unsupported "no by-id link for $sd"
byid=/dev/disk/by-id/$byid

log_must zpool create -f -o failmode=wait $TESTPOOL $byid
log_must cp $DATAFILE /$TESTPOOL/file1
sync_pool $TESTPOOL

# Delete the disk.  This marks it dead, unlike "echo offline > state".
log_must eval "echo 1 > /sys/block/$sd/device/delete"
log_must test ! -e /sys/block/$sd

# This write only reaches memory; the next txg sync fails to write it.
log_must cp $DATAFILE2 /$TESTPOOL/file2

log_note "waiting for the pool to suspend"
typeset -i tries=30
until [[ $(kstat_pool $TESTPOOL state) == "SUSPENDED" ]]; do
	if ((tries-- == 0)); then
		livelocked=1
		zpool status -p $TESTPOOL
		log_fail "pool did not suspend; WRITE errors: $(write_errors)"
	fi
	sleep 1
done

# The writes stop once the pool has suspended.
typeset -i werr1=$(write_errors)
sleep 3
typeset -i werr2=$(write_errors)
log_note "WRITE errors after suspend: $werr1, 3s later: $werr2"
log_must test $werr2 -eq $werr1
log_must test $werr2 -lt 1000

# Bring the disk back; scsi_debug keeps its contents.
scan_scsi_hosts
block_device_wait
typeset sdnew=$(get_debug_device)
log_note "disk returned as $sdnew (was $sd)"
log_must test -e $byid

# Clearing reopens the vdev and resumes the pool, which replays the
# writes that failed.
log_must zpool clear $TESTPOOL
tries=30
until [[ $(kstat_pool $TESTPOOL state) != "SUSPENDED" ]]; do
	if ((tries-- == 0)); then
		zpool status -p $TESTPOOL
		log_fail "pool did not resume"
	fi
	sleep 1
done

log_must zpool sync $TESTPOOL
log_must zpool export $TESTPOOL
log_must zpool import -d /dev/disk/by-id $TESTPOOL
log_must test "$(xxh128digest /$TESTPOOL/file1)" = "$sum1"
log_must test "$(xxh128digest /$TESTPOOL/file2)" = "$sum2"
log_must check_pool_status $TESTPOOL "errors" "No known data errors"

log_pass "a single-disk pool suspends when its disk is deleted"
