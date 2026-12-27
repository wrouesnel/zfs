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
# Copyright (c) 2026, Will Rouesnel <wrouesnel@wrouesnel.com>. All rights
# reserved.
#

. $STF_SUITE/tests/functional/snapdir/snapdir.kshlib
. $STF_SUITE/tests/functional/snapdir/snapdir.cfg

#
# DESCRIPTION:
# On FreeBSD, the setuid property of a dataset applies to a snapshot that is
# mounted with mount(8).  Below .zfs/snapshot, set-id programs never change
# the uid.
#
# STRATEGY:
# 1. Snapshot a file system with a set-id copy of id(1) in it.
# 2. Mount the snapshot with mount(8), with setuid on and off, set on the
#    file system and on its parent, before and after the mount, and with the
#    mount option nosuid.  Check which effective uid the program gets when
#    another user runs it.
# 3. Do the same below .zfs/snapshot.
#

verify_runnable "global"

parent=$TESTPOOL/parent
fs=$parent/fs
snap=$fs@snap
fsdir=$TESTDIR/fs
autodir=$fsdir/$SNAPROOT/snap
mntdir=$TESTDIR/snapmnt

function cleanup
{
	unmount_snap
	destroy_pool $TESTPOOL
	[[ -d $mntdir ]] && log_must rmdir $mntdir
}

function unmount_snap
{
	typeset dir

	for dir in $(get_mount_paths $snap); do
		log_must umount $dir
	done
}

# mount_snap auto|manual [option]: sets $dir
function mount_snap
{
	unmount_snap
	if [[ $1 == auto ]]; then
		dir=$autodir
		log_must ls $dir/id
	else
		dir=$mntdir
		log_must mount -t zfs ${2:+-o $2} $snap $dir
	fi
	log_must test "$(get_mount_paths $snap)" == "$dir"
}

# check on|off: does the set-id program in the snapshot change the uid?
# Below .zfs/snapshot it never does.
function check
{
	typeset uid=$(id -u nobody)

	[[ $1 == on && $dir != $autodir ]] && uid=0
	log_must test "$(sudo -u nobody $dir/id -u)" == "$uid"
}

function reset_props
{
	log_must zfs inherit setuid $fs
	log_must zfs inherit setuid $parent
}

log_assert "The setuid property of a dataset applies to its snapshots"
log_onexit cleanup

create_pool $TESTPOOL $DISKS
log_must zfs create -o mountpoint=none $parent
log_must zfs create -o mountpoint=$fsdir $fs
log_must cp $(whence -p id) $fsdir/id
log_must chmod 4755 $fsdir/id
log_must zfs snapshot $snap
log_must mkdir -p $mntdir

for how in manual auto; do
	for ds in $fs $parent; do
		log_note "$how: setuid is off on $ds at the mount"
		log_must zfs set setuid=off $ds
		mount_snap $how
		check off
		log_must zfs set setuid=on $ds
		check on

		log_note "$how: setuid changes on $ds after the mount"
		reset_props
		mount_snap $how
		check on
		log_must zfs set setuid=off $ds
		check off
		log_must zfs inherit setuid $ds
		check on
	done
done

log_note "the mount option nosuid"
mount_snap manual nosuid
check off

log_pass "The setuid property of a dataset applies to its snapshots"
