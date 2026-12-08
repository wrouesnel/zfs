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
#	'zinject -n spa_async:config-update -A pause' holds a pool's
#	background config update: after 'zpool online -e', the pool does
#	not grow until the handler is cleared.  An export ends the pause,
#	and the update then goes ahead.
#
# STRATEGY:
#	1. Create a pool on one file, and note its size.
#	2. Grow the file, add a pause handler at spa_async:config-update
#	   and run 'zpool online -e'.  Wait until the update is held.
#	3. Check that the pool has not grown, clear the handler, and check
#	   that it grows.
#	4. Grow the file again, add a pause handler, run 'zpool online -e'
#	   and wait until the update is held.
#	5. Export the pool: check that the export completes, and that the
#	   pool has grown once it is imported.
#

. $STF_SUITE/include/libtest.shlib

verify_runnable "global"
verify_inject_points

typeset DIR=$TEST_BASE_DIR/zinject_point_config_update
typeset POOL=zinject_point_config_update
typeset POINT=spa_async:config-update

function cleanup
{
	zinject -c all
	poolexists $POOL || zpool import -d $DIR $POOL
	destroy_pool $POOL
	rm -rf $DIR
}

function pool_size
{
	zpool list -Hp -o size $POOL
}

# Wait up to 30 seconds for the pool to be larger than $1.
function wait_grown # size
{
	typeset -i i
	for ((i = 0; i < 30; i++)); do
		(($(pool_size) > $1)) && return 0
		sleep 1
	done
	return 1
}

log_onexit cleanup

log_assert "A pause at $POINT holds a pool's config update"

log_must mkdir -p $DIR
log_must truncate -s 256M $DIR/dev
log_must zpool create -o autoexpand=off $POOL $DIR/dev
typeset size0=$(pool_size)
log_note "pool size $size0"

# Hold the update, then let it go.
log_must truncate -s 512M $DIR/dev
typeset id=$(zinject -q -n $POINT -A pause $POOL)
log_must test -n "$id"
log_must zpool online -e $POOL $DIR/dev
wait_inject_point $id 1 60 || log_fail "the update did not reach $POINT"
log_must zpool sync $POOL
log_must zpool sync $POOL
typeset held=$(pool_size)
log_note "pool size while held $held"
log_must test "$held" = "$size0"

log_must zinject -c $id
wait_grown $size0 || log_fail "the pool did not grow after the clear"
typeset size1=$(pool_size)
log_note "pool size after the clear $size1"

# An export ends the pause, and the update goes ahead.
log_must truncate -s 768M $DIR/dev
id=$(zinject -q -n $POINT -A pause $POOL)
log_must test -n "$id"
log_must zpool online -e $POOL $DIR/dev
wait_inject_point $id 1 60 || log_fail "the update did not reach $POINT"
log_must test "$(pool_size)" = "$size1"

zpool export $POOL &
typeset -i pid=$!
typeset -i i
for ((i = 0; i < 60; i++)); do
	kill -0 $pid 2>/dev/null || break
	sleep 1
done
kill -0 $pid 2>/dev/null && log_fail "the export is waiting for the pause"
wait $pid || log_fail "the export failed"

log_must zinject -c $id
log_must zpool import -d $DIR $POOL
typeset size2=$(pool_size)
log_note "pool size after the export and import $size2"
((size2 > size1)) || log_fail "the update did not go ahead at the export"

log_pass "A pause at $POINT holds a pool's config update"
