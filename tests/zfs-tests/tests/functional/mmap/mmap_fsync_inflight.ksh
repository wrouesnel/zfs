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
#	fdatasync(), fsync() and msync(MS_SYNC) on a mapped file must cover a
#	page whose asynchronous writeback (the flusher, or
#	sync_file_range(SYNC_FILE_RANGE_WRITE)) started before the call.  That
#	writeback clears the page's dirty bit and sets writeback before
#	zfs_putpage() assigns its tx, and logs the page only after that.  If
#	the sync call returns 0 in between, a crash loses the store, or, if
#	the tx then fails (EDQUOT), the store is written nowhere.
#	See openzfs/zfs#20195.
#
# STRATEGY:
#	1. Create a pool with a separate log device, write page 0 of a file
#	   with 'A', sync it, and freeze the pool, so that only the intent log
#	   carries what follows.
#	2. Make dmu_tx_assign() wait: slow the main vdev (zinject -D) and
#	   either lower the dirty data limit to 16M or set a refquota just
#	   above the dataset's referenced space.  With the refquota, the
#	   writeback's tx then fails (EDQUOT).
#	3. Store 'B' over page 0 through a shared mapping, start an async
#	   writeback of it, and once it is clean and under writeback, call
#	   the sync function.  When it returns, copy the vdevs: that is the
#	   crash image.
#	4. Import the crash image, which replays the intent log.  Fail if
#	   page 0 holds 'A' although the sync call returned 0.  A sync call
#	   that returns an error has reported the loss, and passes.
#

verify_runnable "global"

typeset NAME=mmap_fsync_inflight
typeset VDIR=$TEST_BASE_DIR/$NAME.$$
typeset POOL=mfi$$
typeset FILE=/$POOL/fs/file
typeset OUT=$TEST_BASE_DIR/$NAME.out.$$

function cleanup
{
	zinject -c all >/dev/null 2>&1
	restore_tunable DIRTY_DATA_MAX
	restore_tunable DELAY_SCALE
	poolexists $POOL && destroy_pool $POOL
	rm -f $VDIR/live/* $VDIR/img/* $OUT
	rmdir $VDIR/live $VDIR/img $VDIR 2>/dev/null
}

#
# try_case MODE SYNC: one attempt.  MODE is "throttle" or "quota", SYNC is
# fdatasync, fsync or msync.  Returns 2 if the async writeback could not be
# caught in dmu_tx_assign() (the helper's setup failed), else 0.
#
function try_case
{
	typeset mode=$1
	typeset sync=$2

	rm -f $VDIR/live/* $VDIR/img/*
	log_must truncate -s 4G $VDIR/live/main
	log_must truncate -s 512M $VDIR/live/slog
	log_must zpool create -f -o ashift=12 -O compression=off \
	    -O atime=off $POOL $VDIR/live/main log $VDIR/live/slog
	log_must zfs create $POOL/fs
	# The fsync also creates the ZIL header, which replay needs.
	log_must $NAME $FILE prep
	sync_pool $POOL
	log_must zpool freeze $POOL

	typeset chunk=1048576
	typeset block_ms=50
	# restore_tunable drops the saved value, so save for each attempt.
	log_must save_tunable DIRTY_DATA_MAX
	log_must save_tunable DELAY_SCALE
	if [[ $mode == "throttle" ]]; then
		log_must set_tunable64 DIRTY_DATA_MAX $((16 * 1024 * 1024))
		# No write delay: a write that blocks waits for the txg.
		log_must set_tunable64 DELAY_SCALE 0
	else
		typeset ref=$(get_prop referenced $POOL/fs)
		log_must zfs set refquota=$((ref + 65536)) $POOL/fs
		chunk=131072
		block_ms=10
	fi
	# Slow txg sync, so that a tx waiting for it waits long.  Every write
	# logged in a frozen pool waits for its txg (zil_lwb_assign()), so
	# keep the txg small.
	log_must zinject -d $VDIR/live/main -D 100:1 $POOL

	# The hook copies the vdevs, then lets the pool catch up.
	typeset hook="cp --sparse=always $VDIR/live/main $VDIR/live/slog"
	hook="$hook $VDIR/img/ && zinject -c all >/dev/null"
	FSGAP_CHUNK=$chunk FSGAP_BLOCK_MS=$block_ms FSGAP_HOOK="$hook" \
	    $NAME $FILE run $sync wait >$OUT 2>&1
	typeset -i rc=$?
	log_note "$(<$OUT)"
	log_must zinject -c all
	log_must restore_tunable DIRTY_DATA_MAX
	log_must restore_tunable DELAY_SCALE
	if (( rc == 2 )); then
		log_must zpool destroy -f $POOL
		return 2
	fi

	log_must zpool export $POOL
	log_must zpool import -f -d $VDIR/img $POOL
	$NAME $FILE check B
	typeset -i crc=$?
	log_must zpool destroy -f $POOL

	if (( crc == 0 )); then
		log_note "$mode $sync: the crash image holds the store"
	elif (( rc == 3 )); then
		log_note "$mode $sync: the store is lost, but $sync failed"
	else
		log_fail "$mode $sync returned 0, but the crash image" \
		    "does not hold the store"
	fi
	return 0
}

function run_case
{
	typeset -i try

	log_note "case: $1 $2"
	for try in 1 2 3; do
		try_case $1 $2 && return
	done
	log_fail "$1 $2: the async writeback never waited in dmu_tx_assign()"
}

log_assert "A sync call covers a page under async writeback"
log_onexit cleanup

log_must mkdir -p $VDIR/live $VDIR/img

run_case throttle fdatasync
run_case throttle fsync
run_case throttle msync
run_case quota fdatasync

log_pass "A sync call covers a page under async writeback"
