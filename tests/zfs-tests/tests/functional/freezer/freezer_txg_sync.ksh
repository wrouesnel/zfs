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
#	No txg finishes syncing while the system's tasks are frozen for sleep.
#
#	Hibernation takes its memory image after freeze_kernel_threads() and
#	writes it out before power-off.  A txg whose uberblock reached disk
#	in that window would be ahead of the image: the resumed kernel still
#	has that txg open and writes the pool from older state (#17701).
#
# STRATEGY:
#	1. Create a pool on a tmpfs file (not a loop device: loop's worker
#	   is freezable) and a file system with sync=disabled (so the
#	   kernel's own sync before freezing leaves the txg alone), set
#	   zfs_txg_timeout to 4 seconds and sync, so a fresh txg is open.
#	2. Dirty that txg with 16 MiB.
#	3. Run the kernel's freezer test for 10 seconds.  The txg's timer
#	   expires about 4 seconds in, while everything is frozen.
#	4. Verify that the txg finished syncing only after the thaw: from
#	   its birth to the end of its sync, the txgs kstat must show at
#	   least pm_test_delay - 1 seconds.  Without the hold its uberblock is
#	   written when the timer expires, about 4 seconds after its birth.
#

verify_runnable "global"

freezer_check

# The pool is on a file in tmpfs: a loop device's worker is freezable, so a
# pool on a loop device (the usual ZTS setup) can't sync while tasks are
# frozen whatever ZFS does, and a file on a journaled file system waits for
# its (freezable) journal thread on each flush.
typeset VDEV=/dev/shm/freezer_txg_sync.$$
[[ $(stat -f -c %T /dev/shm 2>/dev/null) == tmpfs ]] || \
    log_unsupported "/dev/shm is not tmpfs"

function cleanup
{
	freezer_restore
	restore_tunable TXG_TIMEOUT
	destroy_pool $TESTPOOL
	rm -f $VDEV
}

log_onexit cleanup

log_assert "no txg finishes syncing while tasks are frozen for sleep"

# Sparse, and large enough that the write's space reservation (inflated by
# spa_asize_inflation) doesn't force a txg sync on its own.
log_must truncate -s 4g $VDEV
log_must zpool create -f $TESTPOOL $VDEV
# sync=disabled: the kernel's sync before freezing commits the ZIL, which
# for a ZIL commit this size syncs the txg; keep the data in the open txg.
log_must zfs create -o sync=disabled $TESTPOOL/$TESTFS
log_must save_tunable TXG_TIMEOUT
log_must set_tunable32 TXG_TIMEOUT 4
freezer_setup 10

log_must zpool sync $TESTPOOL
typeset -i first=$(kstat_pool $TESTPOOL txgs | \
    awk 'NR > 2 { t = $1 } END { print t }')
log_must dd if=/dev/urandom of=/$TESTPOOL/$TESTFS/file bs=1M count=16

if ! freezer_freeze; then
	freezer_zfs_refused && log_fail "a ZFS kernel thread refused to freeze"
	log_unsupported "the kernel freezer test did not complete"
fi

# Let the held txg finish and the kstat catch up, then take the txg that
# carried the 16 MiB: the dirtiest one since the sync.
log_must zpool sync $TESTPOOL
kstat_pool $TESTPOOL txgs | awk -v t=$first 'NR == 2 || ($1 >= t && $1 <= t + 4)'
typeset -i txg=$(kstat_pool $TESTPOOL txgs | awk -v t=$first '
	$1 ~ /^[0-9]+$/ && $1 >= t && $4 > max { max = $4; x = $1 }
	END { print x + 0 }')

# birth to end of sync: otime + qtime + wtime + stime ($9 .. $12, ns)
typeset -i life=$(kstat_pool $TESTPOOL txgs | awk -v t=$txg '
	$1 == t { printf "%d\n", ($9 + $10 + $11 + $12) / 1000000 }')
typeset -i ndirty=$(kstat_pool $TESTPOOL txgs | awk -v t=$txg '
	$1 == t { print $4 }')

log_note "txg $txg: ndirty $ndirty, born to synced ${life}ms," \
    "frozen for ${FREEZER_DELAY}s"
kstat dbgmsg | grep -E "txg=$txg .*(held|released)" | tail -2

(( ndirty > 0 )) || log_unsupported "txg $txg was not dirty"
if (( life < (FREEZER_DELAY - 1) * 1000 )); then
	log_fail "txg $txg finished syncing ${life}ms after its birth," \
	    "while tasks were frozen for ${FREEZER_DELAY}s"
fi

log_pass "no txg finishes syncing while tasks are frozen for sleep"
