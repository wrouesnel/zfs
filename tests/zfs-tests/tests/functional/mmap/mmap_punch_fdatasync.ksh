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
# Punching a hole over a mapped page whose syncing writeback is in flight,
# while the file is written and synced, doesn't deadlock.
#
# Punching a hole takes the range lock and drops the punched pages from the
# page cache, which waits for a page a sync has in flight. On Linux the
# sync's writeback ends only when its zil_commit() has logged the page, and
# that commit first logs the earlier pwrite() of the same block (an indirect
# write), which takes the block's range lock in zfs_get_data(). On FreeBSD,
# msync(MS_SYNC) and fdatasync() write the page with it busy, and
# zfs_putpages() waits for the range lock. Either way the two waited for
# each other for good.
#
# STRATEGY:
# 1. As an unprivileged user, run mmap_punch_fdatasync on a file of one
#    128 KiB block whose first page is mapped: S stores into the page, C and
#    F sync (FreeBSD: F calls msync(MS_SYNC)), P pwrite()s the block's
#    second half and punches a hole over the mapped page, for $SECS seconds.
# 2. It must exit on time with every thread having made progress, and the
#    pool must still sync.
#
# A failing run leaves the file's threads in D state: the test reports the
# failure and skips its cleanup, and the machine needs a reboot.
#

verify_runnable "global"

typeset SECS=30
typeset GROUP=mmpf_grp
typeset USER=mmpf_user
typeset DIR=$TESTDIR/mmpf
typeset OUT=$TEST_BASE_DIR/mmap_punch_fdatasync.out
typeset hung=0

function cleanup
{
	if ((hung)); then
		log_note "deadlocked: not cleaning up"
		return
	fi
	del_user $USER
	del_group $GROUP
	rm -rf $DIR $OUT
}

# Stacks of the helper's threads, for the log.
function dump_state
{
	typeset t
	if is_freebsd; then
		log_note "$(procstat -kk $(pgrep -x mmap_punch_fdatasync))"
		return
	fi
	for t in /proc/[0-9]*/task/[0-9]*; do
		[[ $(cat $t/comm 2>/dev/null) == mmap_punch_fda* ]] ||
		    continue
		log_note "== $t ($(awk '{print $3}' $t/stat))" \
		    "$(cat $t/stack 2>/dev/null)"
	done
}

log_onexit cleanup
log_assert "punching a hole over a page under writeback doesn't deadlock"

log_must add_group $GROUP
log_must add_user $GROUP $USER
log_must mkdir $DIR
log_must chown $USER $DIR

# Run mmap_punch_fdatasync as $USER; fail if it doesn't finish.
function run_one
{
	typeset pid rc
	typeset -i waited=0

	log_note "mmap_punch_fdatasync $* for $SECS s"
	sudo -u $USER env PATH="$PATH" \
	    mmap_punch_fdatasync "$@" $DIR/file $SECS > $OUT 2>&1 &
	pid=$!

	# It prints a line a second for $SECS seconds; allow a minute more.
	while kill -0 $pid 2>/dev/null && ((waited < SECS + 60)); do
		sleep 1
		((waited += 1))
	done

	if kill -0 $pid 2>/dev/null; then
		hung=1
		log_note "last progress: $(tail -n 2 $OUT)"
		dump_state
		log_fail "mmap_punch_fdatasync $* still running after" \
		    "$waited s: deadlocked"
	fi

	wait $pid
	rc=$?
	log_note "$(tail -n 1 $OUT)"
	((rc == 4)) && log_unsupported "can't punch holes on this system"
	log_must test $rc -eq 0
	log_must zpool sync $TESTPOOL
}

run_one

log_pass "punching a hole over a page under writeback doesn't deadlock"
