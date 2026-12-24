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
# it mounted on the server.  Once the snapshot is unmounted there, the
# client's requests fail as soon as the server's export cache entry for it
# runs out (30 minutes by default): a soft mount returns EIO, a hard mount
# hangs.
#
# Strategy:
# 1. Export a file system over loopback, with a short snapshot expiry time.
# 2. Over NFSv3 (mounting the snapshot itself) and NFSv4.2 (through the file
#    system's export), open the snapshot's root directory.
# 3. For three expiry periods, only fstat or only fstatfs that descriptor.
#    These are requests for the root's file handle, without any lookup.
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
mp=$fs/$SNAPROOT/snap
client=$TESTDIR/client

function cleanup
{
	grep -q " $client nfs" /proc/mounts && log_must umount -f $client
	exportfs -u 127.0.0.1:$fs 2>/dev/null
	# nfsd can keep a file system of any type busy long after it has been
	# unexported.  It lets go when its last thread exits.
	echo 0 >/proc/fs/nfsd/threads
	echo $threads >/proc/fs/nfsd/threads
	# First, so the snapshot doesn't expire while the pool is destroyed.
	restore_tunable EXPIRE_SNAPSHOT
	destroy_pool $TESTPOOL
	rmdir $client
}

# The ID of the snapshot's mount on the server; a new mount gets a new one.
function snap_mount_id
{
	awk -v mp=$mp '$5 == mp { print $1 }' /proc/self/mountinfo
}

function poll_snapshot # version source path call
{
	typeset vers=$1 src=$2 path=$3 call=$4
	typeset id

	log_must mount -t nfs -o vers=$vers,ro,soft,noac,nolock \
	    127.0.0.1:$src $client
	log_must test -f $client/$path/file
	id=$(snap_mount_id)
	log_must test -n "$id"

	log_must python3 -c '
import os, sys, time
call = getattr(os, sys.argv[2])
fd = os.open(sys.argv[1], os.O_RDONLY | os.O_DIRECTORY)
end = time.monotonic() + 6
while time.monotonic() < end:
    call(fd)
    time.sleep(0.25)
' $client/$path $call
	log_must test "$(snap_mount_id)" == "$id"
	log_note "NFSv$vers: $call kept the snapshot mounted"

	log_must umount $client
	for i in {1..20}; do
		[[ -z "$(snap_mount_id)" ]] && return
		sleep 1
	done
	log_fail "NFSv$vers: the snapshot didn't expire after the client left"
}

log_onexit cleanup

# Set snapshot expiry time to something we can test sanely.
log_must set_tunable64 EXPIRE_SNAPSHOT 2

create_pool $TESTPOOL $DISKS
log_must zfs create -o snapdir=visible -o mountpoint=$fs $TESTPOOL/$TESTFS
log_must touch $fs/file
log_must zfs snapshot $TESTPOOL/$TESTFS@snap
log_must mkdir $client
log_must exportfs -o ro,crossmnt,no_subtree_check,no_root_squash \
    127.0.0.1:$fs

for call in fstat fstatvfs; do
	poll_snapshot 3 $mp "" $call
	poll_snapshot 4.2 $fs $SNAPROOT/snap $call
done

log_pass "An NFS client polling a snapshot keeps it mounted."
