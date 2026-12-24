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
. $STF_SUITE/tests/functional/block_cloning/block_cloning_brt.kshlib

#
# DESCRIPTION:
#	While a part of the block cloning table (BRT) can't be read, freeing
#	a clone must not free blocks that other files use, and a new clone
#	must not make the BRT forget the references it had.
#
# STRATEGY:
#	Each case starts with a file, two clones of it, nothing of the BRT in
#	memory, and injected I/O errors for one leaf of the BRT.
#	1. Delete a clone.  The blocks with an entry in that leaf leak.  The
#	   "leaked" property and zdb agree on how many.  Deleting the other
#	   files frees the rest.
#	2. The same with blocks that have the dedup bit, but no DDT entry.
#	3. Clone the file, and delete the older clones.  FICLONE fails, and
#	   copy_file_range() copies the data.
#	4. The same, but the error starts after the file was cloned, and before
#	   the clone is synced.
#	5. Delete a clone, and clear the error before the next txg.  The frees
#	   that failed are retried, and nothing leaks.
#	After each, the space that is free is overwritten, the remaining files
#	are compared, and zdb checks that no block is both in use and free.
#

verify_runnable "global"

claim="No block is freed while it is in use if the BRT can't be read"

function cleanup
{
	brt_cleanup
	restore_tunable DBUF_CACHE_MAX_BYTES
	restore_tunable DEDUP_LOG_TXG_MAX
	restore_tunable DEDUP_LOG_FLUSH_ENTRIES_MIN
}

function setup_case # name [dedup]
{
	log_note "case: $1"
	brt_create_pool $2
	obj=$(brt_entries_object) || log_fail "no BRT entries object found"
	brt_reimport
}

# Delete all files.  Only what was leaked may stay allocated.
function delete_all # leaked blocks
{
	log_must rm -f $BRT_MNT/src $BRT_MNT/c1 $BRT_MNT/c2 $BRT_MNT/c3
	brt_sync_frees
	log_must test "$(get_pool_prop bcloneused $TESTPOOL)" -eq 0
	brt_check_zdb 0 $(($1 * BRT_BS))
	log_must test "$(brt_leaked_blocks)" -eq $1
}

function test_free
{
	brt_inject $obj
	log_must rm $BRT_MNT/c1
	brt_sync_frees
	brt_check_injected
	log_must zinject -c all
	n=$(brt_leaked_blocks)
	log_note "$n blocks leaked"
	brt_check_zdb $n 0
	log_must test $n -gt 0
	log_must test $n -lt $BRT_BLOCKS
	brt_reuse_space
	brt_reimport
	brt_check_files src c2
	log_must zpool scrub -w $TESTPOOL
	log_must check_pool_status $TESTPOOL "scan" "with 0 errors"
	brt_check_zdb $n 0
	log_must test "$(brt_leaked_blocks)" -eq $n
	delete_all $n
}

log_assert "$claim"
log_onexit cleanup

typeset -i obj n
log_must save_tunable DBUF_CACHE_MAX_BYTES
# Flush the DDT log every txg, so that ddtprune finds the entries.
log_must save_tunable DEDUP_LOG_TXG_MAX
log_must set_tunable32 DEDUP_LOG_TXG_MAX 1
log_must save_tunable DEDUP_LOG_FLUSH_ENTRIES_MIN
log_must set_tunable32 DEDUP_LOG_FLUSH_ENTRIES_MIN 100000
brt_setup

setup_case "free"
test_free

setup_case "free, dedup" dedup
test_free

setup_case "clone"
brt_inject $obj
if is_linux; then
	log_mustnot clonefile -c $BRT_MNT/src $BRT_MNT/c3
fi
log_must clonefile -f $BRT_MNT/src $BRT_MNT/c3
brt_sync_one
brt_check_injected
log_must zinject -c all
sync_pool $TESTPOOL
brt_check_files src c1 c2 c3
brt_check_zdb 0 0
log_must rm $BRT_MNT/c1 $BRT_MNT/c2
brt_sync_frees
brt_reuse_space
brt_reimport
brt_check_files src c3
delete_all 0

setup_case "clone, the error comes later"
log_must clonefile -f $BRT_MNT/src $BRT_MNT/c3
# Drop from memory what cloning has loaded.
log_must set_tunable64 DBUF_CACHE_MAX_BYTES 4096
log_must dd if=$BRT_MNT/src of=/dev/null bs=$BRT_BS
sleep 2
log_must zinject -a
brt_inject $obj
brt_sync_one
brt_check_injected
log_must zinject -c all
log_must restore_tunable DBUF_CACHE_MAX_BYTES
sync_pool $TESTPOOL
# The blocks that could not be counted were copied.
n=$(get_pool_prop bclonesaved $TESTPOOL)
log_must test $n -gt $((2 * BRT_BS * BRT_BLOCKS))
log_must test $n -lt $((3 * BRT_BS * BRT_BLOCKS))
brt_check_files src c1 c2 c3
brt_check_zdb 0 0
log_must rm $BRT_MNT/c1
brt_sync_frees
log_must rm $BRT_MNT/c2
brt_sync_frees
brt_reuse_space
brt_reimport
brt_check_files src c3
delete_all 0

setup_case "free, the error passes"
brt_inject $obj
log_must rm $BRT_MNT/c1
brt_sync_one
brt_check_injected
log_must zinject -c all
brt_sync_frees
brt_check_zdb 0 0
brt_reuse_space
brt_reimport
brt_check_files src c2
log_must test "$(get_pool_prop bclonesaved $TESTPOOL)" -eq \
    $((BRT_BS * BRT_BLOCKS))
delete_all 0

log_pass "$claim"
