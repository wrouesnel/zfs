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
#	A rollback of a mounted filesystem must not deadlock with a page
#	fault or with the writeback of a page done while the filesystem is
#	suspended, and must not let a page dirtied before the rollback be
#	written back to the rolled back file.
#
# STRATEGY:
#	1. Create a file and snapshot the filesystem, then evict the cached
#	   pages by exporting and importing the pool.
#	2. Map the file in a helper process, delay all I/O to the pool and
#	   start a rollback.  While the rollback waits for its txg with the
#	   filesystem suspended, let the helper fault in the pages: each
#	   fault locks a page and then waits for the filesystem.
#	3. Stop delaying the I/O.  The rollback must finish in time, the
#	   helper must finish, and the file must hold the snapshot contents.
#	4. Repeat with a helper that dirties the pages of the file through a
#	   shared mapping before the rollback and writes them back with
#	   msync() while the filesystem is suspended.  The file must still
#	   hold the snapshot contents afterwards.
#
#	zfs_rezget() drops the cached pages of every file while the
#	filesystem is suspended (#19013) and used to wait for the lock of
#	each page, which the fault or writeback held while it waited for the
#	filesystem (openzfs #20155).
#

verify_runnable "global"

typeset disk=${DISKS%% *}
typeset fs=$TESTPOOL/$TESTFS
typeset snap=$fs@mmap_rollback_fault
typeset file=$TESTDIR/mmap_rollback_fault
typeset ready=$TEST_BASE_DIR/mmap_rollback_fault.ready
typeset hpid=""
typeset rpid=""

function cleanup
{
	zinject -c all >/dev/null 2>&1
	# A deadlocked rollback cannot be waited for; leave it to the reboot.
	if [[ -n "$rpid" ]] && kill -0 $rpid 2>/dev/null; then
		return
	fi
	[[ -n "$hpid" ]] && kill $hpid 2>/dev/null
	datasetexists $snap && destroy_dataset $snap
	rm -f $file $ready
}

#
# wait_pid PID SECONDS: wait up to SECONDS for PID to exit; return 1 if it
# still runs.
#
function wait_pid
{
	typeset pid=$1 secs=$2 i=0

	while kill -0 $pid 2>/dev/null; do
		((i += 1))
		((i > secs * 10)) && return 1
		sleep 0.1
	done
	return 0
}

#
# rollback_with MODE: roll back while a helper in MODE (fault or dirty)
# accesses the file through a mapping with the filesystem suspended.
#
function rollback_with
{
	typeset mode=$1

	log_must zpool export $TESTPOOL
	log_must zpool import ${DEVICE_DIR:+-d $DEVICE_DIR} $TESTPOOL

	rm -f $ready
	mmap_stale_check $mode $file $ready &
	hpid=$!
	wait_pid_ready || log_fail "the $mode helper did not start"

	log_must zinject -d $disk -D 1000:1 $TESTPOOL
	zfs rollback $snap &
	rpid=$!
	# The rollback suspends the filesystem and then waits for its txg,
	# which the delayed I/O holds up for several seconds.
	sleep 2
	kill -0 $rpid 2>/dev/null ||
	    log_unsupported "the rollback finished before the $mode started"
	log_must kill -USR1 $hpid
	sleep 1
	log_must zinject -c all

	wait_pid $rpid 120 ||
	    log_fail "rollback deadlocked with a page $mode helper"
	wait $rpid || log_fail "rollback failed"
	rpid=""
	wait_pid $hpid 60 || log_fail "the $mode helper hung"
	wait $hpid || log_fail "the $mode helper failed"
	hpid=""

	typeset got=$(mmap_stale_check csum $file)
	[[ $got == $expect ]] || log_fail \
	    "read() after rollback with $mode returned $got, not $expect"
	got=$(mmap_stale_check msum $file)
	[[ $got == $expect ]] || log_fail \
	    "mmap() after rollback with $mode returned $got, not $expect"
	log_note "rollback with a page $mode helper completed"
}

function wait_pid_ready
{
	typeset i=0

	while [[ ! -f $ready ]]; do
		kill -0 $hpid 2>/dev/null || return 1
		((i += 1))
		((i > 300)) && return 1
		sleep 0.1
	done
	return 0
}

log_assert "A rollback must not deadlock with page faults or writeback" \
    "while the filesystem is suspended"
log_onexit cleanup

log_must dd if=/dev/urandom of=$file bs=1M count=8
log_must zfs snapshot $snap
typeset expect=$(mmap_stale_check csum $file)

rollback_with fault
rollback_with dirty

log_pass "A rollback does not deadlock with page faults or writeback"
