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
#	The change attribute that NFS clients get for a symlink never goes
#	back, and always goes up when the symlink has changed.
#
#	For files it is stored on disk.  For symlinks it isn't, so it has to
#	start at a value that no client has seen when the symlink is loaded
#	again.
#
# STRATEGY:
#	1. Change a symlink with an incremental receive into a mounted file
#	   system.  Its change attribute goes up.
#	2. Linux: chown a symlink, drop it from the inode cache, look it up
#	   again and chown it once more, many times.  Often this takes less
#	   than a tick of the clock.
#	3. Do the same by unmounting the file system, and by exporting the
#	   pool.
#	4. Roll the file system back.  The attribute goes up, and once more
#	   when the symlink is then changed.
#

verify_runnable "global"

DIR=$TEST_BASE_DIR/dir.nfs_symlink_change.$$
POOL=$TESTPOOL.nfschange
SRC=$POOL/src
DST=$POOL/dst
CHANGE="python3 $STF_SUITE/tests/functional/nfs/nfs_change.py"
typeset -li last=0

function export_fs # fs
{
	is_linux && log_must exportfs -o rw,no_root_squash "*:/$1"
}

function unexport_fs # fs
{
	is_linux && exportfs -u "*:/$1" 2> /dev/null
}

#
# The threads of the Linux NFS server can keep a file system busy that they
# were asked about, so stop them for the unmount.
#
function unmount_fs # fs
{
	typeset threads=/proc/fs/nfsd/threads n ret
	unexport_fs $1
	if is_linux; then
		n=$(<$threads)
		echo 0 > $threads
		exportfs -f
	fi
	zfs unmount $1
	ret=$?
	is_linux && echo $n > $threads
	return $ret
}

function cleanup
{
	mounted $SRC && unmount_fs $SRC
	mounted $DST && unmount_fs $DST
	poolexists $POOL && destroy_pool $POOL
	rm -rf $DIR
}

#
# Read the change attribute of the symlink in $1 into $last.  It must be
# higher than before, or with "same" as $3, not lower.
#
function check # fs description [same]
{
	typeset -li now prev=$last
	typeset value
	value=$($CHANGE get /$1/link) || log_fail "can't read the attribute"
	now=$value
	log_note "$2: $now, owner $(stat_owner /$1/link)"
	if [[ $3 == same ]]; then
		((now >= prev)) || log_fail "$2: went back from $prev to $now"
	else
		((now > prev)) || log_fail "$2: not higher, $prev to $now"
	fi
	last=$now
}

function stat_owner # path
{
	ls -ln $1 | awk '{ print $3 }'
}

log_assert "The NFS change attribute of a symlink never goes back"
log_onexit cleanup

log_must mkdir -p $DIR
log_must truncate -s $MINVDEVSIZE $DIR/vdev
log_must zpool create -f -O mountpoint=/$POOL $POOL $DIR/vdev
log_must zfs create $SRC
log_must ln -s nowhere /$SRC/link
export_fs $SRC

$CHANGE get /$SRC/link > /dev/null
(($? == 4)) && log_unsupported "The change attribute isn't available"

# 1. an incremental receive
log_must zfs snapshot $SRC@1
log_must eval "zfs send $SRC@1 | zfs receive $DST"
export_fs $DST
check $DST "received"
log_must chown -h 1001 /$SRC/link
log_must zfs snapshot $SRC@2
log_must eval "zfs send -i @1 $SRC@2 | zfs receive -F $DST"
log_must test "$(stat_owner /$DST/link)" = 1001
check $DST "received again, with another owner"

# 2. reloaded from the inode cache
if is_linux; then
	log_must $CHANGE reload /$SRC/link 1000
fi

# 3. reloaded by a mount, and by an import
last=0
check $SRC "before the unmount"
for i in 2001 2002 2003; do
	log_must chown -h $i /$SRC/link
	check $SRC "chown"
done
log_must unmount_fs $SRC
log_must zfs mount $SRC
export_fs $SRC
check $SRC "mounted again" same
log_must chown -h 2004 /$SRC/link
check $SRC "chown"
log_must unmount_fs $SRC
log_must unmount_fs $DST
log_must zpool export $POOL
log_must zpool import -d $DIR $POOL
export_fs $SRC
check $SRC "imported again" same
log_must chown -h 2005 /$SRC/link
check $SRC "chown"

# 4. rolled back
log_must zfs snapshot $SRC@3
log_must chown -h 2006 /$SRC/link
check $SRC "chown"
log_must zfs rollback $SRC@3
log_must test "$(stat_owner /$SRC/link)" = 2005
check $SRC "rolled back"
log_must chown -h 2007 /$SRC/link
check $SRC "chown"

log_pass "The NFS change attribute of a symlink never goes back"
