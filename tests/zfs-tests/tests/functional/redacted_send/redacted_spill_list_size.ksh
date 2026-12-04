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

. $STF_SUITE/tests/functional/redacted_send/redacted.kshlib

#
# Description:
# A redaction list with more than two blocks of entries, whose header is
# in a spill block, can be created and used.
#
# With 40 redaction snapshots the redaction list's header doesn't fit in a
# bonus buffer and goes in a spill block (redaction_list_spill).  The
# spill block pointer takes the last 128 bytes of the dnode.  If the list
# object has three block pointers, the third one overlaps it, and the
# list's third data block (more than 8192 entries) overwrites the spill
# block pointer: the pool panics writing the MOS ("blkptr ... has invalid
# COMPRESS").
#
# Strategy:
# 1. Create a dataset with 512-byte records and 40 clones of its snapshot.
# 2. Create a redaction bookmark with the unchanged clones: an empty list
#    with a spill block.  zdb must show the list's block pointers with no
#    errors (a third block pointer that overlaps the spill block pointer
#    shows up as a bad block pointer).  This catches the bug without
#    the panic.
# 3. In every clone, overwrite every other block, 10000 blocks in all, so
#    each is its own redaction list entry, and create a second redaction
#    bookmark with these snapshots: a list of 10000 entries, three 128K
#    blocks.
# 4. Verify the list is complete, with 10000 entries and no bad block
#    pointers, send it redacted and receive it into the second pool.
# 5. Scrub both pools and check them with zdb -bcc.
#

typeset ds_name="spill_list_size"
typeset sendfs="$POOL/$ds_name"
typeset recvfs="$POOL2/$ds_name"
typeset clone="$POOL/${ds_name}_clone"
typeset tmpdir="$(get_prop mountpoint $POOL)/tmp"
typeset stream=$(mktemp $tmpdir/stream.XXXX)
typeset zdbout="$tmpdir/zdb.$$"
typeset -i nclones=40
typeset -i nblocks=10000
typeset mntpnt rlobj

function cleanup
{
	rm -f $zdbout
	redacted_cleanup $sendfs $recvfs
}
log_onexit cleanup

# Print the object number of a bookmark's redaction list.
function redaction_obj
{
	zdb -d $1 | sed -n 's/.*redaction_obj: \([0-9]*\).*/\1/p'
}

# The redaction list of bookmark $1 must have no bad block pointers.
function check_list_bps
{
	typeset obj=$(redaction_obj $1)
	typeset -i rc

	[[ -n "$obj" ]] || log_fail "no redaction list for $1"
	sync_pool $POOL
	zdb -dddddd $POOL $obj >$zdbout 2>&1
	rc=$?
	if grep -q 'ERROR' $zdbout; then
		grep -A1 -E 'Spill block|Indirect blocks' $zdbout
		log_fail "bad block pointer in the redaction list of $1"
	fi
	(( rc == 0 )) || log_fail "zdb -dddddd $POOL $obj exited $rc"
	grep -q 'Spill block:' $zdbout || \
	    log_fail "redaction list of $1 has no spill block"
}

log_must zfs create -o recordsize=512 -o compression=off $sendfs
mntpnt=$(get_prop mountpoint $sendfs)
log_must stride_dd -i /dev/urandom -o $mntpnt/f -b 512 \
    -c $((nblocks * 2 + 16)) -s 1
log_must zfs snapshot $sendfs@snap
for i in $(seq $nclones); do
	log_must zfs clone $sendfs@snap ${clone}$i
	log_must zfs snapshot ${clone}$i@empty
done

log_must zfs redact $sendfs@snap book_empty $(seq -f "${clone}%g@empty" \
    $nclones)
typeset rls_value="$(zpool get -H -o value feature@redaction_list_spill $POOL)"
[[ "$rls_value" = "active" ]] || \
    log_fail "redaction_list_spill feature not active"
check_list_bps $sendfs#book_empty

for i in $(seq $nclones); do
	mntpnt=$(get_prop mountpoint ${clone}$i)
	log_must stride_dd -i /dev/urandom -o $mntpnt/f -b 512 \
	    -c $nblocks -s 2
	log_must zfs snapshot ${clone}$i@snap
done
log_must zfs redact $sendfs@snap book $(seq -f "${clone}%g@snap" $nclones)

log_must eval "zdb -d $sendfs#book >$zdbout"
grep -q 'Progress: complete' $zdbout || log_fail "redaction not complete"
grep -q "Length: $nblocks\$" $zdbout || \
    log_fail "redaction list length: $(grep Length: $zdbout)"
check_list_bps $sendfs#book

log_must eval "zfs send --redact book $sendfs@snap >$stream"
log_must eval "zfs recv $recvfs <$stream"
log_must eval "zfs get -H -o value redact_snaps $recvfs@snap >/dev/null"

for pool in $POOL $POOL2; do
	log_must zpool scrub -w $pool
	log_must check_pool_status $pool "errors" "No known data errors"
	log_must eval "zpool status -x $pool | grep -q 'is healthy'"
	sync_pool $pool
	log_must zdb -bcc $pool
done

log_pass "A redaction list with a spill block can grow past two blocks."
