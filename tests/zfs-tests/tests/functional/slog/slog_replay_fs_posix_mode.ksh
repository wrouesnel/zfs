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

. $STF_SUITE/tests/functional/slog/slog.kshlib

#
# DESCRIPTION:
#	Verify that ZIL replay restores the mode that acltype=posix gives
#	a new file or directory (the umask, or the parent's default ACL),
#	and the mode and ACL that setfacl(1) sets.
#
#	With acltype=posix the kernel leaves the umask and the default ACL
#	to the file system.  Both used to be applied after the create
#	record was logged, and setfacl changed the mode the same way, with
#	no log record.  The mode change was lost if the system crashed
#	before the txg synced; after replay the object had the mode from
#	the create record or from the last logged change.
#
# STRATEGY:
#	1. Create a pool with a slog and an acltype=posix file system, give
#	   a directory a default ACL and a file a mode, sync, and freeze
#	   the pool.
#	2. With umask 022, create a file and a directory, and a file and a
#	   directory in the directory with the default ACL.  Give the
#	   existing file an extended ACL, and another one an ACL that
#	   matches a new mode.  fsync(2) each of them.
#	3. Copy the devices, as a crash would leave them, and replay the
#	   log from the copies.  An export would write out every pending
#	   record, with or without the fix.
#	4. Every mode and ACL must be what it was before the crash.
#

verify_runnable "global"

function cleanup_posix_mode
{
	umask $saved_umask
	cleanup
}

log_assert "Replay keeps the modes acltype=posix sets at create and setfacl."
typeset saved_umask=$(umask)
log_onexit cleanup_posix_mode
log_must setup

typeset fs=/$TESTPOOL/$TESTFS
typeset acl_uid=12345

log_must zpool create $TESTPOOL $VDEV log mirror $LDEV
log_must zfs create -o acltype=posix -o xattr=sa $TESTPOOL/$TESTFS

log_must mkdir $fs/dacl
log_must chmod 0755 $fs/dacl
log_must setfacl -d -m u::rwx,g::r-x,o::---,u:$acl_uid:r-x,m::r-x $fs/dacl
log_must touch $fs/ext $fs/equiv
log_must chmod 0664 $fs/ext $fs/equiv

# Make sure the dataset has a ZIL header before freezing.
log_must dd if=/dev/zero of=$fs/sync conv=fdatasync,fsync bs=1 count=1
log_must zpool sync $TESTPOOL
log_must zpool freeze $TESTPOOL

umask 022
log_must touch $fs/file
log_must mkdir $fs/dir
log_must touch $fs/dacl/file
log_must mkdir $fs/dacl/dir
log_must setfacl -m u:$acl_uid:r--,m::r-- $fs/ext
log_must setfacl -m o::--- $fs/equiv

# Mode and access ACL of each object, as stat and getfacl show them.
function state # path
{
	echo "$(stat -c %a $1) $(getfacl -cp $1 | tr '\n' ' ')"
}

typeset obj
typeset -A before
for obj in file dir dacl/file dacl/dir ext equiv; do
	log_must sync $fs/$obj
	before[$obj]=$(state $fs/$obj)
	log_note "$obj before: ${before[$obj]}"
done

# Each object must have the mode the umask, the default ACL or setfacl
# gave it, or the test can't tell anything from the replay.
for obj in "file 644" "dir 755" "dacl/file 640" "dacl/dir 750" "ext 644" \
    "equiv 660"; do
	set -- $obj
	[[ "${before[$1]%% *}" == "$2" ]] || \
	    log_fail "$1 has mode ${before[$1]%% *} before the crash, not $2"
done

for dev in $VDEV $LDEV; do
	log_must cp $dev $VDIR2/
done
log_must zpool export $TESTPOOL
log_must zpool import -f -d $VDIR2 $TESTPOOL

typeset after failed=0
for obj in file dir dacl/file dacl/dir ext equiv; do
	after=$(state $fs/$obj)
	if [[ "$after" != "${before[$obj]}" ]]; then
		log_note "$obj after replay: $after (was ${before[$obj]})"
		failed=1
	fi
done
(( failed == 0 )) || log_fail "replay changed the mode or ACL of an object"

log_pass "Replay keeps the modes acltype=posix sets at create and setfacl."
