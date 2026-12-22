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
. $STF_SUITE/tests/functional/cli_root/zpool_scrub/zpool_scrub.cfg

#
# DESCRIPTION:
#	An error scrub that needs more than one txg checks every block in
#	the error log, and the error log afterwards holds exactly the blocks
#	that still fail.  Blocks it doesn't read stay in the error log.
#
# STRATEGY:
#	1. On a pool with head_errlog, create two datasets with files of a
#	   known number of blocks, and a snapshot of the first, so the error
#	   log has more than one head dataset and blocks shared with a
#	   snapshot.
#	2. Inject checksum errors into both files and read them, so every
#	   block is in the error log.
#	3. With zfs_scrub_error_blocks_per_txg lowered, run an error scrub
#	   with the injection still active.  It must examine every block
#	   (each head block, plus its snapshot copy), span several txgs, and
#	   leave every block in the error log.
#	4. Clear the injection and run the error scrub again.  It must
#	   examine every block and empty the error log.
#	5. With the default block limit, delay every read so that the per-txg
#	   time limit stops each txg.  The error scrub must span several txgs,
#	   examine every block and keep every error.
#	6. With zfs_scrub_error_blocks_per_txg=0 (no block limit), the error
#	   scrub must not stop after every entry.
#	7. On a second pool, damage every block of a file on disk.  Pause an
#	   error scrub part way and resume it: it must go on where it
#	   stopped (every block examined exactly once) and keep every error.
#	8. Promote a clone of the damaged file's dataset while an error
#	   scrub runs (the entries move to the clone's error log): every
#	   error must still be in the error log, and a scrub must find the
#	   same errors.
#	9. Damage the blocks of a file held by two snapshots and a clone of
#	   the older one, rewrite the file and take two newer snapshots: the
#	   error scrub must read the older snapshots' copies and keep every
#	   error.
#	10. Damage the blocks of a file whose snapshot was taken in the txg
#	   that wrote it, and remove the file: the error scrub must read the
#	   snapshot's copies and keep every error.
#	11. Damage the blocks of a file held by a snapshot and replace the
#	   file by a clone of an older good file (its blocks are older than
#	   the snapshot): the error scrub must keep every error.
#	12. The same, with dedup=on and the file rewritten with the content
#	   of the older good file, which deduplicates to its blocks.
#	Cases 9 to 12 are checked and reported on their own.
#

verify_runnable "global"

typeset -r NA=64	# blocks in the file on fsA (which has a snapshot)
typeset -r NT=8		# blocks of the files that must be written in one txg
typeset -r NB=128	# blocks in the file on fsB
typeset -r NP=96	# blocks of the file damaged on disk ($POOL2)
typeset -r LIMIT=16	# lowered zfs_scrub_error_blocks_per_txg
typeset -r BS=65536
typeset -r POOL2=${TESTPOOL}_es
typeset -r VDEV2=$TEST_BASE_DIR/vdev_es_multi_txg

function cleanup
{
	zinject -c all >/dev/null 2>&1
	restore_tunable SCRUB_ERROR_BLOCKS_PER_TXG
	restore_tunable TXG_TIMEOUT >/dev/null 2>&1
	datasetexists $TESTPOOL/fsA && destroy_dataset $TESTPOOL/fsA -r
	datasetexists $TESTPOOL/fsB && destroy_dataset $TESTPOOL/fsB -r
	poolexists $POOL2 && destroy_pool $POOL2
	rm -f $VDEV2
	# Clear the error log this test left on $TESTPOOL.
	zpool scrub -w $TESTPOOL >/dev/null 2>&1
	zpool scrub -w $TESTPOOL >/dev/null 2>&1
}

log_onexit cleanup

function data_errors # pool
{
	typeset n=$(zpool status $1 | \
	    sed -n 's/^errors: \([0-9][0-9]*\) data errors.*/\1/p')
	if [[ -z "$n" ]]; then
		zpool status $1 | grep -q '^errors: No known data errors' && n=0
	fi
	echo ${n:--1}
}

function error_blocks_scrubbed # pool
{
	typeset n=$(zpool status $1 | \
	    sed -n 's/.*scrubbed \([0-9][0-9]*\) error blocks.*/\1/p')
	echo ${n:--1}
}

# The blocks an error scrub in progress or paused has examined so far.
function error_blocks_issued # pool
{
	typeset n=$(zpool status $1 | \
	    sed -n 's/.*issued I\/O for \([0-9][0-9]*\) error blocks.*/\1/p')
	echo ${n:--1}
}

# The logical and physical births of the level 0 blocks of a file, one
# "L P" line per block.
function l0_births # dataset file
{
	typeset obj=$(ls -i $2 | awk '{print $1}')
	zdb -ddddd $1 $obj | \
	    sed -n 's/.* L0 .* B=\([0-9]*\)\/\([0-9]*\) .*/\1 \2/p'
}

typeset failures=""
function failed # message
{
	log_note "FAILED: $1"
	failures="$failures${failures:+; }$1"
}

function history_txg # pool event
{
	zpool history -i $1 | grep "\] $2" | tail -1 | \
	    sed -n 's/.*\[txg:\([0-9][0-9]*\)\].*/\1/p'
}

#
# Read every block of a file once, with checksum errors injected, and
# set $added to how many errors the error log of the pool gained.  Each
# block is expected to be added; a few may not be (a read can be
# satisfied before the injection takes effect), so the caller works
# from this count.
#
function add_errors # pool file
{
	typeset pool=$1 f=$2
	typeset -i b nblocks=$(($(wc -c < $f) / BS))
	typeset -i before=$(data_errors $pool) n=-1 last=-2 i

	log_must zinject -t data -e checksum -f 100 -am $f
	# One read per block: a single dd over the file can skip blocks
	# after a read error.
	for ((b = 0; b < nblocks; b++)); do
		dd if=$f of=/dev/null bs=$BS skip=$b count=1 >/dev/null 2>&1
	done
	# Reads that prefetch started may still be failing; sync until the
	# count is stable.
	for ((i = 0; i < 10 && n != last; i++)); do
		last=$n
		sync_pool $pool
		n=$(data_errors $pool)
	done
	((n - before >= nblocks / 2)) || \
	    log_fail "setup: $f added $((n - before)) of $nblocks blocks" \
	    "to the error log"
	added=$((n - before))
}

#
# Force txgs until the error scrub of the pool ends, then one more.
# Fail if it is still running after many txgs.
#
function drive_error_scrub # pool
{
	typeset pool=$1 i

	for ((i = 0; i < 400; i++)); do
		is_pool_error_scrubbing $pool || break
		log_must zpool sync $pool
	done
	is_pool_error_scrubbing $pool && \
	    log_fail "error scrub of $pool still running after $i txgs"
	log_must zpool sync $pool
	zpool status $pool | grep -q 'scrubbed .* error blocks' || \
	    log_fail "error scrub of $pool did not finish: " \
	    "$(zpool status $pool | grep scrub:)"
}

function error_scrub # pool
{
	log_must zpool scrub -e $1
	drive_error_scrub $1
}

#
# Check the result of an error scrub: the number of blocks it examined,
# the errors left in the error log, and, if mintxgs is not 0, that it
# spanned at least that many txgs.
#
function check_error_scrub # pool examined errors mintxgs what
{
	typeset pool=$1 examined=$2 errors=$3 mintxgs=$4 what=$5
	typeset got=$(error_blocks_scrubbed $pool)
	typeset left=$(data_errors $pool)
	typeset t0=$(history_txg $pool "error scrub setup")
	typeset t1=$(history_txg $pool "error scrub done")

	log_note "$what: examined $got of $examined, $left errors left" \
	    "(expected $errors), txgs $t0..$t1"
	[[ $got -eq $examined ]] || \
	    log_fail "$what: error scrub examined $got blocks, expected" \
	    "$examined"
	[[ $left -eq $errors ]] || \
	    log_fail "$what: $left errors left in the error log, expected" \
	    "$errors"
	[[ -n "$t0" && -n "$t1" ]] || \
	    log_fail "$what: no error scrub setup/done in history"
	((t1 - t0 >= mintxgs)) || \
	    log_fail "$what: error scrub spanned txgs $t0..$t1," \
	    "expected at least $mintxgs txgs"
	span=$((t1 - t0))
}

log_assert "An error scrub spanning several txgs checks every error block."

log_must save_tunable SCRUB_ERROR_BLOCKS_PER_TXG

#
# Pool with head_errlog: two head datasets, one with a snapshot.
#
log_must zfs create -o recordsize=$BS -o compression=off $TESTPOOL/fsA
log_must zfs create -o recordsize=$BS -o compression=off $TESTPOOL/fsB
fileA=$(get_prop mountpoint $TESTPOOL/fsA)/file
fileB=$(get_prop mountpoint $TESTPOOL/fsB)/file
log_must dd if=/dev/urandom of=$fileA bs=$BS count=$NA
log_must dd if=/dev/urandom of=$fileB bs=$BS count=$NB
sync_pool $TESTPOOL
log_must zfs snapshot $TESTPOOL/fsA@snap
log_must eval "zpool get -H -o value feature@head_errlog $TESTPOOL | \
    grep -Eq 'enabled|active'"

typeset -i added ea eb span
add_errors $TESTPOOL $fileA
ea=$added
add_errors $TESTPOOL $fileB
eb=$added
# Each error block of fileA is examined in fsA and in fsA@snap.
typeset -i examined=$((2 * ea + eb))
typeset -i mintxgs=$((examined / (LIMIT + 1) - 1))
log_note "error log: $ea blocks of fileA, $eb of fileB"

log_must set_tunable32 SCRUB_ERROR_BLOCKS_PER_TXG $LIMIT
error_scrub $TESTPOOL
check_error_scrub $TESTPOOL $examined $((ea + eb)) $mintxgs \
    "block limit, errors persist"

log_must zinject -c all
error_scrub $TESTPOOL
check_error_scrub $TESTPOOL $examined 0 $mintxgs \
    "block limit, errors cleared"

#
# Default block limit; the per-txg time limit stops each txg instead
# (a txg waiter and more than zfs_scrub_min_time_ms of reads).
#
log_must restore_tunable SCRUB_ERROR_BLOCKS_PER_TXG
log_must save_tunable SCRUB_ERROR_BLOCKS_PER_TXG
add_errors $TESTPOOL $fileA
ea=$added
add_errors $TESTPOOL $fileB
eb=$added
examined=$((2 * ea + eb))
log_note "error log: $ea blocks of fileA, $eb of fileB"
for d in $DISK1 $DISK2; do
	log_must zinject -d $d -D 20:1 $TESTPOOL
done
error_scrub $TESTPOOL
log_must zinject -c all
check_error_scrub $TESTPOOL $examined $((ea + eb)) 3 \
    "time limit, errors persist"
error_scrub $TESTPOOL
check_error_scrub $TESTPOOL $examined 0 0 "time limit, cleared"

#
# zfs_scrub_error_blocks_per_txg=0 means no block limit.
#
add_errors $TESTPOOL $fileA
ea=$added
add_errors $TESTPOOL $fileB
eb=$added
examined=$((2 * ea + eb))
log_must zinject -c all
log_must set_tunable32 SCRUB_ERROR_BLOCKS_PER_TXG 0
error_scrub $TESTPOOL
check_error_scrub $TESTPOOL $examined 0 0 "no block limit"
((span < examined / 4)) || \
    log_fail "no block limit: the error scrub took $span txgs for" \
    "$examined blocks"
log_must set_tunable32 SCRUB_ERROR_BLOCKS_PER_TXG $LIMIT

#
# A second pool on one file vdev, with every block of a file damaged on
# disk, so the errors don't depend on which dataset reads the block.
#
log_must truncate -s $MINVDEVSIZE $VDEV2
log_must zpool create -f -O recordsize=$BS -O compression=off \
    $POOL2 $VDEV2
log_must zfs create $POOL2/fsP
fileP=$(get_prop mountpoint $POOL2/fsP)/file
log_must dd if=/dev/urandom of=$fileP bs=$BS count=$NP
sync_pool $POOL2
log_must zfs snapshot $POOL2/fsP@s
corrupt_blocks_at_level $fileP 0
log_must zpool export $POOL2
log_must zpool import -d $TEST_BASE_DIR $POOL2
log_must zpool scrub -w $POOL2
typeset -i np=$(data_errors $POOL2)
log_note "$POOL2: a scrub found $np damaged blocks"
((np >= NP)) || log_fail "setup: only $np errors on $POOL2"
# Each damaged block is examined in fsP and in fsP@s.
typeset -i examinedp=$((2 * np))

#
# Two datasets whose error log entries have the same name (the same
# object, written in the same txg): fsX's blocks read clean, fsY's are
# damaged on disk.  Clearing fsX's entries must not drop fsY's.
#
# With a long txg timeout, and no frees pending (they make every txg
# sync at once), both files are written in the same txg; check that they
# were, and try again if a sync came between.
log_must save_tunable TXG_TIMEOUT
log_must set_tunable64 TXG_TIMEOUT 600
for try in 1 2 3; do
	log_must zfs create $POOL2/fsX
	log_must zfs create $POOL2/fsY
	fileX=$(get_prop mountpoint $POOL2/fsX)/file
	fileY=$(get_prop mountpoint $POOL2/fsY)/file
	log_must zpool wait -t free $POOL2
	log_must dd if=/dev/urandom of=$fileX bs=$BS count=$NT
	log_must dd if=/dev/urandom of=$fileY bs=$BS count=$NT
	sync_pool $POOL2
	[[ $(ls -i $fileX | awk '{print $1}') == \
	    $(ls -i $fileY | awk '{print $1}') ]] || \
	    log_fail "setup: fileX and fileY have different object numbers"
	bx=$(l0_births $POOL2/fsX $fileX | sort -u)
	by=$(l0_births $POOL2/fsY $fileY | sort -u)
	log_note "twins: fileX blocks born $bx, fileY $by"
	[[ -n "$bx" && "$bx" == "$by" && $(echo "$bx" | wc -l) -eq 1 ]] && break
	log_must zfs destroy $POOL2/fsX
	log_must zfs destroy $POOL2/fsY
done
[[ -n "$bx" && "$bx" == "$by" ]] || \
    log_fail "setup: fileX and fileY were not written in the same txg"
log_must restore_tunable TXG_TIMEOUT
corrupt_blocks_at_level $fileY 0
log_must zpool export $POOL2
log_must zpool import -d $TEST_BASE_DIR $POOL2
log_must zpool scrub -w $POOL2
typeset -i ny=$(data_errors $POOL2)
add_errors $POOL2 $fileX
typeset -i nx=$added
log_must zinject -c all
log_note "twins: $nx entries of fsX (clean), $((ny - np)) of fsY (damaged)"
error_scrub $POOL2
typeset -i leftt=$(data_errors $POOL2)
((leftt == ny)) || \
    log_fail "twins: $leftt errors left, expected $ny (fsX cleared," \
    "fsY and fsP kept)"
log_must zfs destroy $POOL2/fsX
log_must zfs destroy $POOL2/fsY
log_must zpool scrub -w $POOL2
log_must zpool scrub -w $POOL2
((np == $(data_errors $POOL2))) || \
    log_fail "setup: $(data_errors $POOL2) errors on $POOL2, expected $np"

#
# Pause part way, and resume.
#
log_must zpool scrub -e $POOL2
log_must zpool sync $POOL2
log_must zpool sync $POOL2
log_must zpool scrub -p $POOL2
log_must is_pool_error_scrub_paused $POOL2
typeset -i before=$(error_blocks_issued $POOL2)
log_must zpool sync $POOL2
log_must zpool sync $POOL2
typeset -i after=$(error_blocks_issued $POOL2)
log_note "paused after $before of $examinedp blocks"
((before > 0 && before < examinedp)) || \
    log_fail "pause: $before of $examinedp blocks examined when paused"
((after == before)) || \
    log_fail "pause: $after blocks examined while paused, was $before"
log_must zpool scrub -e $POOL2
drive_error_scrub $POOL2
check_error_scrub $POOL2 $examinedp $np 0 "pause and resume"

#
# Promote a clone while an error scrub runs.
#
log_must zfs clone $POOL2/fsP@s $POOL2/fsC
log_must zpool scrub -e $POOL2
log_must zpool sync $POOL2
log_must zfs promote $POOL2/fsC
drive_error_scrub $POOL2
typeset -i leftp=$(data_errors $POOL2)
log_note "promote: $leftp of $np errors left after the error scrub"
((leftp == np)) || \
    log_fail "promote: $leftp errors left in the error log, expected $np"
log_must zpool scrub -w $POOL2
leftp=$(data_errors $POOL2)
((leftp == np)) || \
    log_fail "promote: a scrub found $leftp errors, expected $np"

#
# A rewritten file whose old blocks only older snapshots (and a clone)
# hold, with newer snapshots on top.
#
log_must zfs create $POOL2/fsR
fileR=$(get_prop mountpoint $POOL2/fsR)/file
log_must dd if=/dev/urandom of=$fileR bs=$BS count=$NA
sync_pool $POOL2
log_must zfs snapshot $POOL2/fsR@o1
sync_pool $POOL2
log_must zfs snapshot $POOL2/fsR@o2
log_must zfs clone $POOL2/fsR@o1 $POOL2/fsRc
corrupt_blocks_at_level $fileR 0
log_must zpool export $POOL2
log_must zpool import -d $TEST_BASE_DIR $POOL2
log_must zpool scrub -w $POOL2
typeset -i nr=$(data_errors $POOL2)
log_must dd if=/dev/urandom of=$fileR bs=$BS count=$NA conv=notrunc
sync_pool $POOL2
log_must zfs snapshot $POOL2/fsR@n1
sync_pool $POOL2
log_must zfs snapshot $POOL2/fsR@n2
sync_pool $POOL2
error_scrub $POOL2
typeset -i leftr=$(data_errors $POOL2)
log_note "rewritten, newer snapshots: $leftr of $nr errors left"
((leftr == nr)) || \
    failed "rewritten, newer snapshots: $leftr errors left, expected $nr"
log_mustnot eval "cat $(get_prop mountpoint $POOL2/fsR)/.zfs/snapshot/o2/file \
    > /dev/null"

#
# fsS: a snapshot taken in the txg that wrote the file.  With a long txg
# timeout and no frees pending the writes and the snapshot share the open
# txg; check that they did, and try again if a sync came between.
#
log_must save_tunable TXG_TIMEOUT
log_must set_tunable64 TXG_TIMEOUT 600
for try in 1 2 3; do
	log_must zfs create $POOL2/fsS
	fileS=$(get_prop mountpoint $POOL2/fsS)/file
	log_must zpool wait -t free $POOL2
	log_must dd if=/dev/urandom of=$fileS bs=$BS count=$NT
	log_must zfs snapshot $POOL2/fsS@same
	txg=$(get_prop createtxg $POOL2/fsS@same)
	other=$(l0_births $POOL2/fsS $fileS | \
	    awk -v t=$txg '$2 == t { n++ } END { print NR - n }')
	nb=$(l0_births $POOL2/fsS $fileS | wc -l)
	((nb == NT)) || log_fail "setup: zdb shows $nb blocks of fileS"
	log_note "fsS@same: txg $txg, $other blocks born in another txg"
	((other == 0)) && break
	log_must zfs destroy -r $POOL2/fsS
done
((other == 0)) || log_fail "setup: could not write fileS in fsS@same's txg"
log_must restore_tunable TXG_TIMEOUT

#
# fsF and fsD (dedup=on): a good file, then the file and @old, a txg
# later each.
#
for d in fsF fsD; do
	if [[ $d == fsD ]]; then
		log_must zfs create -o dedup=on $POOL2/$d
	else
		log_must zfs create $POOL2/$d
	fi
	m=$(get_prop mountpoint $POOL2/$d)
	log_must dd if=/dev/urandom of=$m/good bs=$BS count=$NA
	sync_pool $POOL2
	log_must dd if=/dev/urandom of=$m/file bs=$BS count=$NA
	sync_pool $POOL2
	log_must zfs snapshot $POOL2/$d@old
done
sync_pool $POOL2
for f in $fileS $(get_prop mountpoint $POOL2/fsF)/file \
    $(get_prop mountpoint $POOL2/fsD)/file; do
	corrupt_blocks_at_level $f 0
done
log_must zpool export $POOL2
log_must zpool import -d $TEST_BASE_DIR $POOL2
log_must zpool scrub -w $POOL2
typeset -i ns=$(data_errors $POOL2)
log_note "fsS, fsF, fsD damaged: a scrub found $ns errors"
((ns >= nr + NT + 2 * NA)) || log_fail "setup: only $ns errors on $POOL2"

# The file's blocks now share older blocks (a clone or a dedup hit).
function check_shared # what dataset file
{
	typeset -i nb=$(l0_births $2 $3 | wc -l)
	typeset -i n=$(l0_births $2 $3 | awk '$1 <= $2' | wc -l)
	((nb == NA)) || log_fail "$1: zdb shows $nb blocks of $3"
	((n == 0)) || log_fail "$1: $n blocks of $3 share no older block"
}

function check_kept # what snapshot-file
{
	typeset -i left=$(data_errors $POOL2)
	log_note "$1: $left of $ns errors left"
	((left == ns)) || failed "$1: $left errors left, expected $ns"
	ns=$left
	log_mustnot eval "cat $2 > /dev/null"
}

log_must rm $fileS
sync_pool $POOL2
error_scrub $POOL2
check_kept "snapshot in the writing txg, file removed" \
    $(get_prop mountpoint $POOL2/fsS)/.zfs/snapshot/same/file

m=$(get_prop mountpoint $POOL2/fsF)
log_must clonefile -f $m/good $m/file 0 0 $((NA * BS))
sync_pool $POOL2
check_shared "file replaced by a clone" $POOL2/fsF $m/file
error_scrub $POOL2
check_kept "file replaced by a clone" $m/.zfs/snapshot/old/file

m=$(get_prop mountpoint $POOL2/fsD)
log_must dd if=$m/good of=$m/file bs=$BS count=$NA conv=notrunc
sync_pool $POOL2
check_shared "file deduplicated to older blocks" $POOL2/fsD $m/file
error_scrub $POOL2
check_kept "file deduplicated to older blocks" $m/.zfs/snapshot/old/file

[[ -z "$failures" ]] || log_fail "$failures"

log_pass "An error scrub spanning several txgs checks every error block."
