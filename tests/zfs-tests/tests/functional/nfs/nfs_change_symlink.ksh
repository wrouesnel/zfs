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

. $STF_SUITE/tests/functional/nfs/nfs.kshlib

#
# DESCRIPTION:
#	A symlink that has a stored change attribute keeps it, and changes
#	still update it.  It isn't added to symlinks any more, see
#	ZFS_PERSIST_SEQ(), but earlier code did that.  If one weren't updated,
#	it would go back to the old value when it is loaded again, and an NFS
#	client could take the changed symlink for the one that it has cached.
#
# STRATEGY:
#	1. Receive a file system with such a symlink.  Its attribute is the
#	   stored one.
#	2. Change the symlink.  The value goes up.
#	3. Mount the file system again, then import the pool again.  The value
#	   stays the same each time, and the next change raises it.
#	Only the first step is possible if the server doesn't use the
#	attribute, as Linux before 6.3 without backports.
#
# The stream was made before the attribute was left out, with
#	zpool create -d -O xattr=off -O atime=off symseq vdev
#	ln -s nowhere /symseq/link; chown -h 1000 /symseq/link
#	zfs snapshot symseq@1; zfs send symseq@1
#

verify_runnable "global"

DIR=$TEST_BASE_DIR/dir.nfs_change_symlink.$$
POOL=$TESTPOOL.nfssymlink
FS=$POOL/fs
STREAM=$STF_SUITE/tests/functional/nfs/symlink_seq.dat.bz2
# The attribute in the stream
STORED=7725105208547606529
CHANGE="python3 $STF_SUITE/tests/functional/nfs/nfs_change.py"
last=
readable=

function cleanup
{
	poolexists $POOL && nfs_unmount $FS $POOL
	poolexists $POOL && destroy_pool $POOL
	nfs_mountd_stop
	rm -rf $DIR
}

# Read the attribute.  It has to be higher than the last one, or the same.
function look # higher|same description
{
	typeset value op="=="
	[[ $1 == higher ]] && op=">"
	value=$($CHANGE get /$FS/link) || log_fail "can't read the attribute"
	log_note "$2: $value"
	python3 -c "import sys; sys.exit(not $value $op $last)" ||
	    log_fail "$2: the attribute went from $last to $value, not $1"
	last=$value
}

log_assert "A symlink's stored NFS change attribute is still updated"
log_onexit cleanup

log_must mkdir -p $DIR
log_must truncate -s $MINVDEVSIZE $DIR/vdev
is_linux && share="-O sharenfs=rw,no_root_squash,crossmnt"
log_must zpool create -f -O mountpoint=/$POOL -O atime=off $share $POOL \
    $DIR/vdev
nfs_mountd_start

# 1. receive
log_must eval "bzcat $STREAM | zfs receive $FS"
last=$($CHANGE get /$FS/link)
case $? in
0)
	# Before 6.3, servers without backports use the ctime.
	if [[ $last == $STORED ]]; then
		readable=1
	elif is_freebsd ||
	    [[ $(linux_version) -ge $(linux_version "6.3") ]]; then
		log_fail "the received symlink has $last, not $STORED"
	fi
	;;
4) ;;
*) log_fail "can't read the attribute" ;;
esac
if [[ -z $readable ]]; then
	log_note "The attribute isn't available, not checked"
	log_pass "A symlink with a stored NFS change attribute can be received"
fi

# 2. change
log_must chown -h 1001 /$FS/link
look higher "change"

# 3. load again
log_must nfs_unmount $FS
log_must zfs mount $FS
look same "mounted again"
log_must touch -h /$FS/link
look higher "second change"
log_must nfs_unmount $FS $POOL
log_must zpool export $POOL
log_must zpool import -d $DIR $POOL
look same "imported again"
log_must chown -h 1002 /$FS/link
look higher "change after the import"

log_pass "A symlink's stored NFS change attribute is still updated"
