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

. $STF_SUITE/tests/functional/slog/slog.kshlib

#
# DESCRIPTION:
#	A ZIL commit that finds a write record's data gone or cut short must
#	not log records that rely on the write without the record that made
#	it moot: after a crash, replay must give every file a state it had.
#
#	A commit takes its list of log records first and fetches the data
#	of the write records in it later.  If the file is renamed over,
#	unlinked or truncated in between, the data is gone or cut.  W is
#	such a write, X the record that made it moot, P a record between
#	them that relies on W (a TX_COMMIT, or a rename of the file).
#
# STRATEGY:
#	Each case runs on a fresh pool on a file vdev, with
#	zfs_txg_timeout=3600 so that no txg syncs on its own.  A crash image
#	is a copy of the vdev files; importing it replays the log, and the
#	file must then hold one of the states it had.  Where the module has
#	the zil_commit_omit_wait_count kstat, the case also checks whether
#	the commit waited for W's txg (+) or not (0).
#	X not in the commit (the commit is paused at zil:commit_list while
#	the file changes), wait (+):
#	  g1      write f, fsync f; f renamed over during that fsync
#	  g2      write tmp, rename over f; another file's fsync; f renamed
#	          over again during it (g2big: a 256K write)
#	  unlink  as g2, f unlinked instead
#	  trunc   as g2 with 64K + 8K; f truncated to 32K
#	  cut     64K written over f and fsynced; f truncated to 32K during
#	          the fsync (the write is cut through)
#	  otrunc  as cut, but f rewritten with O_TRUNC and 8K
#	          (g1, cut and otrunc are skipped on FreeBSD, where the fsync
#	          holds the vnode lock the rename or truncate needs)
#	  early   as g2, with a slog and slow writes to the main vdev: the
#	          image is taken before the fsync returns, so a commit that
#	          logged the rename before W's txg synced would show
#	X in the commit after W, P between, wait (+):
#	  status  write tmp, rename over f, again; then another file's fsync
#	  commit  f's fsync queued behind a paused commit, then f renamed over
#	X in the commit after W, no P, no wait (0):
#	  appcut  write 512K, truncate to 100K, fsync
#	  clonein write 64K, clone a block into f over it, truncate to 0, fsync
#	  cut64   write 64K, truncate to 32K, fsync
#	  syncopen     a write past 32K, truncated to 32K while f has a sync
#	               opener, fsync: the sync open makes the write sync first,
#	               so the truncate still follows it
#	  syncopencut  the same with the write over 0-64K (cut through)
#

verify_runnable "global"
verify_inject_points

typeset dir=/$TESTPOOL/$TESTFS
# file vdevs: copying them gives a crash image of the pool
typeset vdev=$VDIR/a
typeset logdev=$VDIR/b
[[ $TEST_BASE_DIR == /?* && -d $TEST_BASE_DIR ]] || \
    log_fail "TEST_BASE_DIR '$TEST_BASE_DIR' isn't a directory"
typeset img=$TEST_BASE_DIR/omitted_write_img
typeset exp=$TEST_BASE_DIR/omitted_write_exp
typeset -i id=0 did=0 pid=0 waits0=0

function cleanup_fs
{
	(( id > 0 )) && zinject -c $id
	(( did > 0 )) && zinject -c $did
	(( pid > 0 )) && wait $pid
	restore_tunable TXG_TIMEOUT
	poolexists $TESTPOOL && destroy_pool $TESTPOOL
	# only this test's own directories under TEST_BASE_DIR
	[[ -d $img && $img == /?*/omitted_write_img ]] && rm -rf $img
	[[ -d $exp && $exp == /?*/omitted_write_exp ]] && rm -rf $exp
	cleanup
}

# The count, or nothing on a module without it.  (kstat() would log_fail
# for a missing stat, and its subshell would run this test's cleanup.)
function waits
{
	if is_freebsd; then
		sysctl -n kstat.zfs.misc.zil.zil_commit_omit_wait_count \
		    2>/dev/null
	else
		awk '$1 == "zil_commit_omit_wait_count" { print $3 }' \
		    /proc/spl/kstat/zfs/zil
	fi
}

function new_pool # [slog]
{
	poolexists $TESTPOOL && destroy_pool $TESTPOOL
	rm -f $img/vdev $img/log
	log_must truncate -s $MINVDEVSIZE $vdev $logdev
	if [[ $1 == slog ]]; then
		log_must zpool create -f $TESTPOOL $vdev log $logdev
	else
		log_must zpool create -f $TESTPOOL $vdev
	fi
	log_must zfs create $TESTPOOL/$TESTFS
	# create the ZIL header and the files, and sync them
	log_must dd if=/dev/urandom of=$dir/f bs=4k count=1 oflag=sync
	log_must cp $dir/f $exp/old
	log_must dd if=/dev/zero of=$dir/g bs=512 count=1 oflag=sync
	log_must sync_pool $TESTPOOL
	waits0=$(waits)
}

# Arm the pause, run "$@" in the background, and wait (zinject -w, through
# wait_inject_point) until the commit it starts is paused.  The pause stops
# every commit on the pool, so the pool is this test's own.
function start_paused # command...
{
	id=$(zinject -q -n zil:commit_list -A pause $TESTPOOL)
	[[ $id == +([0-9]) ]] || log_fail "zinject -n zil:commit_list: $id"
	"$@" &
	pid=$!
	wait_inject_point $id 1 60 || log_fail "no commit reached zil:commit_list"
}

# The commit must still be held (the handler matched, the fsync hasn't
# returned); release it and check that the fsync returns 0.
function release
{
	typeset -i match=$(inject_point_field $id MATCH)
	(( match >= 1 )) || log_fail "zil:commit_list matched $match times"
	kill -0 $pid 2>/dev/null || log_fail "the fsync wasn't held at the point"
	log_must zinject -c $id
	id=0
	wait $pid || log_fail "the fsync failed"
	pid=0
}

# Take the crash image now and import it (replaying the log).
function crash
{
	log_must cp $vdev $img/vdev
	[[ -n "$(zpool status $TESTPOOL | grep -w logs)" ]] && \
	    log_must cp $logdev $img/log
	log_must zpool destroy -f $TESTPOOL
	log_must zpool import -d $img $TESTPOOL
}

# Pass if $dir/f matches one of the expected files, or is absent and
# "absent" is one of them.
function check_f # case expected...
{
	typeset case=$1 e
	shift
	for e in "$@"; do
		if [[ $e == absent ]]; then
			[[ -e $dir/f ]] || { log_note "$case: f absent"; return; }
		elif cmp -s $dir/f $exp/$e; then
			log_note "$case: f is '$e'"
			return
		fi
	done
	log_fail "$case: after replay f ($(wc -c < $dir/f 2>/dev/null) bytes)" \
	    "is none of: $*"
}

# With the kstat: + means the commit waited, 0 that it didn't.
function check_waits # case +|0
{
	typeset v=$(waits)
	# without the kstat (a module without the fix) only the data counts
	[[ $v == +([0-9]) ]] || return
	typeset -i now=$v
	if [[ $2 == + ]]; then
		(( now > waits0 )) || log_fail "$1: the commit didn't wait"
	else
		(( now == waits0 )) || \
		    log_fail "$1: the commit waited $((now - waits0)) times"
	fi
	log_note "$1: waits $((now - waits0))"
}

function fsync_g
{
	dd if=/dev/zero of=$dir/g bs=512 count=1 conv=notrunc,fsync 2>/dev/null
}

function fsync_f
{
	dd if=/dev/null of=$dir/f conv=notrunc,fsync 2>/dev/null
}

log_assert "A commit logs nothing that relies on data it left out."
log_onexit cleanup_fs
log_must setup
log_must save_tunable TXG_TIMEOUT
log_must mkdir -p $img $exp
log_must set_tunable32 TXG_TIMEOUT 3600
log_must dd if=/dev/urandom of=$exp/new bs=4k count=1
log_must dd if=/dev/urandom of=$exp/new2 bs=4k count=1
log_must dd if=/dev/urandom of=$exp/new64 bs=64k count=1
log_must dd if=/dev/urandom of=$exp/new8 bs=8k count=1
log_must dd if=$exp/new64 of=$exp/new64h bs=32k count=1
log_must truncate -s 0 $exp/empty

# ---- X not in the commit: wait ----

# g1: f is renamed over while its own fsync runs; the fsync returns 0, so
# f must have the written data, unless the rename over it is replayed too.
# On FreeBSD the fsync holds f's vnode lock, so a rename over f waits for
# it and this case (and "commit" below) can't happen there.
if is_freebsd; then
	log_note "g1: skipped: a rename over f waits for f's fsync on FreeBSD"
else
	new_pool
	start_paused dd if=$exp/new of=$dir/f bs=4k count=1 conv=notrunc,fsync
	log_must cp $exp/new2 $dir/tmp2
	log_must mv $dir/tmp2 $dir/f
	sleep 1
	release
	crash
	check_f g1 new new2
	check_waits g1 +
fi

# g2 and g2big: f is replaced by a rename (no fsync); another file's fsync
# commits that rename, and f is renamed over again before the commit
# fetches f's data.
for case in g2 g2big; do
	new_pool
	typeset -i blk=4
	[[ $case == g2big ]] && blk=256
	log_must dd if=/dev/urandom of=$exp/b1 bs=1k count=$blk
	log_must dd if=/dev/urandom of=$exp/b2 bs=1k count=$blk
	log_must cp $exp/b1 $dir/tmp
	log_must mv $dir/tmp $dir/f
	start_paused fsync_g
	log_must cp $exp/b2 $dir/tmp2
	log_must mv $dir/tmp2 $dir/f
	sleep 1
	release
	crash
	check_f $case b1 b2
	check_waits $case +
done

# unlink: as g2, but f is unlinked before the commit fetches its data.
new_pool
log_must cp $exp/new $dir/tmp
log_must mv $dir/tmp $dir/f
start_paused fsync_g
log_must rm $dir/f
sleep 1
release
crash
check_f unlink new absent
check_waits unlink +

# trunc: f holds 64K + 8K when it is renamed in; it is truncated to 32K
# before the commit fetches its data, which leaves the second write past
# the end of the file.
new_pool
log_must eval "cat $exp/new64 $exp/new8 > $exp/full"
log_must cp $exp/new64 $dir/tmp
log_must dd if=$exp/new8 of=$dir/tmp bs=8k seek=8 conv=notrunc
log_must mv $dir/tmp $dir/f
start_paused fsync_g
log_must truncate -s 32k $dir/f
sleep 1
release
crash
check_f trunc full new64h
check_waits trunc +

# cut: f's 64K write is fsynced; f is truncated to 32K during the fsync,
# cutting through the write.  The fsync returns 0: f must hold the 64K, or
# the first 32K of it if the truncate is replayed too.
# otrunc: as cut, but f is rewritten with O_TRUNC and 8K.
# On FreeBSD the fsync holds f's vnode lock, so the truncate waits for it
# (as the rename in g1 does); "trunc" cuts through a write there too.
if is_freebsd; then
	log_note "cut, otrunc: skipped: a truncate of f waits for f's fsync" \
	    "on FreeBSD"
else
	new_pool
	start_paused dd if=$exp/new64 of=$dir/f bs=64k count=1 \
	    conv=notrunc,fsync
	log_must truncate -s 32k $dir/f
	sleep 1
	release
	crash
	check_f cut new64 new64h
	check_waits cut +

	new_pool
	start_paused dd if=$exp/new64 of=$dir/f bs=64k count=1 \
	    conv=notrunc,fsync
	log_must dd if=$exp/new8 of=$dir/f bs=8k count=1
	sleep 1
	release
	crash
	check_f otrunc new64 empty new8
	check_waits otrunc +
fi

# early: as g2 on a pool with a slog, with slow writes to the main vdev,
# and the image taken before the fsync returns: a commit that logs the
# rename over f before the replaced file's data is in the pool shows here.
new_pool slog
log_must cp $exp/new $dir/tmp
log_must mv $dir/tmp $dir/f
start_paused fsync_g
log_must cp $exp/new2 $dir/tmp2
log_must mv $dir/tmp2 $dir/f
sleep 1
did=$(zinject -q -d $vdev -D 3000:1 $TESTPOOL)
[[ $did == +([0-9]) ]] || log_fail "zinject -d $vdev -D: $did"
typeset -i match=$(inject_point_field $id MATCH)
(( match >= 1 )) || log_fail "zil:commit_list matched $match times"
log_must zinject -c $id
id=0
sleep 2
log_must cp $logdev $img/log
log_must cp $vdev $img/vdev
kill -0 $pid 2>/dev/null && log_note "early: image taken before the fsync returned"
log_must zinject -c $did
did=0
wait $pid || log_fail "the fsync failed"
pid=0
log_must zpool destroy -f $TESTPOOL
log_must zpool import -d $img $TESTPOOL
check_f early old new new2

# ---- X in the commit after W, with P between: wait ----

# status: f is replaced twice before another file's fsync commits both.
new_pool
log_must cp $exp/new $dir/tmp
log_must mv $dir/tmp $dir/f
log_must cp $exp/new2 $dir/tmp2
log_must mv $dir/tmp2 $dir/f
sleep 1
log_must fsync_g
crash
check_f status new2
check_waits status +

# commit: f's fsync queues its write and its TX_COMMIT behind a paused
# commit; then f is renamed over, which lands after that TX_COMMIT.
if is_freebsd; then
	log_note "commit: skipped: a rename over f waits for f's fsync on FreeBSD"
else
	new_pool
	log_must cp $exp/new $dir/tmp
	log_must mv $dir/tmp $dir/f
	log_must sync_pool $TESTPOOL
	waits0=$(waits)
	start_paused fsync_g
	dd if=$exp/new2 of=$dir/f bs=4k count=1 conv=notrunc,fsync \
	    2>/dev/null &
	typeset -i fpid=$!
	sleep 1
	log_must dd if=/dev/urandom of=$exp/new3 bs=4k count=1
	log_must cp $exp/new3 $dir/tmp3
	log_must mv $dir/tmp3 $dir/f
	sleep 1
	release
	wait $fpid || log_fail "f's fsync failed"
	crash
	check_f commit new2 new3
	check_waits commit +
fi

# ---- X in the commit after W, no P: no wait ----

# appcut: 512K written, truncated to 100K, fsynced: the truncate follows the
# write in the same commit.
new_pool
log_must dd if=/dev/urandom of=$exp/w512 bs=128k count=4
log_must dd if=$exp/w512 of=$exp/w100 bs=100k count=1
log_must dd if=$exp/w512 of=$dir/f bs=128k count=4
log_must truncate -s 100k $dir/f
log_must fsync_f
crash
check_f appcut w100
check_waits appcut 0

# cut64: 64K written, truncated to 32K, fsynced.
new_pool
log_must dd if=$exp/new64 of=$dir/f bs=64k count=1
log_must truncate -s 32k $dir/f
log_must fsync_f
crash
check_f cut64 new64h
check_waits cut64 0

# clonein: f holds 256K; 64K written at 128K, a block cloned into f over
# it, f truncated to 0, fsynced.  A clone doesn't rely on the write, so the
# truncate still makes it moot: no wait.
new_pool
log_must dd if=/dev/urandom of=$dir/donor bs=128k count=1
log_must dd if=/dev/urandom of=$dir/f bs=128k count=2
log_must sync_pool $TESTPOOL
waits0=$(waits)
log_must dd if=$exp/new64 of=$dir/f bs=64k seek=2 count=1 conv=notrunc
if is_linux; then
	log_must clonefile -r $dir/donor $dir/f 0 131072 131072
else
	log_must clonefile -f $dir/donor $dir/f 0 131072 131072
fi
log_must truncate -s 0 $dir/f
log_must fsync_f
crash
check_f clonein empty
check_waits clonein 0

# syncopen and syncopencut: f holds 128K; a write (wholly past 32K, or over
# 0-64K), then a truncate to 32K made while f has a sync opener (dd
# oflag=sync), then an fsync of f.  The sync open makes the pending write
# sync first, so the truncate still follows it in the commit: no wait.  If
# the truncate were logged ahead of the cut write, replay would make f 64K.
new_pool
log_must dd if=/dev/urandom of=$dir/f bs=64k count=2 oflag=sync
log_must dd if=$dir/f of=$exp/old32 bs=32k count=1
log_must sync_pool $TESTPOOL
waits0=$(waits)
log_must dd if=$exp/new64 of=$dir/f bs=64k seek=1 count=1 conv=notrunc
log_must dd if=/dev/null of=$dir/f bs=32k seek=1 count=0 oflag=sync
log_must fsync_f
crash
check_f syncopen old32
check_waits syncopen 0

new_pool
log_must dd if=/dev/urandom of=$dir/f bs=64k count=2 oflag=sync
log_must sync_pool $TESTPOOL
waits0=$(waits)
log_must dd if=$exp/new64 of=$dir/f bs=64k count=1 conv=notrunc
log_must dd if=/dev/null of=$dir/f bs=32k seek=1 count=0 oflag=sync
log_must fsync_f
crash
check_f syncopencut new64h
check_waits syncopencut 0

log_pass "A commit logs nothing that relies on data it left out."
