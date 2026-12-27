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

. $STF_SUITE/include/libtest.shlib

#
# DESCRIPTION:
# The mount options suid and nosuid win over the setuid property for that
# mount.
#
# STRATEGY:
# 1. Put a set-id copy of id(1) into a file system.
# 2. For both values of the property, mount it with the opposite option, with
#    zfs mount and with mount(8).
# 3. Check which effective uid the program gets when another user runs it, and
#    that zfs get reports a temporary value.
# 4. Mount it without the option, and check that the property is back.
#

verify_runnable "global"

fs=$TESTPOOL/$TESTFS.suid
dir=$TEST_BASE_DIR/suid_option.$$

function cleanup
{
	destroy_dataset $fs
	[[ -d $dir ]] && log_must rmdir $dir
}

# check on|off source: what the mounted file system does, and zfs get
function check
{
	typeset uid=$(id -u nobody)

	[[ $1 == on ]] && uid=0
	log_must test "$(sudo -u nobody $dir/id -u)" == "$uid"
	log_must test "$(get_prop setuid $fs)" == "$1"
	log_must test "$(zfs get -H -o source setuid $fs)" == "$2"
}

log_assert "The mount options suid and nosuid win over the setuid property"
log_onexit cleanup

log_must zfs create -o mountpoint=$dir $fs
log_must cp $(whence -p id) $dir/id
log_must chmod 4755 $dir/id
log_must zfs unmount $fs

for value in on off; do
	if [[ $value == on ]]; then
		opt=nosuid; now=off
	else
		opt=suid; now=on
	fi
	log_must zfs set setuid=$value $fs

	log_must zfs mount -o $opt $fs
	check $now temporary
	log_must zfs unmount $fs
	log_must zfs mount $fs
	check $value local
	log_must zfs unmount $fs

	log_must zfs set mountpoint=legacy $fs
	log_must mkdir -p $dir
	log_must mount -t zfs -o $opt $fs $dir
	check $now temporary
	log_must umount $dir
	log_must mount -t zfs $fs $dir
	check $value local
	log_must umount $dir
	log_must zfs set mountpoint=$dir $fs
	ismounted $fs && log_must zfs unmount $fs
done

log_pass "The mount options suid and nosuid win over the setuid property"
