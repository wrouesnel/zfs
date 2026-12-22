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
. $STF_SUITE/tests/functional/cli_root/zpool_scrub/zpool_scrub.cfg

#
# DESCRIPTION:
#	An error scrub that needs more than one txg checks every block in
#	the error log, and the error log afterwards holds exactly the blocks
#	that still fail.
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
#	   time limit stops the error scrub instead.  It must still examine
#	   every block and keep every error.
#

verify_runnable "global"

typeset -r NA=64	# blocks in the file on fsA (which has a snapshot)
typeset -r NB=128	# blocks in the file on fsB
typeset -r LIMIT=16	# lowered zfs_scrub_error_blocks_per_txg
typeset -r BS=65536

function cleanup
{
	zinject -c all >/dev/null 2>&1
	restore_tunable SCRUB_ERROR_BLOCKS_PER_TXG
	datasetexists $TESTPOOL/fsA && destroy_dataset $TESTPOOL/fsA -r
	datasetexists $TESTPOOL/fsB && destroy_dataset $TESTPOOL/fsB -r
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

function history_txg # pool event
{
	zpool history -i $1 | grep "\] $2" | tail -1 | \
	    sed -n 's/.*\[txg:\([0-9][0-9]*\)\].*/\1/p'
}

#
# Read every block of a file once, with checksum errors injected, and
# set $added to how many errors the error log of the pool gained.  Each block is
# expected to be added; a few may not be (a read can be satisfied before
# the injection takes effect), so the caller works from this count.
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
# Run an error scrub and force txgs until it ends.  Fail if it is still
# running after many txgs.
#
function error_scrub # pool
{
	typeset pool=$1 i

	log_must zpool scrub -e $pool
	for ((i = 0; i < 400; i++)); do
		is_pool_error_scrubbing $pool || break
		log_must zpool sync $pool
	done
	is_pool_error_scrubbing $pool && \
	    log_fail "error scrub of $pool still running after $i txgs"
	zpool status $pool | grep -q 'scrubbed .* error blocks' || \
	    log_fail "error scrub of $pool did not finish: " \
	    "$(zpool status $pool | grep scrub:)"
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
	if ((mintxgs > 0)); then
		[[ -n "$t0" && -n "$t1" ]] || \
		    log_fail "$what: no error scrub setup/done in history"
		((t1 - t0 >= mintxgs)) || \
		    log_fail "$what: error scrub spanned txgs $t0..$t1," \
		    "expected at least $mintxgs txgs with limit $LIMIT"
	fi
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

typeset -i added ea eb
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
    "head_errlog, errors persist"

log_must zinject -c all
error_scrub $TESTPOOL
check_error_scrub $TESTPOOL $examined 0 $mintxgs \
    "head_errlog, errors cleared"

#
# Default block limit; the per-txg time limit stops each txg instead.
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
check_error_scrub $TESTPOOL $examined $((ea + eb)) 0 \
    "head_errlog, time limit, errors persist"
error_scrub $TESTPOOL
check_error_scrub $TESTPOOL $examined 0 0 "head_errlog, time limit, cleared"

log_pass "An error scrub spanning several txgs checks every error block."
