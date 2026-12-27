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
#	When a property that is a mount option changes, it changes in the
#	mounted descendants that inherit it, and in no others.
#
# STRATEGY:
#	For setuid, exec, devices, relatime, atime and readonly, check the
#	flags of the mounts (Linux) and what the file systems do, not what
#	"zfs get" says:
#	1. Set the property on a file system.  It changes in a mounted child
#	   with an open file, a grandchild and a legacy file system, but not
#	   in a child with a value of its own, nor below that one.
#	2. Mount them again.  Nothing changes.
#	3. Inherit the property again.  The old value is back in all of them.
#	4. Do 1 and 3 on a file system that isn't mounted itself.
#	5. A temporary mount option of a child stays when other properties
#	   change, and when the property is set to the value it has.
#	6. Descendants that aren't mounted, or whose key isn't loaded, don't
#	   matter.
#	7. If another file system is mounted over a child, there is a warning,
#	   the property is set, and the other file system isn't changed.
#

verify_runnable "global"

TOP=$TESTPOOL/mntopt
PAR=$TOP/par
DIR=$TEST_BASE_DIR/mntopt.$$
props="setuid exec atime readonly relatime"
is_linux && props="$props devices"

function cleanup
{
	exec 9>&-
	is_linux && mountpoint -q $DIR/par/hidden/over &&
	    umount $DIR/par/hidden/over
	is_linux && [[ $(stat -f -c %T $DIR/par/hidden) == tmpfs ]] &&
	    umount $DIR/par/hidden
	for d in $DIR.legacy1 $DIR.legacy2; do
		ismounted $d && umount $d
	done
	datasetexists $TOP && destroy_dataset $TOP -r
	rm -rf $DIR $DIR.legacy1 $DIR.legacy2 $DIR.err
}

function atime_of
{
	if is_freebsd; then stat -f %a $1; else stat -c %X $1; fi
}

# The options of the (last) mount on directory $1, on Linux
function mount_flags
{
	awk -v dir=$1 '$5 == dir { flags = $6 } END { print flags }' \
	    /proc/self/mountinfo
}

function flag_value # directory property
{
	typeset flags=",$(mount_flags $1),"
	case $2 in
	setuid)		[[ $flags == *,nosuid,* ]] && echo off || echo on ;;
	exec)		[[ $flags == *,noexec,* ]] && echo off || echo on ;;
	devices)	[[ $flags == *,nodev,* ]] && echo off || echo on ;;
	atime)		[[ $flags == *,noatime,* ]] && echo off || echo on ;;
	relatime)	[[ $flags == *,relatime,* ]] && echo on || echo off ;;
	esac
}

# What the file system on directory $1 does
function in_force # directory property
{
	typeset ret=off before
	case $2 in
	setuid)
		[[ $(sudo -u nobody $1/id -u 2> /dev/null) == 0 ]] && ret=on
		;;
	exec)
		$1/true 2> /dev/null && ret=on
		;;
	devices)
		dd if=$1/zero of=/dev/null bs=1 count=1 2> /dev/null && ret=on
		;;
	atime)
		touch -a -t 202001010000 $1/file || log_fail "can't set atime"
		before=$(atime_of $1/file)
		cat $1/file > /dev/null
		(($(atime_of $1/file) != before)) && ret=on
		;;
	relatime)
		# After the first read the access time is newer than the last
		# change, so with relatime a second one doesn't move it.
		cat $1/file > /dev/null
		sleep 1.1
		before=$(atime_of $1/file)
		sleep 1.1
		cat $1/file > /dev/null
		(($(atime_of $1/file) == before)) && ret=on
		;;
	readonly)
		touch $1/other 2> /dev/null || ret=on
		;;
	esac
	echo $ret
}

function expect # directory property value description
{
	typeset value
	# readonly is also a flag of the file system, which is enough.
	if is_linux && [[ $2 != readonly ]]; then
		value=$(flag_value $1 $2)
		[[ $value == $3 ]] ||
		    log_fail "$4: the flag for $2 on $1 is $value, not $3"
	fi
	# This one is slow, one child is enough.
	[[ $2 == relatime && $1 != $DIR/par/child ]] && return
	[[ $2 == setuid && -n $no_setuid ]] && return
	value=$(in_force $1 $2)
	[[ $value == $3 ]] || log_fail "$4: $2 is $value on $1, not $3"
}

function expect_all # property value old-value description
{
	typeset d
	for d in par par/child par/child/grand; do
		expect $DIR/$d $1 $2 "$4"
	done
	for d in $legacy; do
		expect $d $1 $2 "$4, legacy"
	done
	for d in par/own par/own/below; do
		expect $DIR/$d $1 $3 "$4, value of its own"
	done
}

function fill # directory
{
	log_must cp $(whence -p id) $(whence -p true) $1
	log_must chmod 755 $1 $1/true
	log_must chmod 4755 $1/id
	log_must eval "echo contents > $1/file"
	is_linux && log_must mknod $1/zero c 1 5
}

log_assert "A changed mount option takes effect in mounted descendants" \
	"that inherit it"
log_onexit cleanup

log_must zfs create -o mountpoint=$DIR -o canmount=off -o setuid=on \
    -o exec=on -o devices=on -o atime=on -o relatime=off -o readonly=off $TOP
log_must zfs create $PAR
log_must zfs create $PAR/child
log_must zfs create $PAR/child/grand
log_must zfs create $PAR/own
log_must zfs create $PAR/own/below
log_must zfs create -o mountpoint=legacy $PAR/legacy
log_must zfs create -o canmount=noauto $PAR/unmounted
log_must eval "echo password | zfs create -o encryption=on \
    -o keyformat=passphrase $PAR/locked"
log_must zfs unmount $PAR/locked
log_must zfs unload-key $PAR/locked

legacy="$DIR.legacy1"
is_linux && legacy="$legacy $DIR.legacy2"
for d in $legacy; do
	log_must mkdir -p $d
	log_must mount -t zfs $PAR/legacy $d
done
for d in $DIR/par $DIR/par/child $DIR/par/child/grand $DIR/par/own \
    $DIR/par/own/below $DIR.legacy1; do
	fill $d
done

# Some systems have an "id" that gives up the rights of a set-user-ID program.
no_setuid=
if [[ $(in_force $DIR/par setuid) != on ]]; then
	log_note "id can't be used to check setuid"
	no_setuid=1
fi

for prop in $props; do
	[[ $prop == readonly || $prop == relatime ]] && old=off || old=on
	[[ $old == on ]] && new=off || new=on
	what="$prop $old to $new"

	log_must zfs set $prop=$old $PAR/own
	expect_all $prop $old $old "$what, before"

	# A writer keeps the child busy.
	exec 9>> $DIR/par/child/file
	log_must eval "zfs set $prop=$new $PAR 2> $DIR.err"
	log_mustnot test -s $DIR.err
	expect_all $prop $new $old "$what, set"
	log_must zfs set $prop=$new $PAR
	expect_all $prop $new $old "$what, set again"
	exec 9>&-

	log_must zfs unmount $PAR/child
	log_must zfs mount $PAR/child
	log_must zfs mount $PAR/child/grand
	expect_all $prop $new $old "$what, mounted again"
	log_must zfs inherit $prop $PAR
	expect_all $prop $old $old "$what, inherited"

	log_must zfs set $prop=$new $TOP
	expect_all $prop $new $old "$what, on an unmounted parent"
	log_must zfs set $prop=$old $TOP
	expect_all $prop $old $old "$what, back on an unmounted parent"
	log_must zfs inherit $prop $PAR/own
done

# Several at once
log_must zfs set setuid=off exec=off readonly=on $PAR
for d in par par/child par/child/grand par/own/below; do
	expect $DIR/$d setuid off "several"
	expect $DIR/$d exec off "several"
	expect $DIR/$d readonly on "several"
done
log_must zfs set setuid=on exec=on readonly=off $PAR
for d in par par/child par/child/grand par/own/below; do
	expect $DIR/$d setuid on "several, back"
	expect $DIR/$d exec on "several, back"
	expect $DIR/$d readonly off "several, back"
done

if is_linux; then
	# Temporary mount options
	log_must zfs unmount $PAR/child
	log_must zfs mount -o nosuid,noatime $PAR/child
	log_must zfs mount $PAR/child/grand
	log_must zfs set exec=off $PAR
	log_must zfs set relatime=on $PAR
	log_must zfs set setuid=on $PAR
	expect $DIR/par/child exec off "temporary options"
	expect $DIR/par/child setuid off "temporary options"
	expect $DIR/par/child atime off "temporary options"
	expect $DIR/par/child/grand exec off "below temporary options"
	expect $DIR/par/child/grand atime on "below temporary options"
	log_must zfs set exec=on $PAR
	expect $DIR/par/child exec on "temporary options, back"
	expect $DIR/par/child/grand setuid on "below temporary options"
	expect $DIR/par/child setuid off "temporary options, back"
	expect $DIR/par/child atime off "temporary options, back"

	# Another file system over a child
	log_must zfs create $PAR/hidden
	log_must mount -t tmpfs -o nosuid,noexec tmpfs $DIR/par/hidden
	flags=$(mount_flags $DIR/par/hidden)
	log_must eval "zfs set setuid=off $PAR 2> $DIR.err"
	log_must grep -q "warning: .*$PAR/hidden" $DIR.err
	log_must eval "zfs set setuid=on $PAR 2> $DIR.err"
	# It still has the old mount options, which are right again.
	log_mustnot test -s $DIR.err
	log_must test "$(mount_flags $DIR/par/hidden)" == "$flags"
	expect $DIR/par/child/grand setuid on "with a hidden child"
	log_must umount $DIR/par/hidden
	log_must eval "zfs set setuid=off $PAR 2> $DIR.err"
	log_mustnot test -s $DIR.err
	expect $DIR/par/child/grand setuid off "without a hidden child"
fi

log_pass "A changed mount option takes effect in mounted descendants" \
	"that inherit it"
