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
# The exec property of a dataset applies to its snapshots, both below
# .zfs/snapshot and mounted with mount(8).
#
# STRATEGY:
# 1. Snapshot a file system with a program in it.
# 2. Mount the snapshot in both ways, with exec on and off, set on the
#    file system and on its parent, and with the mount option noexec.
#    Check that the program runs only if it should, and that the
#    snapshot can be read in any case.
# 3. On FreeBSD, change the property while the snapshot is mounted, and
#    check that the mount follows.
#

verify_runnable "both"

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
		log_must ls $dir/prog
	else
		dir=$mntdir
		log_must mount -t zfs ${2:+-o $2} $snap $dir
	fi
	log_must test "$(get_mount_paths $snap)" == "$dir"
}

# check on|off: does the program in the mounted snapshot run?
function check
{
	log_must cmp $dir/prog $fsdir/prog
	if [[ $1 == on ]]; then
		log_must $dir/prog
	else
		log_mustnot $dir/prog
	fi
	log_must test "$(get_mount_paths $snap)" == "$dir"
}

# Back to the defaults, whatever was set.
function reset_props
{
	typeset ds

	for ds in $fs $parent; do
		log_must zfs inherit exec $ds
	done
}

log_assert "The exec property of a dataset applies to its snapshots"
log_onexit cleanup

create_pool $TESTPOOL $DISKS
log_must zfs create -o mountpoint=none $parent
log_must zfs create -o mountpoint=$fsdir $fs
log_must cp $(whence -p true) $fsdir/prog
log_must chmod 755 $fsdir/prog
log_must zfs snapshot $snap
log_must mkdir -p $mntdir

for how in auto manual; do
	log_note "$how: when the snapshot is mounted"
	mount_snap $how
	check on
	for ds in $fs $parent; do
		unmount_snap
		log_must zfs set exec=off $ds
		mount_snap $how
		check off
		reset_props
	done

	if [[ $how == manual ]]; then
		log_note "$how: an option of the mount wins"
		mount_snap $how noexec
		check off
	fi

	is_freebsd || continue

	log_note "$how: when the property changes"
	reset_props
	mount_snap $how
	check on
	for ds in $fs $parent; do
		log_must zfs set exec=off $ds
		check off
		log_must zfs set exec=on $ds
		check on
		reset_props
		check on
	done

	# A value of the file system itself isn't changed by its parent.
	log_must zfs set exec=on $fs
	log_must zfs set exec=off $parent
	check on
	reset_props
	check on
done

# The file system's own mount option applies below .zfs as well.
unmount_snap
log_must zfs unmount $fs
log_must zfs mount -o noexec $fs
mount_snap auto
check off

log_pass "The exec property of a dataset applies to its snapshots"
