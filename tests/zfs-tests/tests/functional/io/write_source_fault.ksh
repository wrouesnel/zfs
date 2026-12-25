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
#	for an append, the copy stops early.  The write must start that block
#	again once the page can be read, or fail with EFAULT and leave the
#	file as it was.
#
# STRATEGY:
#	1. Append four blocks to an empty file with one write(2).  A page of
#	   the source can't be read while the second block is copied, but can
#	   be read again after that.  write(2) must write everything, and the
#	   file must have the right size and contents.
#	2. Append one block to a file.  A page of the source can't be read
#	   any more once it is copied.  write(2) must fail with EFAULT, and
#	   the file must have the size and the contents that it had.
#	3. Check the files again after an unmount.
#

verify_runnable "global"

typeset FS=$TESTPOOL/$TESTFS/write_source_fault
typeset -i BS=1048576

function cleanup
{
	datasetexists $FS && destroy_dataset $FS
	rm -f $TESTDIR/write_source_fault.four $TESTDIR/write_source_fault.one
}

function check_files # when
{
	log_must test $(stat_size $MNT/passing) -eq $((4 * BS))
	log_must test $(stat_size $MNT/lasting) -eq $BS
	cmp $MNT/passing $TESTDIR/write_source_fault.four || \
	    log_fail "$1: the write that succeeded has the wrong contents"
	cmp $MNT/lasting $TESTDIR/write_source_fault.one || \
	    log_fail "$1: the write that failed changed the file"
}

log_assert "An append copes with a source that can't be read"
log_onexit cleanup

log_must zfs create -o recordsize=$BS $FS
typeset MNT=$(get_prop mountpoint $FS)
log_must write_source_fault -n $TESTDIR/write_source_fault.four $BS 4 1
log_must write_source_fault -n $TESTDIR/write_source_fault.one $BS 1 0
log_must cp $TESTDIR/write_source_fault.one $MNT/lasting

write_source_fault $MNT/passing $BS 4 1
typeset -i rc=$?
(( rc == 3 )) && log_unsupported "The kernel has no userfaultfd(2)"
(( rc == 0 )) || log_fail "The write didn't go on after the fault: $rc"
log_must write_source_fault -u $MNT/lasting $BS 1 0

check_files "After the writes"
log_must zfs unmount $FS
log_must zfs mount $FS
check_files "After an unmount"

log_pass "An append copes with a source that can't be read"
