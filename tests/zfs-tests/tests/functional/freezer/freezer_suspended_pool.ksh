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

. $STF_SUITE/tests/functional/freezer/freezer.kshlib

#
# DESCRIPTION:
#	A suspended pool doesn't stop the system from freezing for sleep.
#
#	When a pool suspends because its devices are gone, txg_sync stays
#	blocked in the sync it was doing.  If that kept the kernel's freezer
#	from finishing, the machine could not suspend or hibernate until the
#	pool was cleared.
#
# STRATEGY:
#	1. Create a pool with failmode=wait and sync=disabled on every file
#	   system (the kernel's own sync before sleeping then doesn't wait on
#	   the pool; with a mounted file system at the default sync setting
#	   it hangs there, before any freezing, with or without this change).
#	2. Fail every write to the disk, and its probes, with zinject (the
#	   device is gone), write a file and wait for the pool to suspend.
#	3. Run the kernel's freezer test.  It must complete, and no ZFS
#	   kernel thread may refuse to freeze.
#	4. Clear the fault and the pool; the write must then reach disk.
#

verify_runnable "global"

freezer_check

function cleanup
{
	freezer_restore
	zinject -c all >/dev/null 2>&1
	zpool clear $TESTPOOL >/dev/null 2>&1
	destroy_pool $TESTPOOL
}

log_onexit cleanup

log_assert "a suspended pool doesn't stop the system from freezing for sleep"

DISK=${DISKS%% *}
log_must zpool create -f -o failmode=wait -O sync=disabled $TESTPOOL $DISK
log_must zfs create $TESTPOOL/$TESTFS
freezer_setup 5

log_must zinject -d $DISK -e io -T write -f 100 $TESTPOOL
log_must zinject -d $DISK -e nxio -T probe $TESTPOOL
log_must dd if=/dev/urandom of=/$TESTPOOL/$TESTFS/file bs=1M count=4
for i in $(seq 60); do
	[[ $(zpool list -Ho health $TESTPOOL) == SUSPENDED ]] && break
	sleep 1
done
[[ $(zpool list -Ho health $TESTPOOL) == SUSPENDED ]] || \
    log_fail "the pool did not suspend"

if ! freezer_freeze; then
	freezer_zfs_refused && \
	    log_fail "a ZFS kernel thread refused to freeze (pool suspended)"
	log_unsupported "the kernel freezer test did not complete"
fi
freezer_zfs_refused && log_fail "a ZFS kernel thread refused to freeze"
typeset ms=$(freezer_kthread_ms)
log_note "kernel threads froze in ${ms:-(no time in the kernel log)}${ms:+ms}"

log_must zinject -c all
log_must zpool clear $TESTPOOL
log_must zpool sync $TESTPOOL
[[ $(zpool list -Ho health $TESTPOOL) == ONLINE ]] || \
    log_fail "the pool is not ONLINE after zpool clear"
log_must zpool export $TESTPOOL
log_must zpool import $TESTPOOL
log_must test -f /$TESTPOOL/$TESTFS/file

log_pass "a suspended pool doesn't stop the system from freezing for sleep"
