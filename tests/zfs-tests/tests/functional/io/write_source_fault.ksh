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
#	When a page of the source can't be read while a whole block is copied
#	for an append, the copy stops early.  The write must fail with EFAULT
#	without writing anything for that block, or start the block again if
#	the page can be read by then.
#
# STRATEGY:
#	1. Append 33 blocks of 1M to a file of one block with one write(2).  A
#	   page of the source in the last block can't be read.  write(2) must
#	   fail with EFAULT, and the file must have the blocks before it.
#	2. Append four blocks to an empty file with one write(2).  A page of
#	   the source can't be read while the second block is copied, but can
#	   be read again after that.  write(2) must write everything.  This
#	   takes userfaultfd(2), and is left out if the kernel doesn't have it.
#	3. Check the size and the contents of the files, also after an unmount.
#

verify_runnable "global"

typeset FS=$TESTPOOL/$TESTFS/write_source_fault
typeset EXPECT=$TESTDIR/write_source_fault
typeset -i BS=1048576
typeset files="lasting passing"

function cleanup
{
	datasetexists $FS && destroy_dataset $FS
	rm -f $EXPECT.lasting $EXPECT.passing
}

function check_files # when
{
	typeset f

	for f in $files; do
		log_must test $(stat_size $MNT/$f) -eq $(stat_size $EXPECT.$f)
		cmp $MNT/$f $EXPECT.$f || \
		    log_fail "$1: $f has the wrong contents"
	done
}

log_assert "An append copes with a source that can't be read"
log_onexit cleanup

log_must zfs create -o recordsize=$BS $FS
typeset MNT=$(get_prop mountpoint $FS)

# What the files must hold: the appended blocks before the one that fails, and
# all of the write that succeeds.
log_must write_source_fault -n $EXPECT.lasting $BS 1 0
log_must cp $EXPECT.lasting $MNT/lasting
log_must write_source_fault -n $EXPECT.lasting $BS 32 0
log_must write_source_fault -n $EXPECT.passing $BS 4 1

log_must write_source_fault -u $MNT/lasting $BS 33 32
write_source_fault $MNT/passing $BS 4 1
typeset -i rc=$?
if (( rc == 3 )); then
	log_note "No userfaultfd(2): only the write that fails is tested"
	files="lasting"
elif (( rc != 0 )); then
	log_fail "The write didn't go on after the fault: $rc"
fi

check_files "After the writes"
log_must zfs unmount $FS
log_must zfs mount $FS
check_files "After an unmount"

log_pass "An append copes with a source that can't be read"
