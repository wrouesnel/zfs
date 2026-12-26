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
# Copyright (c) 2026 by Will Rouesnel. All rights reserved.
#

. $STF_SUITE/tests/functional/nfs/nfs.kshlib

#
# DESCRIPTION:
#	An NFS client that has a delegation for a file reads the new contents
#	after "zfs rollback" and "zfs receive -F".
#
# STRATEGY:
#	1. Mount a file system over NFS from this host, and read files until
#	   the server has given a delegation for each.  It gives none in its
#	   first 90 seconds.
#	2. Replace the files with a rollback and with a forced receive.
#	3. The client has the same contents as the server.
#

verify_runnable "global"

POOL=$TESTPOOL.nfsdeleg
DIR=$TEST_BASE_DIR/dir.nfs_delegation_recall.$$
MNT=$TEST_BASE_DIR/mnt.nfs_delegation_recall.$$
STATES="/proc/fs/nfsd/clients/*/states"

function cleanup
{
	typeset fs
	for fs in roll dst; do
		mount | grep -q " $MNT/$fs " && umount -f $MNT/$fs
	done
	if poolexists $POOL; then
		nfsd_stop
		destroy_pool $POOL
		nfsd_start
	fi
	nfs_mountd_stop
	rm -rf $DIR $MNT
}

# The number of delegations that the server has given for the test's files
function delegations
{
	cat $STATES 2> /dev/null | grep "type: deleg" | \
	    grep -c "$TESTPOOL.nfsdeleg.file"
}

log_assert "NFS delegations are recalled before a rollback or a receive"
log_onexit cleanup

[[ -e $NFSD_THREADS && $(<$NFSD_THREADS) -gt 0 ]] ||
    log_unsupported "The NFS server isn't running"
[[ -d /proc/fs/nfsd/clients ]] ||
    log_unsupported "The NFS server doesn't show its delegations"

log_must mkdir -p $DIR $MNT/roll $MNT/dst
log_must truncate -s $MINVDEVSIZE $DIR/vdev
log_must zpool create -f -O mountpoint=/$POOL -O atime=off \
    -O sharenfs=rw,no_root_squash,crossmnt $POOL $DIR/vdev
nfs_mountd_start
FILE=$TESTPOOL.nfsdeleg.file

log_must zfs create $POOL/roll
log_must zfs create $POOL/src
log_must eval "echo version 1 > /$POOL/roll/$FILE"
log_must eval "echo version 1 > /$POOL/src/$FILE"
log_must zfs snapshot $POOL/roll@1
log_must zfs snapshot $POOL/src@1
log_must eval "zfs send $POOL/src@1 | zfs receive $POOL/dst"
log_must eval "echo version 2 > /$POOL/roll/$FILE"
log_must eval "echo version 2 > /$POOL/dst/$FILE"

for fs in roll dst; do
	log_must mount -t nfs -o vers=4.2 127.0.0.1:/$POOL/$fs $MNT/$fs
done
for ((i = 0; i < 150; i++)); do
	for fs in roll dst; do
		[[ $(<$MNT/$fs/$FILE) == "version 2" ]] ||
		    log_fail "the client can't read $fs"
	done
	(($(delegations) == 2)) && break
	sleep 1
done
log_note "$(delegations) delegations after $i s"
(($(delegations) == 2)) || log_unsupported "The server gives no delegations"

log_must zfs rollback $POOL/roll@1
log_must eval "echo version 3 > /$POOL/src/$FILE"
log_must zfs snapshot $POOL/src@2
log_must eval "zfs send -i @1 $POOL/src@2 | zfs receive -F $POOL/dst"

for fs in roll dst; do
	server=$(</$POOL/$fs/$FILE)
	client=$(<$MNT/$fs/$FILE)
	log_note "$fs: the server has '$server', the client '$client'"
	[[ $server != "version 2" ]] || log_fail "$fs wasn't replaced"
	[[ $server == $client ]] || log_fail "the client has old contents"
done

log_pass "NFS delegations are recalled before a rollback or a receive"
