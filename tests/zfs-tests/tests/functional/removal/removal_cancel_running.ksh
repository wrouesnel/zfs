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
# Copyright (c) 2026 by Will Rouesnel. All rights reserved.
#

. $STF_SUITE/include/libtest.shlib
. $STF_SUITE/tests/functional/removal/removal.kshlib

#
# DESCRIPTION:
# "zpool remove -s" cancels a removal whose thread starts after the command
# has suspended the removal.
#
# STRATEGY:
# 1. Hold a removal before its first copy.  Hold a "zpool remove -s" once it
#    has suspended that removal.
# 2. Fail to export the pool, which the held command keeps busy.  That starts
#    the removal again.  Hold it before its next copy.
# 3. Let the "zpool remove -s" go on.  It must cancel the removal.
# 4. Hold a "zpool remove -s" before it suspends a removal, let the removal
#    complete, and let the command go on to where it has suspended it.
# 5. Start the next removal, and hold it before its first copy.
# 6. Let the "zpool remove -s" go on.  It must cancel the next removal.
# 7. Remove the vdev that 3 and 6 left in the pool, and check the data.
#

verify_runnable "global"
verify_inject_points

typeset VDEV=$TEST_BASE_DIR/removal_cancel_running pid=""
typeset copy suspend cancel sum
typeset max_segment=$(get_tunable REMOVE_MAX_SEGMENT)

function cleanup
{
	zinject -c all
	set_tunable32 REMOVE_MAX_SEGMENT $max_segment
	# Without the fix, the pool can hang
	[[ -n $pid ]] && kill -0 $pid 2>/dev/null && return
	poolexists $TESTPOOL1 && destroy_pool $TESTPOOL1
	rm -f $VDEV.[123]
}
log_onexit cleanup

function hold # point
{
	zinject -q -n vdev_removal:$1 -A pause $TESTPOOL1
}

function cancel_must_succeed # vdev
{
	typeset -i n=0

	log_must zinject -c $cancel
	while kill -0 $pid 2>/dev/null; do
		(( n++ < 300 )) || log_fail "zpool remove -s hangs"
		sleep 0.1
	done
	wait $pid || log_fail "zpool remove -s failed"
	pid=""
	log_must check_pool_status $TESTPOOL1 "remove" "$1 canceled"
	log_must vdevs_in_pool $TESTPOOL1 $1
	log_must zinject -c $copy
}

log_must truncate -s $MINVDEVSIZE $VDEV.1 $VDEV.2 $VDEV.3
log_must zpool create -f $TESTPOOL1 $VDEV.1 $VDEV.2 $VDEV.3
log_must dd if=/dev/urandom of=/$TESTPOOL1/file bs=1M count=16
sum=$(xxh128digest /$TESTPOOL1/file)
sync_pool $TESTPOOL1

# A removal that is suspended makes one more copy.  Keep the copies small, so
# that there is data left when it starts again.
log_must set_tunable32 REMOVE_MAX_SEGMENT 131072

# The same removal, started again by a failed export
copy=$(hold copy)
log_must zpool remove $TESTPOOL1 $VDEV.1
log_must wait_inject_point $copy
cancel=$(hold cancel)
zpool remove -s $TESTPOOL1 &
pid=$!
log_must wait_inject_point $cancel
log_mustnot_expect "pool is busy" zpool export $TESTPOOL1
log_must wait_inject_point $copy 2
cancel_must_succeed $VDEV.1

# The next removal
copy=$(hold copy)
log_must zpool remove $TESTPOOL1 $VDEV.1
log_must wait_inject_point $copy
suspend=$(hold suspend)
zpool remove -s $TESTPOOL1 &
pid=$!
log_must wait_inject_point $suspend
log_must zinject -c $copy
log_must zpool wait -t remove $TESTPOOL1
log_mustnot vdevs_in_pool $TESTPOOL1 $VDEV.1
cancel=$(hold cancel)
log_must zinject -c $suspend
log_must wait_inject_point $cancel
copy=$(hold copy)
log_must zpool remove $TESTPOOL1 $VDEV.2
log_must wait_inject_point $copy
cancel_must_succeed $VDEV.2

# The pool can still remove a vdev, and has its data
log_must zpool remove -w $TESTPOOL1 $VDEV.2
log_mustnot vdevs_in_pool $TESTPOOL1 $VDEV.2
log_must zpool export $TESTPOOL1
log_must zpool import -d $TEST_BASE_DIR $TESTPOOL1
log_must zpool scrub -w $TESTPOOL1
log_must check_pool_status $TESTPOOL1 "errors" "No known data errors"
log_must test "$(xxh128digest /$TESTPOOL1/file)" = "$sum"

log_pass "A removal that starts after the suspend is canceled"
