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
# Copyright (c) 2026 by the OpenZFS project.  All rights reserved.
#
. $STF_SUITE/include/libtest.shlib

#
# DESCRIPTION:
#	With failmode=continue, writeback of dirty mmap pages on a suspended
#	pool fails, and the pages stay dirty so that they are written once
#	the pool resumes.  A failed writeback must not look to the kernel
#	as if it made progress: the flusher would then retry it at once,
#	forever, and a sync(2) or syncfs(2) waiting for it never returns.
#	Sync ops must return, with EIO where they report errors, and the
#	stored data must reach the disk once the pool resumes.
#
#	Linux only: it watches the Linux flusher, and uses syncfs(2).
#
# STRATEGY:
#	1. Create a failmode=continue pool and a file, and read it into the
#	   page cache
#	2. Suspend the pool with write errors during a txg sync
#	3. Store into every page of the file through a shared mapping, and
#	   leave the pages dirty
#	4. With the background writeback threshold below the dirty data,
#	   background writeback must not spin: over 5 seconds the flusher
#	   must be idle at least half of the time
#	5. syncfs(2) on the dataset must fail with EIO within 10 seconds,
#	   sync(2) must return within 10 seconds, and fsync(2) of the file
#	   must fail with EIO within 10 seconds
#	6. The flusher must again be idle at least half of the time
#	7. Resume the pool: the pool must be ONLINE, and after sync(2),
#	   export and import the file must hold the stored data
#	A failed check in 4-6 is recorded, and the test goes on to 7 first.
#

verify_runnable "global"

typeset spid="" ddpid="" fpid=""
typeset bg_bytes=/proc/sys/vm/dirty_background_bytes
typeset bg_ratio=/proc/sys/vm/dirty_background_ratio
typeset saved_bytes=$(<$bg_bytes) saved_ratio=$(<$bg_ratio)
DISK=${DISKS%% *}

function restore_bg
{
	# Writing one of the pair zeroes the other.
	if ((saved_bytes != 0)); then
		echo $saved_bytes >$bg_bytes
	else
		echo $saved_ratio >$bg_ratio
	fi
}

function cleanup
{
	restore_bg
	zinject -c all
	poolexists $TESTPOOL && zpool clear $TESTPOOL
	for p in $spid $fpid $ddpid; do
		wait $p
	done
	spid="" fpid="" ddpid=""
	poolexists $TESTPOOL && destroy_pool $TESTPOOL
	rm -f $TEST_BASE_DIR/wb_suspended.exp $TEST_BASE_DIR/wb_suspended.err
}

# returns within secs?  wait_exit pid secs
function wait_exit
{
	typeset -i n=$2
	while ((n-- > 0)); do
		kill -0 $1 2>/dev/null || return 0
		sleep 1
	done
	kill -0 $1 2>/dev/null && return 1
	return 0
}

# Count the samples, one every 0.1 s for 5 s, in which a kworker doing
# writeback for a ZFS dataset is running.  A kworker's comm names the bdi
# it is flushing while it works on it ("kworker/u8:1+flush-zfs-3"), and
# this test's dataset is the only ZFS dataset with dirty pages.
function flusher_busy
{
	typeset -i n=0 busy=0
	while ((n++ < 50)); do
		ps -eo stat=,comm= | grep -q "^R.*+flush-zfs-" && ((busy++))
		sleep 0.1
	done
	echo $busy
}

log_assert "writeback on a suspended failmode=continue pool does not livelock"
log_onexit cleanup

typeset exp=$TEST_BASE_DIR/wb_suspended.exp
typeset err=$TEST_BASE_DIR/wb_suspended.err
typeset -i size=$((4 * 1024 * 1024))
dd if=/dev/zero bs=1M count=4 2>/dev/null | tr '\0' '\245' >$exp
(($(stat_size $exp) == size)) || log_fail "could not create $exp"

log_must zpool create -f -o failmode=continue $TESTPOOL $DISK
log_must zfs create $TESTPOOL/$TESTFS
typeset mnt=$(get_prop mountpoint $TESTPOOL/$TESTFS)
log_must dd if=/dev/urandom of=$mnt/file bs=1M count=4
log_must sync_pool $TESTPOOL
log_must cat $mnt/file >/dev/null
# Suspend the pool: writes and the probe that follows them fail.
log_must zinject -d $DISK -e io -T write $TESTPOOL
log_must zinject -d $DISK -e nxio -T probe $TESTPOOL
log_must dd if=/dev/urandom of=$mnt/fill bs=128k count=8
zpool sync $TESTPOOL &
ddpid=$!
typeset -i tries=30
until [[ $(kstat_pool $TESTPOOL state) == "SUSPENDED" ]]; do
	((tries-- > 0)) || log_fail "pool did not suspend"
	sleep 1
done

# Dirty every page of the file.  The pages are in the page cache, so the
# stores need nothing from the pool.
log_must mmap_dirty $mnt/file 0xa5

# Each check below that fails is recorded, and the test goes on, so that
# the pool is resumed and the data checked whatever happened.
typeset fails=""
function bad
{
	log_note "FAILED CHECK: $*"
	fails="$fails; $*"
}

# Background writeback starts once the dirty data is over its threshold,
# at the flusher's next periodic wakeup (every 5 seconds by default).  It
# can't write the pages, and must not retry them in a busy loop.
log_must eval "echo 1048576 >$bg_bytes"
sleep 6
typeset -i busy=$(flusher_busy)
log_note "background: ZFS flusher running in $busy of 50 samples"
((busy < 25)) || bad "background writeback spins ($busy of 50 samples)"
restore_bg

# syncfs(2) writes the dirty pages back, which fails, then commits the
# ZIL, which fails with EIO on the suspended pool.
typeset -i rc
sync -f $mnt 2>$err &
spid=$!
if wait_exit $spid 10; then
	wait $spid
	rc=$?
	spid=""
	if ((rc == 0)); then
		bad "syncfs succeeded on a suspended pool"
	elif ! grep -qE "Input/output error|I/O error" $err; then
		bad "syncfs did not fail with EIO: $(<$err)"
	else
		log_note "syncfs failed with EIO while suspended, as expected"
	fi
else
	bad "syncfs did not return on the suspended pool"
fi

# sync(2) returns no error, but must return.  It would only queue behind
# a syncfs(2) that is stuck.
if [[ -z "$spid" ]]; then
	sync &
	spid=$!
	if wait_exit $spid 10; then
		wait $spid
		spid=""
		log_note "sync returned while suspended"
	else
		bad "sync did not return on the suspended pool"
	fi
fi

# fsync(2) of the file: dd writes nothing, but opens the file without
# truncating it and fsyncs it.
dd if=/dev/null of=$mnt/file conv=notrunc,fsync 2>$err &
fpid=$!
if wait_exit $fpid 10; then
	wait $fpid
	rc=$?
	fpid=""
	if ((rc == 0)); then
		bad "fsync succeeded on a suspended pool"
	elif ! grep -qE "Input/output error|I/O error" $err; then
		bad "fsync did not fail with EIO: $(<$err)"
	else
		log_note "fsync failed with EIO while suspended, as expected"
	fi
else
	bad "fsync did not return on the suspended pool"
fi

# The writeback that failed must not be retried in a busy loop.
busy=$(flusher_busy)
log_note "after the sync ops: ZFS flusher running in $busy of 50 samples"
((busy < 25)) || bad "the flusher keeps retrying ($busy of 50 samples)"

# Resume the pool.  The pages are still dirty, and must be written now.
# Sync ops still waiting must return.
log_must zinject -c all
log_must zpool clear $TESTPOOL
for p in $spid $fpid $ddpid; do
	wait $p
done
spid="" fpid="" ddpid=""
log_must check_state $TESTPOOL "" "ONLINE"
log_must sync
log_must zpool export $TESTPOOL
log_must zpool import $TESTPOOL
log_must cmp $exp $mnt/file
log_must dd if=/dev/null of=$mnt/file conv=notrunc,fsync
log_must destroy_pool $TESTPOOL

[[ -z "$fails" ]] || log_fail "${fails#; }"
log_pass "writeback on a suspended failmode=continue pool does not livelock"
