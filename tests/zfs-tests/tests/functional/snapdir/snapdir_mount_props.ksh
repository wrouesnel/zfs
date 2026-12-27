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
# When exec, setuid or devices change on a file system, they change in its
# mounted snapshots too, below .zfs/snapshot and mounted with mount(8).
#
# STRATEGY:
# For each of the properties, check the mount options and what the snapshot
# does, not what "zfs get" says:
# 1. Mount the snapshot, and change the property on its file system and on
#    the parent of that.
# 2. Check that a value of the file system itself isn't changed by its
#    parent, and that other options of the snapshot's mount stay.
# 3. Check that nosuid below .zfs stays when setuid is turned on, as it can
#    come from zfs_snapshot_no_setuid.
# 4. Check that a snapshot mounted in two places changes in both.
#

verify_runnable "global"

parent=$TESTPOOL/parent
fs=$parent/fs
snap=$fs@snap
fsdir=$TESTDIR/fs
autodir=$fsdir/$SNAPROOT/snap
mntdir=$TESTDIR/snapmnt
props="exec setuid devices"

save_tunable SNAPSHOT_NO_SETUID

function cleanup
{
	restore_tunable SNAPSHOT_NO_SETUID
	unmount_snap
	destroy_pool $TESTPOOL
	for d in $mntdir $mntdir.2; do
		[[ -d $d ]] && log_must rmdir $d
	done
}

function unmount_snap
{
	typeset d

	for d in $(get_mount_paths $snap); do
		log_must umount $d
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

# expect directory property on|off
function expect
{
	typeset flags flag=on does=off

	flags=",$(awk -v dir=$1 '$5 == dir { f = $6 } END { print f }' \
	    /proc/self/mountinfo),"
	case $2 in
	exec)
		[[ $flags == *,noexec,* ]] && flag=off
		$1/prog && does=on
		;;
	setuid)
		[[ $flags == *,nosuid,* ]] && flag=off
		[[ $(sudo -u nobody $1/id -u) == 0 ]] && does=on
		;;
	devices)
		[[ $flags == *,nodev,* ]] && flag=off
		dd if=$1/zero of=/dev/null bs=1 count=1 && does=on
		;;
	esac
	[[ $flag == $3 && $does == $3 ]] ||
	    log_fail "$2 on $1: flag $flag, in force $does, expected $3"
	log_must cmp $1/prog $fsdir/prog
}

log_assert "Mounted snapshots follow exec, setuid and devices"
log_onexit cleanup

log_must set_tunable64 SNAPSHOT_NO_SETUID 0
create_pool $TESTPOOL $DISKS
log_must zfs create -o mountpoint=none $parent
log_must zfs create -o mountpoint=$fsdir $fs
log_must cp $(whence -p true) $fsdir/prog
log_must cp $(whence -p id) $fsdir/id
log_must chmod 755 $fsdir/prog
log_must chmod 4755 $fsdir/id
log_must mknod -m 666 $fsdir/zero c 1 5
log_must zfs snapshot $snap
log_must mkdir -p $mntdir $mntdir.2

for prop in $props; do
	for how in auto manual; do
		for ds in $fs $parent; do
			log_note "$prop, $how, changed on $ds"
			mount_snap $how
			expect $dir $prop on
			log_must zfs set $prop=off $ds
			expect $dir $prop off
			log_must zfs set $prop=on $ds
			if [[ $how == auto && $prop == setuid ]]; then
				expect $dir $prop off
				mount_snap $how
			fi
			expect $dir $prop on
			log_must zfs set $prop=off $ds
			log_must zfs inherit $prop $ds
			[[ $how == auto && $prop == setuid ]] && mount_snap $how
			expect $dir $prop on
		done

		log_note "$prop, $how, with a value of the file system itself"
		log_must zfs set $prop=on $fs
		log_must zfs set $prop=off $parent
		expect $dir $prop on
		log_must zfs inherit $prop $parent
		log_must zfs inherit $prop $fs
		expect $dir $prop on
	done
done

log_note "other options stay"
mount_snap manual noexec
log_must zfs set devices=off $fs
expect $dir devices off
expect $dir exec off
log_must zfs inherit devices $fs
expect $dir devices on
expect $dir exec off

log_note "zfs_snapshot_no_setuid"
log_must set_tunable64 SNAPSHOT_NO_SETUID 1
mount_snap auto
expect $dir setuid off
log_must zfs set setuid=off $fs
log_must zfs set setuid=on $fs
expect $dir setuid off
log_must set_tunable64 SNAPSHOT_NO_SETUID 0

log_note "mounted in two places"
unmount_snap
log_must mount -t zfs $snap $mntdir
log_must mount -t zfs $snap $mntdir.2
log_must zfs set exec=off $parent
expect $mntdir exec off
expect $mntdir.2 exec off
log_must zfs inherit exec $parent
expect $mntdir exec on
expect $mntdir.2 exec on

log_pass "Mounted snapshots follow exec, setuid and devices"
