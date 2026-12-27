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
#	When "zfs set" can set only some of several properties, the ones that
#	are mount options and were set take effect in the mounted file system
#	and its mounted descendants.
#
# STRATEGY:
#	1. Set mount options together with a quota or a reservation that
#	   can't be set, to the restrictive values and back.  The command
#	   fails, the mount options are in force.
#	2. The same with a mountpoint that can't be used.  A child with a
#	   mountpoint of its own has the new mount options (Linux).
#	3. A temporary mount option stays if its property was set to the value
#	   it has, or wasn't set (Linux).
#

verify_runnable "global"

TOP=$TESTPOOL/partial
FS=$TOP/fs
DIR=$TEST_BASE_DIR/partial.$$

function cleanup
{
	datasetexists $TOP && destroy_dataset $TOP -r
	rm -rf $DIR $DIR.own $DIR.err
}

log_assert "Mount options that a partly failing zfs set did set are in force"
log_onexit cleanup

log_must zfs create -o mountpoint=$DIR -o canmount=off \
    $(for g in $MNTOPT_GROUPS; do
	mntopt_args -o $(mntopt_values $g permissive)
    done) $TOP
log_must zfs create $FS
log_must zfs create $FS/child
log_must zfs create -o mountpoint=$DIR.own $FS/own
mntopt_fill $DIR/fs $DIR/fs/child $DIR.own
mntopt_check_setuid $DIR/fs
log_must dd if=/dev/urandom of=$DIR/fs/data bs=1M count=8
sync_pool $TESTPOOL

for bad in quota=1M reservation=1E; do
	for group in $MNTOPT_GROUPS; do
		for way in restrictive permissive; do
			values=$(mntopt_values $group $way)
			log_mustnot eval \
			    "zfs set" $values $bad "$FS 2> $DIR.err"
			log_must grep -q "cannot set property" $DIR.err
			log_mustnot grep -q "warning:" $DIR.err
			[[ $(get_prop ${bad%=*} $FS) == 0 ]] ||
			    log_fail "$bad was set"
			for d in $DIR/fs $DIR/fs/child $DIR.own; do
				mntopt_expect "$way with $bad" $d $values
			done
		done
	done
done

if is_linux; then
	# The file system can't be mounted at the new place.  The child with
	# a mountpoint of its own stays mounted.
	log_must eval \
	    "zfs set exec=off mountpoint=/proc/partial $FS 2> $DIR.err"
	log_must grep -q "unable to remount" $DIR.err
	log_must test "$(get_prop exec $FS)" == "off"
	mntopt_expect "failed mount" $DIR.own exec=off
	log_must zfs inherit exec $FS
	log_must zfs inherit mountpoint $FS
	ismounted $FS || log_must zfs mount $FS
	ismounted $FS/child || log_must zfs mount $FS/child
	mntopt_expect "mounted again" $DIR/fs/child exec=on

	for fs in $FS $FS/child; do
		log_must zfs unmount $FS
		log_must zfs mount $([[ $fs == $FS ]] && echo "-o nosuid,noexec") $FS
		log_must zfs mount \
		    $([[ $fs != $FS ]] && echo "-o nosuid,noexec") $FS/child
		d=$(get_prop mountpoint $fs)
		log_mustnot zfs set setuid=on devices=off quota=1M $FS
		mntopt_expect "temporary options" $d setuid=off exec=off \
		    devices=off
		log_mustnot zfs set devices=on quota=1M $FS
		mntopt_expect "temporary options, back" $d setuid=off exec=off
		[[ ,$(mntopt_flags $d), != *,nodev,* ]] ||
		    log_fail "devices=on isn't in force on $d"
	done
fi

log_pass "Mount options that a partly failing zfs set did set are in force"
