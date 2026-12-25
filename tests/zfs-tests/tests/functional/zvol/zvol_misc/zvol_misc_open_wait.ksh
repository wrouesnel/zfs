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
#	The first open of a volume needs the pool namespace lock.  While
#	another thread holds the lock, the open must sleep and not use up a
#	CPU, or a few opens can keep the lock from everyone else for minutes.
#	It must also end when the process is killed.
#
# STRATEGY:
#	For volmode=geom and volmode=dev:
#	1. Pause the import of another pool at a point where it holds the
#	   namespace lock.
#	2. Open a volume, and check that this waits.  Kill the process, and
#	   check that it ends while the import is still paused.
#	3. Open the volume again, wait a few seconds, and end the pause.
#	   Check that the open succeeds, and that it used little CPU time.
#

verify_runnable "global"
verify_inject_points

typeset VDEV=$TEST_BASE_DIR/zvol_open_wait.dat
typeset TIMES=$TEST_BASE_DIR/zvol_open_wait.times
typeset POOL=zvol_open_wait
typeset POINT=spa_load:trusted-config
typeset import_pid= open_pid=

function cleanup
{
	zinject -c all
	[[ -n $import_pid ]] && wait $import_pid
	[[ -n $open_pid ]] && wait $open_pid
	poolexists $POOL || zpool import -d $TEST_BASE_DIR $POOL
	poolexists $POOL && destroy_pool $POOL
	for mode in geom dev; do
		datasetexists $TESTPOOL/$mode && destroy_dataset $TESTPOOL/$mode
	done
	rm -f $VDEV $TIMES
}

# Open and close a volume, and write the CPU time of this to $TIMES: the
# redirections are done by the shell itself.
function open_volume # device
{
	ksh -c "true <$1 || exit 1; times >$TIMES"
}

# System time of the shell in $TIMES, in whole seconds.
function sys_seconds
{
	awk 'NR == 1 { split($2, t, /[ms]/); print int(t[1] * 60 + t[2]) }' \
	    $TIMES
}

log_onexit cleanup

log_assert "Opening a volume doesn't spin while the namespace lock is busy"

log_must truncate -s $MINVDEVSIZE $VDEV
log_must zpool create $POOL $VDEV

for mode in geom dev; do
	typeset vol=$TESTPOOL/$mode
	typeset dev=$ZVOL_DEVDIR/$vol

	log_must zfs create -s -V 64M -o volmode=$mode $vol
	block_device_wait $dev
	log_must open_volume $dev

	# The pause ends by itself after 60 seconds, in case this test hangs.
	log_must zpool export $POOL
	typeset id=$(zinject -q -n $POINT -A pause -D 60000 $POOL)
	log_must test -n "$id"
	zpool import -d $TEST_BASE_DIR $POOL &
	import_pid=$!
	wait_inject_point $id 1 60 || log_fail "import did not reach $POINT"

	# With volmode=geom, a second open would wait for the first in GEOM.
	ksh -c "true <$dev" &
	typeset kill_pid=$!
	sleep 1
	log_must kill -9 $kill_pid
	for i in {1..50}; do
		kill -0 $kill_pid 2>/dev/null || break
		sleep 0.1
	done
	kill -0 $kill_pid 2>/dev/null &&
	    log_fail "the open did not end when its process was killed"

	open_volume $dev &
	open_pid=$!
	sleep 5
	kill -0 $open_pid || log_fail "the open did not wait"

	log_must zinject -c $id
	log_must wait $open_pid
	open_pid=
	log_must wait $import_pid
	import_pid=

	log_note "CPU time of the open with volmode=$mode: $(<$TIMES)"
	log_must test $(sys_seconds) -lt 2
done

log_pass "Opening a volume doesn't spin while the namespace lock is busy"
