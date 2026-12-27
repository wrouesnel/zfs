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

#
# Description:
# Verify that an NFS client can use a snapshot which isn't mounted on the
# server yet: the server's kernel threads must be able to automount it.
#
# Strategy:
# 1. Export a file system with two snapshots over loopback.
# 2. Over NFSv3, mount one of the snapshots itself and read a file.
# 3. Over NFSv4.2, mount the file system and read a file in the other.
# 4. Neither snapshot was mounted on the server before its client came,
#    and each is mounted at its place in .zfs/snapshot afterwards.
#

. $STF_SUITE/tests/functional/snapdir/snapdir.kshlib
. $STF_SUITE/tests/functional/snapdir/snapdir.cfg

verify_runnable "global"

log_assert "Verify that the NFS server can automount a snapshot"

check_nfs >/dev/null
grep -q '+4\.2' /proc/fs/nfsd/versions 2>/dev/null || \
    log_unsupported "The NFS server isn't running with version 4.2"
typeset -i threads=$(cat /proc/fs/nfsd/threads)
(( threads > 0 )) || log_unsupported "The NFS server has no threads"

fs=$TESTDIR/fs
client=$TESTDIR/client

function cleanup
{
	grep -q " $client nfs" /proc/mounts && log_must umount -f $client
	exportfs -u 127.0.0.1:$fs 2>/dev/null

	# nfsd can keep a file system of any type busy long after it has been
	# unexported.  It lets go when its last thread exits, and older kernels
	# don't wait for that.
	log_must rpc.nfsd 0
	for i in {1..100}; do
		[[ $(cat /proc/fs/nfsd/threads) == 0 ]] && break
		sleep 0.1
	done
	log_must rpc.nfsd $threads

	destroy_pool $TESTPOOL
	[[ -d $client ]] && log_must rmdir $client
	log_must test "$(cat /proc/fs/nfsd/threads)" == "$threads"
}

# The request that makes the server mount the snapshot is itself answered with
# ESTALE, so that the client looks the snapshot up again and gets the root of
# the mount.  mount.nfs may or may not try again after that, so do it here.
# If the server can't mount the snapshot, every attempt fails.
function mount_client # version source
{
	for i in {1..5}; do
		timeout -s KILL 20 mount -t nfs \
		    -o vers=$1,ro,soft,nolock,retry=0 127.0.0.1:$2 $client && \
		    return 0
		sleep 1
	done
	return 1
}

function test_client # version snapshot source path
{
	typeset vers=$1 snap=$2 src=$3 path=$4

	log_must test -z "$(get_mount_paths $TESTPOOL/$TESTFS@$snap)"
	log_must mount_client $vers $src
	log_must test "$(timeout -s KILL 60 cat $client/$path/file)" == "$snap"
	log_must test "$(get_mount_paths $TESTPOOL/$TESTFS@$snap)" == \
	    "$fs/$SNAPROOT/$snap"
	log_must umount $client
}

log_onexit cleanup

create_pool $TESTPOOL $DISKS
log_must zfs create -o snapdir=visible -o mountpoint=$fs $TESTPOOL/$TESTFS
for snap in v3 v4; do
	log_must eval "echo $snap > $fs/file"
	log_must zfs snapshot $TESTPOOL/$TESTFS@$snap
done
log_must mkdir $client
log_must exportfs -o ro,crossmnt,no_subtree_check,no_root_squash \
    127.0.0.1:$fs

test_client 3 v3 $fs/$SNAPROOT/v3 ""
test_client 4.2 v4 $fs $SNAPROOT/v4

log_pass "The NFS server can automount a snapshot."
