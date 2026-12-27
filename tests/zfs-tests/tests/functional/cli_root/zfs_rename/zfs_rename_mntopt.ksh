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
. $STF_SUITE/include/mount_options.shlib

#
# DESCRIPTION:
#	A file system that is renamed to another parent has the mount options
#	that it inherits there, whether it was mounted again or not.
#
# STRATEGY:
#	1. Rename a mounted file system with children between a parent with
#	   the restrictive values and one with the permissive ones, with and
#	   without -u, with an inherited, an own and a legacy mountpoint.  A
#	   file is open for writing if it isn't unmounted.
#	2. The values of the new parent are in force in the file system and
#	   its children, but not in a child with values of its own.
#	3. Temporary mount options stay if the values are the same in the new
#	   parent (Linux).
#	4. If another file system is mounted over a child, there is a warning,
#	   the rename succeeds, and the other one isn't changed (Linux).
#	5. A file system that isn't mounted can be renamed.
#

verify_runnable "global"

TOP=$TESTPOOL/renopt
DIR=$TEST_BASE_DIR/renopt.$$
LEG=$DIR.legacy

function cleanup
{
	exec 9>&-
	is_linux && [[ $(stat -f -c %T $DIR/b/fs/child) == tmpfs ]] &&
	    umount $DIR/b/fs/child
	is_linux && [[ $(stat -f -c %T $DIR/a/fs/child) == tmpfs ]] &&
	    umount $DIR/a/fs/child
	for d in $LEG.child $LEG; do
		ismounted $d && umount $d
	done
	datasetexists $TOP && destroy_dataset $TOP -r
	rm -rf $DIR $DIR.own $LEG $LEG.child $DIR.err
}

# Create a/fs, a/fs/child (legacy if fs isn't), a/fs/kid and a/fs/fixed
function setup_fs # mountpoint
{
	datasetexists $TOP/a/fs && destroy_dataset $TOP/a/fs -r
	datasetexists $TOP/b/fs && destroy_dataset $TOP/b/fs -r
	log_must rm -rf $DIR/a/fs $DIR/b/fs
	# The new parent may be read-only when the file system arrives.
	log_must mkdir $DIR/b/fs
	case $1 in
	inherited)	log_must zfs create $TOP/a/fs; dir=$DIR/a/fs ;;
	own)		log_must zfs create -o mountpoint=$DIR.own $TOP/a/fs
			dir=$DIR.own ;;
	legacy)		log_must zfs create -o mountpoint=legacy $TOP/a/fs
			log_must mount -t zfs $TOP/a/fs $LEG
			dir=$LEG ;;
	esac
	log_must zfs create -o mountpoint=legacy $TOP/a/fs/child
	log_must mount -t zfs $TOP/a/fs/child $LEG.child
	dirs="$dir $LEG.child"
	if [[ $1 != legacy ]]; then
		log_must zfs create $TOP/a/fs/kid
		log_must zfs create $(mntopt_args -o $from) $TOP/a/fs/fixed
		dirs="$dirs $dir/kid"
	fi
}

log_assert "A renamed file system has the mount options of its new parent"
log_onexit cleanup

log_must mkdir -p $LEG $LEG.child
log_must zfs create -o mountpoint=$DIR -o canmount=off \
    $(for g in $MNTOPT_GROUPS; do
	mntopt_args -o $(mntopt_values $g permissive)
    done) $TOP
log_must zfs create $TOP/a
log_must zfs create $TOP/b
mntopt_fill $DIR/a
mntopt_check_setuid $DIR/a

for group in $MNTOPT_GROUPS; do
	for way in restrictive permissive; do
		to=$(mntopt_values $group $way)
		from=$(mntopt_values $group $(mntopt_reverse $way))
		for mntpt in inherited own legacy; do for opt in "" -u; do
			what="$way, $mntpt mountpoint, ${opt:-without -u}"
			log_note "== $what"
			log_must zfs set readonly=off $TOP/a
			log_must zfs set readonly=off $TOP/b
			setup_fs $mntpt
			mntopt_fill $dirs
			fixed=
			if [[ $mntpt != legacy ]]; then
				log_must zfs inherit readonly $TOP/a/fs/fixed
				mntopt_fill $dir/fixed
				log_must zfs set $from $TOP/a/fs/fixed
				fixed=$dir/fixed
			fi
			log_must zfs set $from $TOP/a
			log_must zfs set $to $TOP/b
			for d in $dirs $fixed; do
				mntopt_expect "$what, before" $d $from
			done

			busy=
			if [[ $mntpt == legacy || $opt == -u ]] &&
			    [[ $from != *readonly=on* ]]; then
				exec 9>> $dir/file
				busy=1
			fi
			log_must eval "zfs rename $opt $TOP/a/fs $TOP/b/fs" \
			    "2> $DIR.err"
			log_mustnot test -s $DIR.err
			if [[ $mntpt == inherited && -z $opt ]]; then
				dirs="$DIR/b/fs $DIR/b/fs/kid $LEG.child"
				fixed=$DIR/b/fs/fixed
			fi
			for d in $dirs; do
				mntopt_expect "$what" $d $to
			done
			[[ -z $fixed ]] ||
			    mntopt_expect "$what, own values" $fixed $from
			[[ -z $busy ]] || exec 9>&-
			for d in $LEG.child $LEG; do
				ismounted $d && log_must umount $d
			done
		done; done
		for p in $(mntopt_args "" $from); do
			log_must zfs inherit ${p%=*} $TOP/a
			log_must zfs inherit ${p%=*} $TOP/b
		done
	done
done

if is_linux; then
	# Temporary mount options, with the same values in both parents
	from=
	setup_fs inherited
	log_must zfs unmount $TOP/a/fs
	log_must zfs mount -o nosuid,noexec,noatime $TOP/a/fs
	log_must zfs mount -o nodev $TOP/a/fs/kid
	log_must zfs rename -u $TOP/a/fs $TOP/b/fs
	mntopt_expect "temporary options" $DIR/a/fs setuid=off exec=off
	for o in nosuid noexec noatime; do
		[[ ,$(mntopt_flags $DIR/a/fs), == *,$o,* ]] ||
		    log_fail "$o is gone"
	done
	[[ ,$(mntopt_flags $DIR/a/fs/kid), == *,nodev,* ]] ||
	    log_fail "nodev is gone"

	# Another value changes, and the temporary ones stay.
	log_must zfs set relatime=on $TOP/a
	log_must zfs rename -u $TOP/b/fs $TOP/a/fs
	[[ ,$(mntopt_flags $DIR/a/fs/kid), == *,nodev,*relatime,* ]] ||
	    log_fail "nodev is gone or relatime isn't set"
	mntopt_expect "temporary options" $DIR/a/fs setuid=off exec=off
	log_must zfs inherit relatime $TOP/a
	log_must umount $LEG.child

	# Another file system over a child
	setup_fs inherited
	log_must zfs create $TOP/a/fs/hidden
	log_must zfs set exec=off setuid=off $TOP/b
	log_must zfs unmount $TOP/a/fs/kid
	log_must zfs set mountpoint=$dir/child $TOP/a/fs/kid
	ismounted $TOP/a/fs/kid || log_must zfs mount $TOP/a/fs/kid
	log_must mount -t tmpfs tmpfs $dir/child
	flags=$(mntopt_flags $dir/child)
	log_must eval "zfs rename -u $TOP/a/fs $TOP/b/fs 2> $DIR.err"
	log_must grep -q "warning: .*$TOP/b/fs/kid" $DIR.err
	log_must test "$(mntopt_flags $dir/child)" == "$flags"
	mntopt_expect "with a hidden child" $dir exec=off
	mntopt_expect "with a hidden child" $dir/hidden exec=off
	log_must umount $dir/child
	log_must umount $LEG.child
fi

# Not mounted
from=
setup_fs inherited
log_must umount $LEG.child
log_must zfs unmount $TOP/a/fs
log_must zfs set exec=off $TOP/b
log_must eval "zfs rename $TOP/a/fs $TOP/b/fs 2> $DIR.err"
log_must eval "zfs rename -u $TOP/b/fs $TOP/a/fs 2>> $DIR.err"
log_mustnot test -s $DIR.err
log_mustnot ismounted $TOP/a/fs

log_pass "A renamed file system has the mount options of its new parent"
