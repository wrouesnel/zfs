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
. $STF_SUITE/tests/functional/cli_root/zfs_mount/zfs_mount.kshlib

#
# DESCRIPTION:
#	"zfs rollback" and "zfs receive -F" of a mounted file system don't
#	change how it is mounted: neither a property that was set since, nor
#	a temporary mount option.
#
# STRATEGY:
#	For readonly, atime, relatime and xattr, with both values, check what
#	the file system does (not only what "zfs get" says) after a rollback
#	and after a forced receive:
#	1. The property was changed while it was mounted.
#	2. The same, with a rollback or receive between the two values, as for
#	   a replica that is read-only until it takes over.
#	3. The property was changed on the parent (not relatime).
#	4. A temporary mount option is in force.
#	5. The property was changed after a temporary option.
#	6. For readonly, 1 and 2 with a legacy mount, and a remount.
#

verify_runnable "global"

PARENT=$TESTPOOL/options
DIR=$TEST_BASE_DIR/options.$$
STREAM=$TEST_BASE_DIR/options.stream.$$

function cleanup
{
	datasetexists $PARENT && destroy_dataset $PARENT -r
	rm -rf $DIR $STREAM
}

# Prints the time $1 hours ago for touch -t.
function hours_ago
{
	if is_freebsd; then
		date -v-$1H +%Y%m%d%H%M.%S
	else
		date -d "$1 hours ago" +%Y%m%d%H%M.%S
	fi
}

function atime_of
{
	if is_freebsd; then stat -f %a $1; else stat -c %X $1; fi
}

# What is in force in the file system?
function in_force # property
{
	typeset file=$DIR/file ret=off before
	case $1 in
	readonly)
		touch $DIR/other 2> /dev/null || ret=on
		;;
	atime)
		touch -a -t $(hours_ago 48) $file || log_fail "can't set atime"
		before=$(atime_of $file)
		cat $file > /dev/null
		(($(atime_of $file) != before)) && ret=on
		;;
	relatime)
		# After the first read the access time is newer than the last
		# change, so with relatime a second one doesn't move it.
		cat $file > /dev/null
		sleep 1.1
		before=$(atime_of $file)
		sleep 1.1
		cat $file > /dev/null
		(($(atime_of $file) == before)) && ret=on
		;;
	xattr)
		set_xattr test 1 $file > /dev/null 2>&1 && ret=on
		;;
	esac
	echo $ret
}

function option_for # property value
{
	case $1=$2 in
	readonly=on)	echo ro ;;
	readonly=off)	echo rw ;;
	atime=on)	echo atime ;;
	atime=off)	echo noatime ;;
	relatime=on)	echo relatime ;;
	relatime=off)	echo strictatime ;;
	xattr=on)	echo xattr ;;
	xattr=off)	echo noxattr ;;
	esac
}

# Make file system $FS for operation $1, with a file that is older than two days
function prepare # rollback|receive
{
	datasetexists $PARENT && log_must destroy_dataset $PARENT -r
	log_must zfs create -o mountpoint=none $PARENT
	log_must zfs create -o mountpoint=$DIR $PARENT/fs
	log_must eval "echo contents > $DIR/file"
	log_must touch -m -t $(hours_ago 72) $DIR/file
	log_must zfs snapshot $PARENT/fs@1
	FS=$PARENT/fs
	if [[ $1 == receive ]]; then
		log_must zfs unmount $PARENT/fs
		log_must zfs set mountpoint=none $PARENT/fs
		log_must zfs snapshot $PARENT/fs@2
		log_must eval "zfs send -i @1 $PARENT/fs@2 > $STREAM"
		FS=$PARENT/copy
		log_must eval "zfs send $PARENT/fs@1 | \
		    zfs receive -o mountpoint=$DIR $FS"
	fi
	log_must mounted $FS
}

# Replace the contents of the file system while it is mounted.
function replace # rollback|receive
{
	if [[ $1 == rollback ]]; then
		log_must zfs rollback $FS@1
	else
		log_must zfs rollback -r $FS@1
		log_must eval "zfs receive -F $FS < $STREAM"
	fi
}

function expect # property value description
{
	typeset value=$(in_force $1)
	[[ $value == $2 ]] || log_fail "$3: $1 is $value, not $2"
	log_note "$3: $1 is $value"
}

log_assert "A rollback or a receive doesn't change how a file system is mounted"
log_onexit cleanup

for op in rollback receive; do
	for prop in readonly atime relatime xattr; do
		for new in on off; do
			[[ $new == on ]] && old=off || old=on
			what="$op, $prop $old to $new"

			prepare $op
			log_must zfs set $prop=$old $FS
			log_must zfs set $prop=$new $FS
			replace $op
			expect $prop $new "$what"

			log_must zfs set $prop=$old $FS
			replace $op
			expect $prop $old "$what, back"
			log_must zfs set $prop=$new $FS
			expect $prop $new "$what, twice, before"
			replace $op
			expect $prop $new "$what, twice"

			if [[ $prop != relatime ]]; then
				log_must zfs inherit $prop $FS
				log_must zfs set $prop=$old $PARENT
				replace $op
				expect $prop $old "$what, back, inherited"
				log_must zfs set $prop=$new $PARENT
				replace $op
				expect $prop $new "$what, inherited"
			fi

			log_must zfs unmount $FS
			# FreeBSD has no option for relatime, and doesn't honour
			# all of the others.
			if is_freebsd && { [[ $prop == relatime ]] ||
			    ! zfs mount -o $(option_for $prop $old) $FS ||
			    [[ $(in_force $prop) != $old ]]; }; then
				log_note "no option $prop $old"
				continue
			elif is_linux; then
				log_must zfs mount -o $(option_for $prop $old) \
				    $FS
			fi
			expect $prop $old "$what, temporary $old, before"
			replace $op
			expect $prop $old "$what, temporary $old"
			replace $op
			expect $prop $old "$what, temporary $old, twice"
			log_must zfs set $prop=$new $FS
			expect $prop $new "$what, set after temporary, before"
			replace $op
			expect $prop $new "$what, set after temporary"
		done
	done

	# readonly with a legacy mount
	prepare $op
	log_must zfs set mountpoint=legacy $FS
	log_must mkdir -p $DIR
	for new in off on off; do
		log_must zfs set readonly=$new $FS
		ismounted $FS || log_must mount_default $FS $DIR
		expect readonly $new "$op, legacy, before"
		replace $op
		expect readonly $new "$op, legacy"
	done
	log_must remount_ro $FS $DIR
	replace $op
	expect readonly on "$op, legacy, remounted ro"
	log_must remount_rw $FS $DIR
	expect readonly off "$op, legacy, remounted rw, before"
	replace $op
	expect readonly off "$op, legacy, remounted rw"
	log_must umount $DIR
done

log_pass "A rollback or a receive doesn't change how a file system is mounted"
