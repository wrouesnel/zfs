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
#	Setting or inheriting a property changes the mount option of that
#	property and leaves the temporary mount options of the others alone.
#
# STRATEGY:
#	For atime, exec, readonly and setuid:
#	1. Mount a file system with the option that turns it off (readonly: on)
#	2. Set each of the other properties to both values, and inherit it.
#	   Verify that it takes effect in the file system and in a child that
#	   inherits it, and that the temporary option is still in effect.
#	3. Set the property itself to the value it already has. Verify that
#	   this overrides the temporary option.
#

verify_runnable "global"

FS=$TESTPOOL/$TESTFS/temporary
typeset -A OPT=([atime]=noatime [exec]=noexec [readonly]=ro [setuid]=nosetuid)
is_linux && OPT[setuid]=nosuid

function cleanup
{
	datasetexists $FS && destroy_dataset $FS -r
}

# in_force DATASET PROPERTY: the value that the mounted file system has
function in_force
{
	typeset dir=$(get_prop mountpoint $1) before

	case $2 in
	atime)
		touch -a -t 200001010000 $dir/file 2>/dev/null
		before=$(stat_atime $dir/file)
		cat $dir/file >/dev/null
		[[ $(stat_atime $dir/file) == $before ]] && echo off || echo on
		;;
	exec)
		$dir/prog 2>/dev/null && echo on || echo off
		;;
	readonly)
		touch $dir/new 2>/dev/null && echo off || echo on
		;;
	setuid)
		if is_linux; then
			awk -v m=$dir '$5 == m { print $6 }' /proc/self/mountinfo
		else
			mount | grep " on $dir ("
		fi | grep -q nosuid && echo off || echo on
		;;
	esac
}

function stat_atime
{
	if is_linux; then stat -c %X $1; else stat -f %a $1; fi
}

# verify DATASET PROPERTY VALUE SOURCE
function verify
{
	typeset force=$(in_force $1 $2) src

	[[ $force == $3 ]] || log_fail "$2 of $1 is $force, expected $3"
	[[ $(get_prop $2 $1) == $3 ]] || \
	    log_fail "zfs get $2 $1: $(get_prop $2 $1), expected $3"
	src=$(zfs get -H -o source $2 $1)
	[[ $src == "$4"* ]] || log_fail "source of $2 of $1: $src, expected $4"
}

log_assert "Setting a property keeps the other temporary mount options"
log_onexit cleanup

log_must zfs create $FS
log_must zfs create $FS/child
is_linux && log_must zfs set relatime=off $FS
for fs in $FS $FS/child; do
	dir=$(get_prop mountpoint $fs)
	log_must eval "echo data >$dir/file"
	log_must eval "printf '#!/bin/sh\nexit 0\n' >$dir/prog"
	log_must chmod 755 $dir/prog
done

for temp in atime exec readonly setuid; do
	# A value that zfs set doesn't change, set last, must also take effect
	[[ $temp == readonly ]] && on=off off=on || on=on off=off

	log_must zfs unmount $FS
	log_must zfs mount -o ${OPT[$temp]} $FS
	log_must zfs mount $FS/child
	verify $FS $temp $off temporary

	for prop in atime exec readonly setuid; do
		[[ $prop == $temp ]] && continue
		[[ $prop == readonly ]] && default=off || default=on
		for value in off on inherit; do
			if [[ $value == inherit ]]; then
				log_must zfs inherit $prop $FS
				value=$default source=default
			else
				log_must zfs set $prop=$value $FS
				source=local
			fi
			# On a read-only file system the access time
			# never changes
			if [[ $prop != atime || $temp != readonly ]]; then
				verify $FS $prop $value $source
			fi
			# and it can't be checked while readonly=on
			if [[ $temp != atime || $prop != readonly || \
			    $value == off ]]; then
				verify $FS $temp $off temporary
			fi
			# Linux: a mounted child doesn't follow the parent.
			# FreeBSD: it does, but what is shown for it can be
			# out of date, so only check what it does.
			if is_freebsd && [[ $prop != setuid ]]; then
				force=$(in_force $FS/child $prop)
				[[ $force == $value ]] || log_fail \
				    "$prop of the child is $force, not $value"
			fi
		done
	done

	log_must zfs set $temp=$on $FS
	verify $FS $temp $on local
	log_must zfs inherit $temp $FS
done

log_pass "Setting a property keeps the other temporary mount options"
