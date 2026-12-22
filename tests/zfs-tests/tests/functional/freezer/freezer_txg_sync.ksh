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

. $STF_SUITE/include/libtest.shlib

#
# DESCRIPTION:
#	The txg threads stop while the system's tasks are frozen for sleep.
#
#	Hibernation takes its memory image after freeze_kernel_threads().
#	If txg_sync keeps running after that, a txg can reach disk after the
#	image was taken; the resumed kernel still has that txg open and
#	writes the pool from older state (#17701).  So txg_sync and
#	txg_quiesce must be frozen with the other freezable kernel threads.
#
# STRATEGY:
#	1. Create a pool and set zfs_txg_timeout to 1 second.
#	2. Dirty the open txg.
#	3. Run the kernel's freezer test: with /sys/power/pm_test set to
#	   "freezer", writing "freeze" to /sys/power/state freezes all
#	   tasks, then kernel threads, waits pm_test_delay seconds and
#	   thaws, without suspending any device.
#	4. Verify that no txg opened while the threads were frozen: the
#	   txgs kstat must show a gap of about pm_test_delay seconds between
#	   the births of two consecutive txgs.  Without frozen txg threads, a
#	   txg syncs (and the next one opens) every second, so the largest gap
#	   is about a second.
#

verify_runnable "global"

if ! is_linux; then
	log_unsupported "Linux kernel freezer test only"
fi

if [[ ! -w /sys/power/pm_test ]] || \
    ! grep -qw freeze /sys/power/state 2>/dev/null; then
	log_unsupported "kernel freezer test not available (CONFIG_PM_DEBUG)"
fi

typeset DELAYP=/sys/module/suspend/parameters/pm_test_delay
typeset -i delay=5
typeset saved_delay=""
typeset saved_test=$(sed -n 's/.*\[\([a-z]*\)\].*/\1/p' /sys/power/pm_test)

function cleanup
{
	echo ${saved_test:-none} > /sys/power/pm_test
	[[ -n "$saved_delay" ]] && echo $saved_delay > $DELAYP
	restore_tunable TXG_TIMEOUT
	destroy_pool $TESTPOOL
}

log_onexit cleanup

log_assert "txg threads stop while tasks are frozen for sleep"

function open_txg
{
	kstat_pool $TESTPOOL txgs | awk 'NR > 2 { t = $1 } END { print t }'
}

DISK=${DISKS%% *}
log_must zpool create -f $TESTPOOL $DISK
log_must zfs create $TESTPOOL/$TESTFS

log_must save_tunable TXG_TIMEOUT
log_must set_tunable32 TXG_TIMEOUT 1

# Freeze for 10 seconds where the kernel lets us choose (5 by default).
if [[ -w $DELAYP ]]; then
	saved_delay=$(cat $DELAYP)
	delay=10
	log_must eval "echo $delay > $DELAYP"
fi
log_must eval "echo freezer > /sys/power/pm_test"

log_must dd if=/dev/urandom of=/$TESTPOOL/$TESTFS/file bs=1M count=16
typeset -i before=$(open_txg)

typeset mark="ZTS freezer_txg_sync $$ $(date +%s)"
echo "$mark" > /dev/kmsg
if ! echo freeze > /sys/power/state; then
	typeset msgs=$(dmesg | sed -n "/$mark/,\$p")
	echo "$msgs"
	# Fail if a ZFS thread kept the freezer from finishing; any other
	# task refusing to freeze is the environment, not ZFS.
	if echo "$msgs" | grep -qE \
	    'task:(txg_sync|txg_quiesce|mmp|l2arc_feed|dbu_evict) '; then
		log_fail "a ZFS kernel thread refused to freeze"
	fi
	log_unsupported "the kernel freezer test did not complete"
fi
typeset -i after=$(open_txg)

dmesg | sed -n "/$mark/,\$p" | grep -iE 'freez|restarting|suspend'
kstat_pool $TESTPOOL txgs | awk -v b=$before '$1 ~ /^[0-9]+$/ && $1 >= b'

# The largest gap, in milliseconds, between the births of consecutive txgs
# from the one open before the freeze to the one open after it.
typeset -i gap=$(kstat_pool $TESTPOOL txgs | awk -v b=$before -v a=$after '
	$1 ~ /^[0-9]+$/ && $1 >= b && $1 <= a {
		if (prev != "" && $2 - prev > max)
			max = $2 - prev
		prev = $2
	}
	END { printf "%d\n", max / 1000000 }')

log_note "open txg $before before, $after after ${delay}s frozen;" \
    "largest gap between txg births ${gap}ms"

# One txg may sync after the thaw before the kstat read, so the gap ends at
# the txg that opened then.  No txg at all opening is a pass too.
if (( after - before > 1 && gap < (delay - 1) * 1000 )); then
	log_fail "$((after - before)) txgs opened while tasks were frozen" \
	    "for ${delay}s (largest gap between txg births ${gap}ms)"
fi

log_pass "txg threads stop while tasks are frozen for sleep"
