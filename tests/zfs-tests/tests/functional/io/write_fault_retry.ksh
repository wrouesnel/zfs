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
#	When the source of a write can't be read for a moment while a block
#	that isn't cached is overwritten, the block's new contents are dropped
#	and the write starts that block again.  It must read the source from
#	the matching place, and succeed.
#
# STRATEGY:
#	1. Write a 1M and a 40M file.  zfs_write() reads ahead in the source
#	   for 32M at a time, so a write that has lost its place in the
#	   source fails early in the small file, but not in the large one.
#	2. Unmount and mount the dataset, so that no block is cached.
#	3. Overwrite each file with one write(2) whose first copy fails once.
#	   write(2) must succeed.
#	4. Both files must have the new data.
#

verify_runnable "global"

typeset FS=$TESTPOOL/$TESTFS/write_fault

function cleanup
{
	zinject -c all >/dev/null 2>&1
	datasetexists $FS && destroy_dataset $FS
	rm -f $TESTDIR/write_fault.src
}

log_assert "A write goes on in the right place after a fault."
log_onexit cleanup
verify_inject_points

log_must zfs create -o recordsize=128k -o compression=off $FS
typeset MNT=$(get_prop mountpoint $FS)
log_must dd if=/dev/urandom of=$TESTDIR/write_fault.src bs=1048576 count=40
for mb in 1 40; do
	log_must dd if=/dev/zero of=$MNT/file$mb bs=1048576 count=$mb
done
log_must zfs unmount $FS
log_must zfs mount $FS

typeset -i failed=0
for mb in 1 40; do
	bs=$((mb * 1048576))
	# io-prefail is zinject's name for EFAULT.
	id=$(zinject -q -n dmu:write_uio -e io-prefail $TESTPOOL)
	[[ $id == +([0-9]) ]] || log_fail "zinject failed: $id"
	if ! dd if=$TESTDIR/write_fault.src of=$MNT/file$mb bs=$bs count=1 \
	    conv=notrunc; then
		log_note "${mb}M: the write failed"
		failed+=1
	fi
	# The handler removes itself when it injects the error.
	[[ -z $(inject_point_field $id MATCH) ]] || \
	    log_fail "${mb}M: the copy didn't fail"
	if ! head -c $bs $TESTDIR/write_fault.src | cmp - $MNT/file$mb; then
		log_note "${mb}M: the file has the wrong data"
		failed+=1
	fi
done
(( failed == 0 )) || log_fail "A write lost its place in its source"

log_pass "A write goes on in the right place after a fault."
