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
. $STF_SUITE/include/blkdev.shlib

#
# DESCRIPTION:
# 'zpool status -v' keeps the error log entry of a damaged block that only
# a snapshot (or a clone of it) still holds, after the live file was
# rewritten, replaced or removed.  It lists the damaged files of that
# snapshot, and the entry leaves the log only once no snapshot or clone
# holds the block any more.
#
# With feature@head_errlog, 'zpool status -v' resolves each entry through
# the snapshots of its dataset and drops the entries it finds in none of
# them.  Those snapshots are walked newest first.  The walk must skip a
# snapshot taken after the block was rewritten rather than stop at it; it
# must check a snapshot taken in the txg that wrote the block, since that
# snapshot holds it; and it must date a rewrite by the txg in which the
# live file got its new block pointer, not by the physical birth of that
# block, which is older for a cloned or deduplicated block.
#
# STRATEGY:
# 1. Create a pool on one file vdev and datasets with files of one block
#    each, and snapshots of them:
#    - fsa, fsb: @old1, then @old2 (a txg later), and a clone of fsb@old1;
#    - fsc: @same, taken in the txg that wrote the files, and its clone
#      csame;
#    - fsp: @same, taken in the txg that wrote the files, and its clone
#      fspc;
#    - fsr: good files g*, then the files f* and @old;
#    - fse, with dedup=on: good files g*, then the files f* and @old.
# 2. Damage every block of the files f* on disk; a scrub logs them all.
# 3. Case A, a rewrite and no newer snapshot: rewrite the files of fsa;
#    'zpool status -v' must keep every entry and list @old2's files.
# 4. Case B: rewrite the files of fsb and take @new1 and @new2.  'zpool
#    status -v' twice, with txgs between: every entry must stay, @old2's
#    files must be listed, and they must still fail to read.  The same
#    with the clone of @old1.
# 5. Case C: remove fsc's files.  Every entry must stay and fsc@same's
#    files must be listed.
# 6. Case D: read csame's files, which logs their errors in csame's log,
#    and rewrite them.  Those entries must stay too: the files of fsc@same,
#    csame's origin, are still damaged.
# 7. Case E: promote fspc and destroy fsp.  fspc's files are still damaged
#    and must still be listed: promoting fspc moves @same and with it the
#    entries of its blocks.
# 8. Case F: replace fsr's files by clones of the good files g*.  Every
#    entry must stay and fsr@old's files must be listed.
# 9. Case G: rewrite fse's files with the content of the good files g*,
#    which deduplicates them to the older blocks.  Every entry must stay
#    and fse@old's files must be listed.
# 10. Destroy fsb@new1 and fsb@new2: every entry stays.  Destroy the
#    clone, fsb@old1 and fsb@old2: the entries of fsb leave the log.
#
# Each case is checked on its own and every failed check is reported.
#

verify_runnable "global"

TESTPOOL2=testpool_errsnap
VDEV=$TEST_BASE_DIR/vdev_errsnap
typeset -r NF=10
typeset -r BS=65536
typeset failures=""

function cleanup
{
	destroy_pool $TESTPOOL2
	rm -f $VDEV
	restore_tunable TXG_TIMEOUT || true
}

log_assert "'zpool status -v' keeps entries that only a snapshot holds"
log_onexit cleanup

function data_errors
{
	typeset n=$(zpool status $TESTPOOL2 | \
	    sed -n 's/^errors: \([0-9][0-9]*\) data errors.*/\1/p')
	if [[ -z "$n" ]]; then
		zpool status $TESTPOOL2 | \
		    grep -q '^errors: No known data errors' && n=0
	fi
	echo ${n:--1}
}

# 'zpool status -v' twice, two txgs after each (dropped entries are
# removed from the log in syncing context).
function status_v
{
	typeset i
	for i in 1 2; do
		log_must eval "zpool status -v $TESTPOOL2 > /dev/null"
		log_must zpool sync $TESTPOOL2
		log_must zpool sync $TESTPOOL2
	done
}

function listed # path-prefix
{
	zpool status -v $TESTPOOL2 | grep -c "$1"
}

function failed # message
{
	log_note "FAILED: $1"
	failures="$failures${failures:+; }$1"
}

# Check that a case kept all entries; carry on from the new count.
function check_count # case
{
	typeset -i got=$(data_errors)
	((got == n)) || failed "$1: $got errors left of $n"
	n=$got
}

function check_listed # case path-prefix
{
	typeset -i got=$(listed "$2")
	((got >= NF)) || failed "$1: $got of $NF files of $2 listed"
}

# Logical and physical birth of the first block of a file.
function l0_birth # dataset file
{
	typeset obj=$(ls -i $2 | awk '{print $1}')
	typeset b=$(zdb -ddddd $1 $obj | \
	    sed -n 's/.* L0 .* B=\([0-9]*\)\/\([0-9]*\) .*/\1 \2/p' | head -1)
	[[ -n "$b" ]] || log_fail "no block birth for $2 in zdb's output"
	echo $b
}

function mnt_of # dataset
{
	get_prop mountpoint $TESTPOOL2/$1
}

function write_files # dataset prefix
{
	typeset mnt=$(mnt_of $1) i
	for i in $(seq $NF); do
		log_must dd if=/dev/urandom of=$mnt/$2$i bs=$BS count=1 \
		    status=none
	done
}

# Create a dataset whose files are written in the txg of its snapshot
# @same.  With a long txg timeout, and no frees pending (they make every
# txg sync at once), the writes and the snapshot share the open txg; check
# that they did, and try again if a sync came between.
function create_same_txg # dataset
{
	typeset try i txg b bi
	typeset -i other
	for try in 1 2 3; do
		log_must zfs create $TESTPOOL2/$1
		log_must zpool wait -t free $TESTPOOL2
		write_files $1 f
		log_must zfs snapshot $TESTPOOL2/$1@same
		txg=$(get_prop createtxg $TESTPOOL2/$1@same)
		b=""
		other=0
		for i in $(seq $NF); do
			bi=$(l0_birth $TESTPOOL2/$1 $(mnt_of $1)/f$i)
			b="$b ${bi#* }"
			[[ ${bi#* } == $txg ]] || ((other++))
		done
		log_note "$1@same: txg $txg, file blocks born:$b"
		((other == 0)) && return 0
		log_must zfs destroy -r $TESTPOOL2/$1
	done
	log_fail "setup: could not write $1's files in the txg of $1@same"
}

# Good files g*, then the files f* and @old, a txg later each.
function create_good_then_old # dataset [zfs create options]
{
	typeset ds=$1
	shift
	log_must zfs create "$@" $TESTPOOL2/$ds
	write_files $ds g
	log_must zpool sync $TESTPOOL2
	write_files $ds f
	log_must zpool sync $TESTPOOL2
	log_must zfs snapshot $TESTPOOL2/$ds@old
	log_must zpool sync $TESTPOOL2
}

# The live file was given a block pointer in a later txg than the one of
# its block (a clone or a dedup hit).
function check_shared_birth # case dataset
{
	typeset mnt=$(mnt_of $2) i b
	for i in $(seq $NF); do
		b=$(l0_birth $TESTPOOL2/$2 $mnt/f$i)
		[[ "$b" == +([0-9])\ +([0-9]) ]] || \
		    log_fail "$1: no block birth for $2/f$i ($b)"
		log_note "$2/f$i: born ${b% *}L/${b#* }P"
		((${b% *} > ${b#* })) || \
		    log_fail "$1: $2/f$i does not share an older block ($b)"
	done
}

log_must save_tunable TXG_TIMEOUT
log_must set_tunable64 TXG_TIMEOUT 600

log_must rm -f $VDEV
log_must truncate -s $MINVDEVSIZE $VDEV
log_must zpool create -O compression=off -O recordsize=$BS $TESTPOOL2 $VDEV
log_must test "$(get_pool_prop feature@head_errlog $TESTPOOL2)" = "active"
log_must test "$(get_pool_prop feature@block_cloning $TESTPOOL2)" != "disabled"

for d in fsa fsb; do
	log_must zfs create $TESTPOOL2/$d
	write_files $d f
	log_must zpool sync $TESTPOOL2
	log_must zfs snapshot $TESTPOOL2/$d@old1
	log_must zpool sync $TESTPOOL2
	log_must zfs snapshot $TESTPOOL2/$d@old2
done
log_must zfs clone $TESTPOOL2/fsb@old1 $TESTPOOL2/clone
create_same_txg fsc
log_must zfs clone $TESTPOOL2/fsc@same $TESTPOOL2/csame
create_same_txg fsp
log_must zfs clone $TESTPOOL2/fsp@same $TESTPOOL2/fspc
log_must restore_tunable TXG_TIMEOUT
create_good_then_old fsr
create_good_then_old fse -o dedup=on

for d in fsa fsb fsc fsp fsr fse; do
	mnt=$(mnt_of $d)
	for i in $(seq $NF); do
		corrupt_blocks_at_level $mnt/f$i 0
	done
done
log_must zpool export $TESTPOOL2
log_must zpool import -d $TEST_BASE_DIR $TESTPOOL2
log_must zpool scrub -w $TESTPOOL2
typeset -i n=$(data_errors)
log_note "a scrub logged $n errors"
((n >= 6 * NF)) || log_fail "setup: only $n errors logged"

#
# Case A: rewrite without a newer snapshot.
#
mnt=$(mnt_of fsa)
for i in $(seq $NF); do
	log_must dd if=/dev/urandom of=$mnt/f$i bs=$BS count=1 conv=notrunc
done
log_must zpool sync $TESTPOOL2
status_v
check_count "A, rewrite, no newer snapshot"
check_listed "A, rewrite, no newer snapshot" "$TESTPOOL2/fsa@old2:"

#
# Case B: rewrite, then newer snapshots.
#
mnt=$(mnt_of fsb)
for i in $(seq $NF); do
	log_must dd if=/dev/urandom of=$mnt/f$i bs=$BS count=1 conv=notrunc
done
log_must zpool sync $TESTPOOL2
for d in fsa fsb; do
	log_must zfs snapshot $TESTPOOL2/$d@new1
	log_must zpool sync $TESTPOOL2
	log_must zfs snapshot $TESTPOOL2/$d@new2
done
status_v
check_count "B, rewrite, newer snapshots"
for d in fsa fsb; do
	check_listed "B, rewrite, newer snapshots" "$TESTPOOL2/$d@old2:"
done
check_listed "B, rewrite, newer snapshots" "$TESTPOOL2/clone/"
for i in $(seq $NF); do
	log_must test -s /$TESTPOOL2/fsb/.zfs/snapshot/old2/f$i
	log_mustnot eval "cat /$TESTPOOL2/fsb/.zfs/snapshot/old2/f$i > /dev/null"
done

#
# Case C: the files are removed; only the snapshot taken in the txg that
# wrote them holds them.
#
log_must rm -f $(mnt_of fsc)/f*
log_must zpool sync $TESTPOOL2
status_v
check_count "C, snapshot in the writing txg, files removed"
check_listed "C, snapshot in the writing txg, files removed" \
    "$TESTPOOL2/fsc@same:"

#
# Case D: the errors of csame's files are logged in csame's log, then the
# files are rewritten.  fsc@same, csame's origin, still holds the blocks.
#
mnt=$(mnt_of csame)
for i in $(seq $NF); do
	log_must test -s $mnt/f$i
	log_mustnot eval "cat $mnt/f$i > /dev/null"
done
log_must zpool sync $TESTPOOL2
n=$(data_errors)
log_note "after reading csame's files: $n errors"
for i in $(seq $NF); do
	log_must dd if=/dev/urandom of=$mnt/f$i bs=$BS count=1 conv=notrunc
done
log_must zpool sync $TESTPOOL2
status_v
check_count "D, clone of a snapshot in the writing txg, rewritten"
check_listed "D, clone of a snapshot in the writing txg, rewritten" \
    "$TESTPOOL2/fsc@same:"

#
# Case E: promote the clone of a snapshot taken in the writing txg, and
# destroy the old origin.  fspc's files are still damaged.
#
log_must zfs promote $TESTPOOL2/fspc
log_must zfs destroy $TESTPOOL2/fsp
log_must zpool sync $TESTPOOL2
status_v
check_count "E, promoted clone of a snapshot in the writing txg"
check_listed "E, promoted clone of a snapshot in the writing txg" \
    "$TESTPOOL2/fspc"
for i in $(seq $NF); do
	log_must test -s $(mnt_of fspc)/f$i
	log_mustnot eval "cat $(mnt_of fspc)/f$i > /dev/null"
done

#
# Case F: the files are replaced by clones of older good files.
#
mnt=$(mnt_of fsr)
for i in $(seq $NF); do
	log_must clonefile -f $mnt/g$i $mnt/f$i 0 0 $BS
done
log_must zpool sync $TESTPOOL2
check_shared_birth "F, files replaced by clones" fsr
status_v
check_count "F, files replaced by clones"
check_listed "F, files replaced by clones" "$TESTPOOL2/fsr@old:"

#
# Case G: the files are rewritten with content that deduplicates to older
# blocks.
#
mnt=$(mnt_of fse)
for i in $(seq $NF); do
	log_must dd if=$mnt/g$i of=$mnt/f$i bs=$BS count=1 conv=notrunc
done
log_must zpool sync $TESTPOOL2
check_shared_birth "G, files deduplicated to older blocks" fse
status_v
check_count "G, files deduplicated to older blocks"
check_listed "G, files deduplicated to older blocks" "$TESTPOOL2/fse@old:"
for i in $(seq $NF); do
	log_must test -s /$TESTPOOL2/fse/.zfs/snapshot/old/f$i
	log_mustnot eval "cat /$TESTPOOL2/fse/.zfs/snapshot/old/f$i > /dev/null"
done

#
# Destroying the newer snapshots changes nothing; destroying everything
# that holds fsb's damaged blocks removes its entries.
#
log_must zfs destroy $TESTPOOL2/fsb@new1
log_must zfs destroy $TESTPOOL2/fsb@new2
status_v
check_count "newer snapshots destroyed"

log_must zfs destroy $TESTPOOL2/clone
log_must zfs destroy $TESTPOOL2/fsb@old1
log_must zfs destroy $TESTPOOL2/fsb@old2
status_v
typeset -i got=$(data_errors)
log_note "after destroying fsb's old snapshots: $got errors left"
((got < n)) || \
    failed "fsb's damaged blocks are gone, but $got of $n errors stay"
((0 == $(listed "$TESTPOOL2/fsb"))) || \
    failed "fsb's entries are still listed after its blocks are gone"
check_listed "after destroying fsb's snapshots" "$TESTPOOL2/fsa@old2:"

[[ -z "$failures" ]] || log_fail "$failures"
log_pass "'zpool status -v' keeps entries that only a snapshot holds"
