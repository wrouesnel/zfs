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
# DESCRIPTION:
#	'zinject -n POINT -A poison' is listed as a poison handler, and a
#	point that names no state to poison takes no action on it: the
#	thread is not paused, and the handler counts the match but no
#	injection, so a test aimed at such a point cannot pass as if it
#	had paused there.
#
# STRATEGY:
#	1. Create a pool on a file and export it.
#	2. Add a poison handler, and one bounded by -D, at
#	   spa_load:vdev-metadata, which has no state to poison, and check
#	   how they are listed.
#	3. Import the pool.  Check that the import is not held, that each
#	   handler has MATCH 1 and INJECT 0, and that waiting for an
#	   injection times out.
#	4. Check that the kernel logged that the point has no poison.
#	5. Check that -A poison is rejected without -n, and with -e, and
#	   that its bound must be a positive number of milliseconds.
#

. $STF_SUITE/include/libtest.shlib

verify_runnable "global"
verify_inject_points

typeset VDEV=$TEST_BASE_DIR/zinject_point_poison.dat
typeset POOL=zinject_point_poison
typeset POINT=spa_load:vdev-metadata
typeset DBGMSG_SAVED=$(get_tunable DBGMSG_ENABLE)

function cleanup
{
	zinject -c all
	poolexists $POOL || zpool import -d $TEST_BASE_DIR $POOL
	destroy_pool $POOL
	rm -f $VDEV
	set_tunable32 DBGMSG_ENABLE $DBGMSG_SAVED
}

log_onexit cleanup

log_assert "zinject -n -A poison acts only at points with state to poison"

log_must set_tunable32 DBGMSG_ENABLE 1
log_must truncate -s $MINVDEVSIZE $VDEV
log_must zpool create $POOL $VDEV
log_must zpool export $POOL

typeset id=$(zinject -q -n $POINT -A poison $POOL)
log_must test -n "$id"
log_must test "$(inject_point_field $id ACTION)" = "poison"
typeset bid=$(zinject -q -n $POINT -A poison -D 60000 $POOL)
log_must test -n "$bid"
log_must test "$(inject_point_field $bid ACTION)" = "poison<=60000ms"

log_must zinject -w 0
log_must zpool import -d $TEST_BASE_DIR $POOL
log_must zpool sync $POOL
for i in $id $bid; do
	log_must test "$(inject_point_field $i MATCH)" = "1"
	log_must test "$(inject_point_field $i INJECT)" = "0"
done
wait_inject_point $id 1 3 &&
    log_fail "a point with no state to poison acted on a poison handler"

typeset msg="zinject: handler $id: no poison at $POINT"
(($(kstat dbgmsg | grep -cF "$msg") == 1)) ||
    log_fail "dbgmsg does not show '$msg' once"

log_must zinject -c $id
log_must zinject -c $bid

log_mustnot zinject -A poison $POOL
log_mustnot zinject -A poison -D 10 $POOL
log_mustnot zinject -n $POINT -A poison -e io $POOL
log_mustnot zinject -n $POINT -A poison -D 0 $POOL
[[ "$(zinject)" == "No handlers registered."* ]] ||
    log_fail "a rejected handler was registered"

log_pass "zinject -n -A poison acts only at points with state to poison"
