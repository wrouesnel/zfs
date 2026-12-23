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
# Copyright (c) 2026, Will Rouesnel <wrouesnel@wrouesnel.com>
#

#
# DESCRIPTION:
#	The on-disk ZIL header must not outlive the log blocks of a crashed
#	ZIL when they are freed in the pass that also restarts the ZIL.
#
#	A ZIL that crashes while txg S syncs restarts after S+3, and frees
#	a log block once the last txg the block depends on has synced. So
#	the restart pass frees the blocks that depend on S+2, the newest
#	txg there can be. A log block comes to depend on S+2, without the
#	file system being dirty in it, when a log record of a write in S
#	needs its own copy of the data because S is already syncing
#	(dmu_sync_late_arrival()).
#
# STRATEGY:
#	1. Create a file system whose on-disk ZIL header points at the
#	   log chain's next block, and overwrite the $NREC blocks of a
#	   file, without a sync, so that a later fsync logs each as an
#	   indirect write.
#	2. Delay writes to the vdev and sync: txg S is syncing.
#	3. Truncate a file that has many indirect blocks in another file
#	   system. This fills S+1 with frees, so the truncate opens S+2.
#	4. fsync the first file. All its records go to one log block. The
#	   first ones write their data in S+2, and reserve space for it
#	   until the delayed writes are done, until that takes the file
#	   system over its quota. The next record then has to wait for S.
#	5. Make the delayed writes and the probes fail. The pool suspends,
#	   so the wait fails and crashes the ZIL. The log block depends on
#	   S+2 and was not issued, so the file system is dirty in S only.
#	6. Resume the pool and let a few txgs sync, so that the crashed ZIL
#	   frees its log block and restarts. Don't touch the file system.
#	7. Check the pool with zdb -b: no log block may be referenced by the
#	   on-disk header and free in the space maps.
#	8. Do the same with an encrypted file system, which needs its key
#	   to write the zeroed header.
#

. $STF_SUITE/include/libtest.shlib
. $STF_SUITE/tests/functional/failmode/failmode.kshlib

verify_runnable "global"

typeset desc="the ZIL header outlives no log block freed as the ZIL restarts"

log_assert $desc
log_onexit cleanup

typeset -r vdev="$TEST_BASE_DIR/zil_crash_restart.vdev"
typeset -r PASSPHRASE="password"
typeset -r NREC=8
typeset -r datafile="/$TESTPOOL/$TESTFS/datafile"
typeset -r bigfile="/$TESTPOOL/$TESTFS1/bigfile"

# The space reserved for a write is its worst case, this much per byte.
typeset -ri inflation=$(get_tunable SPA_ASIZE_INFLATION)
typeset -ri recres=$((1048576 * inflation))

# A truncate stops adding frees to a txg once it has this many L1 blocks, of
# 128K each, and frees at most 256 at once.
typeset -ri nl1=$(($(get_tunable DIRTY_DATA_MAX) / 100 * \
    $(get_tunable PER_TXG_DIRTY_FREES_PERCENT) / 131072 + 512))

# The truncated file's L1 blocks count as space to be written, so a small
# pool would be too full for any other write. Use a sparse file.
typeset -r vdevsize=$((4 * 1024 ** 3 + nl1 * 131072 * inflation))

typeset wedged=""

function cleanup
{
	if [[ -n $wedged ]]; then
		log_note "txgs are stuck, not cleaning up"
		return
	fi
	failmode_sync_cleanup
	rm -f $vdev
}

# Sync $1 txgs, but don't wait forever if the sync thread died. The txgs
# with the truncate's frees can take more than a minute on a busy system.
function sync_txgs
{
	typeset -i i tries pid

	for ((i = 0; i < $1; i++)); do
		zpool sync $TESTPOOL &
		pid=$!
		tries=300
		while kill -0 $pid 2>/dev/null; do
			if ((tries-- == 0)); then
				wedged=yes
				log_fail "txgs stopped syncing after the crash"
			fi
			sleep 1
		done
		wait $pid || log_fail "zpool sync failed"
	done
}

# Wait until the command in $2 succeeds, for up to 60 seconds.
function wait_until # description command
{
	typeset -i tries=600

	log_note "waiting until $1"
	until eval "$2"; do
		((tries-- > 0)) || log_fail "timed out waiting until $1"
		sleep 0.1
	done
}

function open_txg
{
	kstat_pool $TESTPOOL txgs | awk '$1 ~ /^[0-9]+$/ {t = $1} END {print t}'
}

function syncing_txg
{
	kstat_pool $TESTPOOL txgs | awk '$3 == "S" {t = $1} END {print t + 0}'
}

function crash_restart # zfs create options
{
	typeset -i i s used indirect quota_waits crashes delay_id written
	typeset fsync_pid trunc_pid sync_pid

	log_must truncate -s 0 $vdev
	log_must truncate -s $vdevsize $vdev
	log_must zpool create -f -o failmode=continue $TESTPOOL $vdev
	log_must zfs create -o compression=off -o recordsize=512 \
	    $TESTPOOL/$TESTFS1
	log_must eval "echo $PASSPHRASE | zfs create $* -o compression=off \
	    -o recordsize=1m -o logbias=throughput $TESTPOOL/$TESTFS"

	# one 512-byte block under each L1 block
	log_must stride_dd -i /dev/zero -o $bigfile -b 512 -c $nl1 -s 1024

	# start the ZIL chain, then let the header with its next block reach
	# the disk
	log_must dd if=/dev/urandom of=$datafile bs=1024k count=$NREC conv=fsync
	for i in {1..4}; do
		sync_pool $TESTPOOL
	done
	log_must eval "zdb -iv $TESTPOOL/$TESTFS | grep -q 'ZIL header'"

	# Room for the writes in S, and for about 4 of the $NREC copies.  The
	# exact number depends on the metadata that is dirty in S.
	used=$(get_prop used $TESTPOOL/$TESTFS)
	log_must zfs set quota=$((used + (NREC + 4) * recres)) \
	    $TESTPOOL/$TESTFS
	sync_pool $TESTPOOL

	indirect=$(kstat zil.zil_itx_indirect_count)
	quota_waits=$(kstat dmu_tx.dmu_tx_quota)
	crashes=$(kstat zil.zil_commit_error_count)

	# S: the writes, then a sync that the delayed writes keep going
	log_must dd if=/dev/urandom of=$datafile bs=1024k count=$NREC \
	    conv=notrunc
	delay_id=$(zinject -q -d $vdev -D 10000:256 -T write $TESTPOOL)
	((delay_id > 0)) || log_fail "couldn't delay writes"
	zpool sync $TESTPOOL &
	sync_pid=$!
	wait_until "a txg syncs" '(($(syncing_txg) > 0))'
	s=$(syncing_txg)

	# S+1: the frees that open S+2
	truncate -s 0 $bigfile &
	trunc_pid=$!
	wait_until "txg $((s + 2)) is open" "((\$(open_txg) == $s + 2))"

	# log blocks for the writes in S
	dd if=/dev/null of=$datafile conv=notrunc,fsync &
	fsync_pid=$!
	wait_until "the quota stops a record's write" \
	    "((\$(kstat dmu_tx.dmu_tx_quota) > $quota_waits))"

	# all of this has to happen before the delayed writes are done
	log_must zinject -d $vdev -e io -T write $TESTPOOL
	log_must zinject -d $vdev -e nxio -T probe $TESTPOOL
	log_must zinject -c $delay_id
	log_must test $(syncing_txg) -eq $s
	log_must test $(open_txg) -eq $((s + 2))
	indirect=$(($(kstat zil.zil_itx_indirect_count) - indirect))
	log_note "txg $s syncs, $((s + 2)) is open, record $indirect waits"
	log_must test $indirect -ge 2
	log_must test $indirect -le $NREC

	wait_until "the pool suspends" \
	    '[[ $(kstat_pool $TESTPOOL state) == "SUSPENDED" ]]'
	wait_until "the ZIL crashes" \
	    "((\$(kstat zil.zil_commit_error_count) > $crashes))"
	log_must test $(syncing_txg) -eq $s

	log_must zinject -c all
	log_must zpool clear $TESTPOOL
	wait $fsync_pid && log_fail "fsync succeeded on a suspended pool"
	# let the crashed ZIL free its log block and restart
	sync_txgs 6

	wait $trunc_pid
	wait $sync_pid

	written=$(zdb -dddd $TESTPOOL/$TESTFS 0 |
	    sed -n 's/.*rootbp .* birth=\([0-9]*\)L.*/\1/p' | head -1)
	log_note "the file system was last written in txg $written"

	if zdb -b $TESTPOOL; then
		# The restart pass runs after S+3 and frees in S+4. Nothing
		# else writes the file system then, so this shows that the
		# header was written for that pass.
		log_must test $written -eq $((s + 4))

		log_must zfs destroy $TESTPOOL/$TESTFS
		for i in {1..4}; do
			sync_pool $TESTPOOL
		done
		log_must zdb -b $TESTPOOL
	else
		log_note "zdb -b found errors"
		failed="$failed ${*:-plain}"
	fi

	log_must zpool destroy $TESTPOOL
}

typeset failed=""

log_note "unencrypted file system"
crash_restart

log_note "encrypted file system"
crash_restart -o encryption=on -o keyformat=passphrase

[[ -z $failed ]] || log_fail "stale ZIL header with:$failed"

log_pass $desc
