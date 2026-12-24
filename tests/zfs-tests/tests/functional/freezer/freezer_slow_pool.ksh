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
#	A slow sync doesn't slow down freezing the system for sleep.
#
#	The kernel gives freezable kernel threads 20 seconds to stop.  If
#	the txg threads had to finish the sync in progress first, a slow
#	pool would delay every suspend and hibernation, and a txg that takes
#	longer than the timeout would make them fail.
#
# STRATEGY:
#	1. Create a pool with sync=disabled (so the kernel's own sync before
#	   freezing doesn't write through the slowed disk) and delay every
#	   I/O to its disk by 500 ms, one at a time, with zinject.
#	2. Dirty 32 MiB and start a sync, so txg_sync is in the middle of a
#	   long spa_sync().
#	3. Run the kernel's freezer test.  It must complete, and freezing the
#	   kernel threads must take less than 2 seconds.
#	4. Clear the delay; the pool must sync and stay ONLINE.
#

verify_runnable "global"

freezer_check

function cleanup
{
	freezer_restore
	zinject -c all >/dev/null 2>&1
	restore_tunable TXG_TIMEOUT
	destroy_pool $TESTPOOL
}

log_onexit cleanup

log_assert "a slow sync doesn't slow down freezing the system for sleep"

# sync=disabled: the kernel's own sync before freezing would otherwise
# commit the 32 MiB to the ZIL through the slowed disk (30 s or more)
# before anything is frozen.
DISK=${DISKS%% *}
log_must zpool create -f -O sync=disabled $TESTPOOL $DISK
log_must zfs create $TESTPOOL/$TESTFS
log_must save_tunable TXG_TIMEOUT
log_must set_tunable32 TXG_TIMEOUT 1
freezer_setup 5

log_must zinject -d $DISK -D 500:1 $TESTPOOL
log_must dd if=/dev/urandom of=/$TESTPOOL/$TESTFS/file bs=1M count=32
# Wait for txg_sync to be in a sync of that data.
# (The txgs kstat publishes ndirty only when a txg finishes syncing,
# spa_txg_history_fini_io(), so look for the state alone.)
typeset -i i
for i in $(seq 30); do
	kstat_pool $TESTPOOL txgs | awk 'NR > 2 && $3 == "S" { f = 1 }
	    END { exit !f }' && break
	sleep 1
done
(( i < 30 )) || log_fail "no txg started syncing within 30 seconds"
kstat_pool $TESTPOOL txgs | tail -3

if ! freezer_freeze; then
	freezer_zfs_refused && \
	    log_fail "a ZFS kernel thread refused to freeze (slow pool)"
	log_unsupported "the kernel freezer test did not complete"
fi
freezer_zfs_refused && log_fail "a ZFS kernel thread refused to freeze"

typeset ms=$(freezer_kthread_ms)
[[ -n "$ms" ]] || log_fail "the kernel log has no time for freezing" \
    "the kernel threads (a message format this test doesn't know)"
log_note "kernel threads froze in ${ms}ms"
(( ms < 2000 )) || log_fail "freezing the kernel threads took ${ms}ms"

log_must zinject -c all
log_must zpool sync $TESTPOOL
[[ $(zpool list -Ho health $TESTPOOL) == ONLINE ]] || \
    log_fail "the pool is not ONLINE"

log_pass "a slow sync doesn't slow down freezing the system for sleep"
