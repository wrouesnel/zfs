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

. $STF_SUITE/include/libtest.shlib

#
# DESCRIPTION:
#	A "zfs inherit mountpoint" or "zfs set mountpoint=..." that the kernel
#	refuses leaves the file systems mounted where they were.
#
# STRATEGY:
#	1. Import a pool read-only, so that no property can be set.
#	2. Try to inherit and to set the mountpoint, and to set canmount=off.
#	   It fails with the reason, and everything is mounted as before.
#	3. Try the same with a legacy file system.  It can't be mounted again
#	   with the options it had, so there is a warning.
#

verify_runnable "global"

POOL=inhfail.$$
FS=$POOL/fs
DIR=$TEST_BASE_DIR/inhfail.$$
ERR=$DIR.err

function cleanup
{
	poolexists $POOL && destroy_pool $POOL
	rm -rf $DIR $DIR.pool $DIR.new $DIR.fs $DIR.legacy $DIR.disk $ERR
}

function expect_mounted # dataset directory
{
	log_must test "$(zfs mount | awk -v ds=$1 '$1 == ds { print $2 }')" \
	    == "$2"
	log_must test "$(<$2/file)" == "$1"
}

function refused # command...
{
	log_mustnot eval "$* 2> $ERR"
	log_note "$(<$ERR)"
	log_must eval "head -n 1 $ERR | grep -q 'pool is read-only'"
}

log_assert "A mountpoint that can't be set or inherited changes no mounts"
log_onexit cleanup

log_must mkdir -p $DIR.disk $DIR.legacy
log_must truncate -s $MINVDEVSIZE $DIR.disk/disk
log_must zpool create -O mountpoint=$DIR.pool $POOL $DIR.disk/disk
log_must zfs create -o mountpoint=$DIR.fs $FS
log_must zfs create $FS/child
log_must zfs create $FS/unmounted
log_must zfs create -o mountpoint=legacy $POOL/legacy
log_must mount -t zfs $POOL/legacy $DIR.legacy
log_must eval "echo $FS > $DIR.fs/file"
log_must eval "echo $FS/child > $DIR.fs/child/file"
log_must eval "echo $POOL/legacy > $DIR.legacy/file"
log_must umount $DIR.legacy
log_must zpool export $POOL
log_must zpool import -o readonly=on -d $DIR.disk $POOL
log_must zfs unmount $FS/unmounted

for cmd in "zfs inherit mountpoint" "zfs inherit -S mountpoint" \
    "zfs set mountpoint=$DIR.new" "zfs set mountpoint=legacy" \
    "zfs set mountpoint=none" "zfs set canmount=off" \
    "zfs set mountpoint=$DIR.new exec=off"; do
	refused $cmd $FS
	log_must test $(wc -l < $ERR) -eq 1
	expect_mounted $FS $DIR.fs
	expect_mounted $FS/child $DIR.fs/child
	log_mustnot ismounted $FS/unmounted
done

for cmd in "zfs inherit mountpoint" "zfs set mountpoint=$DIR.new"; do
	log_must mount -t zfs -o ro $POOL/legacy $DIR.legacy
	expect_mounted $POOL/legacy $DIR.legacy
	refused $cmd $POOL/legacy
	if ismounted $POOL/legacy; then
		log_must umount $DIR.legacy
	else
		log_must grep -q "warning: '$POOL/legacy' was unmounted" $ERR
	fi
	# It wasn't mounted now, so there is nothing to warn about.
	refused $cmd $POOL/legacy
	log_must test $(wc -l < $ERR) -eq 1
	log_mustnot ismounted $POOL/legacy
done

log_pass "A mountpoint that can't be set or inherited changes no mounts"
