#!/bin/ksh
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
# Copyright (c) 2026 by Will Rouesnel. All rights reserved.
#

. $STF_SUITE/tests/functional/redacted_send/redacted.kshlib

#
# Description:
# A redaction bookmark whose snapshot list does not fit in a bonus buffer
# keeps its list header in a spill block (the redaction_list_spill
# feature).  Its redaction list object (in the MOS) was allocated with a
# zero-length bonus, so dnode_allocate() gave it three block pointers,
# and the spill block pointer occupies the tail of the dnode, overlapping
# the unused third block pointer.  Pools hold lists of this shape, and a
# pool scrub must not report such a healthy object as a permanent error.
#
# blockfiles/redaction_spill.dat.bz2 is a 64M file vdev holding pool
# redactspill, whose bookmark redactspill/fs#book has a spilled
# redaction list of that shape (40 redaction snapshots, one entry).  It
# was made with a build from before redaction lists with a spill block
# were given two block pointers (the clones are made and destroyed by
# channel programs, and the free space trimmed, to keep it small):
#	truncate -s 64m redaction_spill.dat
#	zpool create -O mountpoint=/redactspill redactspill \
#	    $PWD/redaction_spill.dat
#	zfs create -o recordsize=512 -o compression=off redactspill/fs
#	dd if=/dev/urandom of=/redactspill/fs/f bs=512 count=64
#	zfs snapshot redactspill/fs@snap
#	zfs program redactspill clone.zcp redactspill
#	    (zfs.sync.clone(fs@snap, redactspill/c1 ... c40))
#	zfs mount -a
#	for i in $(seq 40); do
#		dd if=/dev/urandom of=/redactspill/c$i/f bs=512 count=1 \
#		    seek=$i conv=notrunc
#		dd if=/dev/urandom of=/redactspill/c$i/f bs=512 count=1 \
#		    seek=63 conv=notrunc
#	done
#	zfs snapshot $(seq -f "redactspill/c%g@snap" 40)
#	zfs redact redactspill/fs@snap book \
#	    $(seq -f "redactspill/c%g@snap" 40)
#	zfs unmount the clones; zfs program redactspill destroy.zcp \
#	    redactspill (zfs.sync.destroy of each c$i@snap and c$i)
#	zpool wait -t free redactspill
#	zfs_trim_extent_bytes_min=512; zpool trim -w redactspill
#	zpool export redactspill
#	bzip2 -9 redaction_spill.dat
#
# Strategy:
# 1. Import the pool, which has a spilled redaction list.
# 2. Verify redaction_list_spill is active and the bookmark can be used
#    for a redacted send.
# 3. Scrub the pool, which reads the redaction list dnode from disk.
# 4. Verify the pool is healthy and the scrub reported no errors.
#

verify_runnable "global"

typeset POOL_NAME=redactspill
typeset POOL_FILE=redaction_spill.dat
typeset tmpdir="$(get_prop mountpoint $POOL)/tmp"
typeset stream=$(mktemp $tmpdir/stream.XXXX)

function cleanup
{
	poolexists $POOL_NAME && destroy_pool $POOL_NAME
	rm -f $tmpdir/$POOL_FILE $stream
}
log_onexit cleanup

log_must eval "bzcat <" \
    "$STF_SUITE/tests/functional/redacted_send/blockfiles/$POOL_FILE.bz2" \
    ">$tmpdir/$POOL_FILE"
log_must zpool import -N -d $tmpdir/$POOL_FILE $POOL_NAME

typeset rls_value="$(zpool get -H -o value feature@redaction_list_spill \
    $POOL_NAME)"
[[ "$rls_value" = "active" ]] || \
    log_fail "redaction_list_spill feature not active"
log_must eval "zfs send --redact book $POOL_NAME/fs@snap >$stream"

#
# Scrub the pool and confirm the spilled redaction list object is not
# reported as a permanent error.  Without the fix dsl_scan_recurse()
# computes a negative DN_MAX_BONUS_LEN() for this dnode (three block
# pointers plus a spill pointer leave no bonus room), so its zero-length
# bonus "exceeds" the room and the object is logged as a permanent error
# with no checksum or I/O ereport.
#
log_must zpool scrub -w $POOL_NAME
log_must is_pool_scrubbed $POOL_NAME
log_must check_pool_status $POOL_NAME "errors" "No known data errors"
log_mustnot eval "zpool status -v $POOL_NAME | grep -q '<metadata>'"

log_pass "A scrub does not report a spilled redaction list as an error."
