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
# Verify that an NFS client which only stats or statfses a snapshot keeps
# it mounted on the server.
#
# Strategy:
# 1. Export a file system with two snapshots over loopback.
# 2. Mount a snapshot on the server and open its root directory on a client:
#    over NFSv3 by mounting the snapshot itself, and over NFSv4.2 through
#    the file system's export.
# 3. Only fstat or only fstatfs that descriptor until the snapshot would
#    have expired several times.  These are requests for the root's file
#    handle, without any lookup.
# 4. The snapshot must have stayed mounted on the server, without having
#    been unmounted and mounted again.
# 5. After the client has gone, the snapshot must expire.
#

. $STF_SUITE/tests/functional/snapdir/snapdir.kshlib
. $STF_SUITE/tests/functional/snapdir/snapdir.cfg

verify_runnable "global"

log_assert "Verify that an NFS client polling a snapshot keeps it mounted"

if ! is_linux ; then
	log_unsupported "EXPIRE_SNAPSHOT tunable only available on Linux"
fi

check_nfs >/dev/null
grep -q '+4\.2' /proc/fs/nfsd/versions 2>/dev/null || \
    log_unsupported "The NFS server isn't running with version 4.2"
typeset -i threads=$(cat /proc/fs/nfsd/threads)
(( threads > 0 )) || log_unsupported "The NFS server has no threads"

save_tunable EXPIRE_SNAPSHOT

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

	# First, so the snapshot doesn't expire while the pool is destroyed.
	restore_tunable EXPIRE_SNAPSHOT
	destroy_pool $TESTPOOL
	rmdir $client
	log_must test "$(cat /proc/fs/nfsd/threads)" == "$threads"
}

# The ID of a snapshot's mount on the server; a new mount gets a new one.
function snap_mount_id # snapshot
{
	awk -v mp=$fs/$SNAPROOT/$1 '$5 == mp { print $1 }' /proc/self/mountinfo
}

function poll # path call seconds
{
	log_must timeout -s KILL 60 python3 -c '
import os, sys, time
path, call, secs = sys.argv[1], getattr(os, sys.argv[2]), int(sys.argv[3])
fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
end = time.monotonic() + secs
while time.monotonic() < end:
    call(fd)
    time.sleep(0.25)
' $1 $2 $3
}

function test_client # version snapshot source path calls
{
	typeset vers=$1 snap=$2 src=$3 path=$4
	shift 4
	typeset id call secs=16

	# Mount the snapshot here first: the test isn't about whether the NFS
	# server can do it.  The first expiry check comes after 10 seconds, so
	# that a slow client has time to mount, and then every 2 seconds.
	log_must set_tunable64 EXPIRE_SNAPSHOT 10
	log_must ls $fs/$SNAPROOT/$snap
	id=$(snap_mount_id $snap)
	log_must test -n "$id"
	log_must timeout -s KILL 60 mount -t nfs \
	    -o vers=$vers,ro,soft,noac,nolock 127.0.0.1:$src $client
	log_must timeout -s KILL 60 cat $client/$path/file
	log_must set_tunable64 EXPIRE_SNAPSHOT 2

	for call in "$@"; do
		poll $client/$path $call $secs
		log_must test "$(snap_mount_id $snap)" == "$id"
		log_note "NFSv$vers: $call kept the snapshot mounted"
		secs=6
	done

	log_must umount $client
	for i in {1..20}; do
		[[ -z "$(snap_mount_id $snap)" ]] && return
		sleep 1
	done
	log_fail "NFSv$vers: the snapshot didn't expire after the client left"
}

log_onexit cleanup

create_pool $TESTPOOL $DISKS
log_must zfs create -o snapdir=visible -o mountpoint=$fs $TESTPOOL/$TESTFS
log_must touch $fs/file
# Each NFS version gets its own snapshot, so that one doesn't depend on what
# the other left mounted.
log_must zfs snapshot $TESTPOOL/$TESTFS@v3
log_must zfs snapshot $TESTPOOL/$TESTFS@v4
log_must mkdir $client
log_must exportfs -o ro,crossmnt,no_subtree_check,no_root_squash \
    127.0.0.1:$fs

test_client 3 v3 $fs/$SNAPROOT/v3 "" fstat fstatvfs

# Not fstat: a client that holds a delegation for the directory (Linux 7.0
# and later) answers it itself, and the server hears nothing.
test_client 4.2 v4 $fs $SNAPROOT/v4 fstatvfs

log_pass "An NFS client polling a snapshot keeps it mounted."
