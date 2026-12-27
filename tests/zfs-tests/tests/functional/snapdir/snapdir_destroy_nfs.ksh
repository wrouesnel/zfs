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
# Verify that a snapshot can be destroyed right after it was read over NFS,
# that this doesn't disturb the clients of other exports, and that no destroy
# keeps the kernel from flushing the NFS server's caches afterwards.
#
# Strategy:
# 1. Export two file systems over loopback, one of them with snapshots.
# 2. Mount the other file system over NFS and open a file on it.
# 3. Read a file in a snapshot over NFS and unmount that client.
# 4. The first attempt to destroy the snapshot must succeed.
# 5. The other client can still read the open file, open another one, and
#    write.
# 6. Do 2 to 5 with NFSv3 and with NFSv4.2.
# 7. Read a snapshot right after a flush, and destroy it in the same second.
#    That must succeed too.
# 8. Put flushing off for some seconds.  A destroy of a snapshot that was read
#    over NFS is refused then, but must not put it off any further, and it must
#    succeed after that time.
# 9. Destroy many snapshots that each have an open file.  That is refused, but
#    must not put flushing off.  So a file system on another pool that is used
#    over NFS afterwards can still be unmounted, and that pool exported.
#

. $STF_SUITE/tests/functional/snapdir/snapdir.kshlib
. $STF_SUITE/tests/functional/snapdir/snapdir.cfg

verify_runnable "global"

log_assert "Verify that a snapshot can be destroyed after it was read over NFS"

check_nfs >/dev/null
grep -q '+4\.2' /proc/fs/nfsd/versions 2>/dev/null || \
    log_unsupported "The NFS server isn't running with version 4.2"
typeset -i threads=$(cat /proc/fs/nfsd/threads)
(( threads > 0 )) || log_unsupported "The NFS server has no threads"

fs=$TESTDIR/fs
other=$TESTDIR/other
client=$TESTDIR/client
other_client=$TESTDIR/other_client
pool2=$TESTPOOL2
pool2_dir=$TESTDIR/pool2
pool2_vdev=$TEST_BASE_DIR/snapdir_destroy_nfs.vdev
holder=

function cleanup
{
	exec 9<&-
	[[ -n $holder ]] && kill $holder && wait $holder
	for dir in $client $other_client; do
		grep -q " $dir nfs" /proc/mounts && log_must umount -f $dir
		[[ -d $dir ]] && log_must rmdir $dir
	done
	exportfs -u 127.0.0.1:$fs 2>/dev/null
	exportfs -u 127.0.0.1:$other 2>/dev/null
	exportfs -u 127.0.0.1:$pool2_dir 2>/dev/null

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
	poolexists $pool2 && destroy_pool $pool2
	log_must rm -f $pool2_vdev
	log_must test "$(cat /proc/fs/nfsd/threads)" == "$threads"
}

# Every flush of one of nfsd's caches sets its flush time to now, or one second
# further ahead if it isn't in the past.  The kernel flushes nothing until that
# time has passed.
function flush_time # cache
{
	cat /proc/net/rpc/$1/flush
}

# How many seconds the later of the two flush times is ahead, 0 or less if none
# is.
function flush_ahead
{
	typeset -i fh=$(flush_time nfsd.fh) exp=$(flush_time nfsd.export)

	echo $(( (fh > exp ? fh : exp) - $(date +%s) ))
}

function wait_flush_time # seconds
{
	for i in $(seq $(($1 * 10))); do
		(( $(flush_ahead) < 0 )) && return 0
		sleep 0.1
	done
	return 1
}

function flush_caches
{
	echo 1 >/proc/net/rpc/nfsd.fh/flush && \
	    echo 1 >/proc/net/rpc/nfsd.export/flush
}

function mount_client # version source dir
{
	log_must timeout -s KILL 60 mount -t nfs \
	    -o vers=$1,soft,nolock 127.0.0.1:$2 $3
}

function test_destroy # version snapshot source path
{
	typeset vers=$1 snap=$2 src=$3 path=$4

	mount_client $vers $other $other_client
	command exec 9<$other_client/held.$snap || log_fail "Cannot open held.$snap"

	# Mount the snapshot on the server first: that the NFS server can do
	# it by itself isn't the subject here.
	log_must test "$(cat $fs/$SNAPROOT/$snap/file)" == "$snap"

	mount_client $vers $src $client
	log_must wait_flush_time 60
	log_must test "$(timeout -s KILL 60 cat $client/$path/file)" == "$snap"
	log_must umount $client

	log_must zfs destroy $TESTPOOL/$TESTFS@$snap
	log_must test -z "$(get_mount_paths $TESTPOOL/$TESTFS@$snap)"

	log_must test "$(timeout -s KILL 60 cat <&9)" == "held $snap"
	exec 9<&-
	log_must test "$(timeout -s KILL 60 cat $other_client/new.$snap)" == \
	    "new $snap"
	log_must timeout -s KILL 60 dd if=/dev/urandom \
	    of=$other_client/written.$snap bs=128k count=8 conv=fsync
	log_must cmp $other_client/written.$snap $other/written.$snap
	log_must umount $other_client
}

log_onexit cleanup

create_pool $TESTPOOL $DISKS
log_must zfs create -o snapdir=visible -o mountpoint=$fs $TESTPOOL/$TESTFS
log_must zfs create -o mountpoint=$other $TESTPOOL/other
for snap in v3 v4 same late; do
	log_must eval "echo $snap > $fs/file"
	log_must zfs snapshot $TESTPOOL/$TESTFS@$snap
	log_must eval "echo held $snap > $other/held.$snap"
	log_must eval "echo new $snap > $other/new.$snap"
done
log_must zfs create -o snapdir=visible -o mountpoint=$TESTDIR/busy \
    $TESTPOOL/busy
log_must eval "echo busy > $TESTDIR/busy/file"
for i in {1..30}; do
	log_must zfs snapshot $TESTPOOL/busy@s$i
done
log_must truncate -s $MINVDEVSIZE $pool2_vdev
log_must zpool create -O mountpoint=$pool2_dir $pool2 $pool2_vdev
log_must eval "echo pool2 > $pool2_dir/file"
log_must mkdir $client $other_client
log_must exportfs -o ro,crossmnt,no_subtree_check,no_root_squash \
    127.0.0.1:$fs
log_must exportfs -o rw,no_subtree_check,no_root_squash 127.0.0.1:$other
log_must exportfs -o ro,no_subtree_check,no_root_squash 127.0.0.1:$pool2_dir

test_destroy 3 v3 $fs/$SNAPROOT/v3 ""
test_destroy 4.2 v4 $fs $SNAPROOT/v4

# In the same second as another flush: the caches are flushed, the snapshot is
# read, which fills them again, and destroyed.
log_must test "$(cat $fs/$SNAPROOT/same/file)" == "same"
mount_client 3 $fs/$SNAPROOT/same $client
log_must wait_flush_time 60
typeset -i now=$(date +%s)
while (( $(date +%s) == now )); do sleep 0.01; done
log_must flush_caches
log_must test "$(timeout -s KILL 60 cat $client/file)" == "same"
log_must umount $client
log_must zfs destroy $TESTPOOL/$TESTFS@same
log_must test -z "$(get_mount_paths $TESTPOOL/$TESTFS@same)"

# With the flush time ahead.
log_must test "$(cat $fs/$SNAPROOT/late/file)" == "late"
for i in {1..20}; do
	log_must flush_caches
done
mount_client 4.2 $fs $client
log_must test "$(timeout -s KILL 60 cat $client/$SNAPROOT/late/file)" == "late"
log_must umount $client
typeset fh=$(flush_time nfsd.fh)
typeset exp=$(flush_time nfsd.export)
log_mustnot_expect "dataset is busy" zfs destroy $TESTPOOL/$TESTFS@late
log_must test $(flush_ahead) -gt 0
log_must test $(flush_time nfsd.fh) == $fh
log_must test $(flush_time nfsd.export) == $exp
log_must wait_flush_time 60
log_must zfs destroy $TESTPOOL/$TESTFS@late

# Many snapshots that no flush can release.
tail -f $TESTDIR/busy/$SNAPROOT/s*/file >/dev/null &
holder=$!
for i in {1..100}; do
	[[ $(ls -l /proc/$holder/fd | grep -c "/s.*/file") == 30 ]] && break
	sleep 0.1
done
log_must test $(ls -l /proc/$holder/fd | grep -c "/$SNAPROOT/s.*/file") == 30
log_must wait_flush_time 60
log_mustnot_expect "dataset is busy" zfs destroy $TESTPOOL/busy@%
log_must test $(flush_ahead) -le 0

# The destroy may have flushed in this very second, so wait for the next one.
log_must wait_flush_time 2
mount_client 3 $pool2_dir $client
log_must test "$(timeout -s KILL 60 cat $client/file)" == "pool2"
log_must umount $client
log_must exportfs -f
log_must umount $pool2_dir
# Not with zfs mount: that runs exportfs -ra, which drops the exports of this
# test.
log_must mount -t zfs -o zfsutil $pool2 $pool2_dir

log_must wait_flush_time 2
mount_client 3 $pool2_dir $client
log_must test "$(timeout -s KILL 60 cat $client/file)" == "pool2"
log_must umount $client
log_must zpool export $pool2

log_pass "A snapshot can be destroyed after it was read over NFS."
