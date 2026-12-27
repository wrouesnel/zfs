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

. $STF_SUITE/tests/functional/delegate/delegate_common.kshlib

#
# DESCRIPTION:
# On FreeBSD, a file system that is mounted by an unprivileged user is
# always nosuid, whatever the setuid property is.
#
# STRATEGY:
# 1. As root, create a file system with a set-id copy of id(1) in it, and
#    delegate the mount permission to a user.
# 2. With setuid on and off, mount it as that user.  Check that the mount is
#    nosuid, and that the program doesn't change the uid when another user
#    runs it.
# 3. Do the same with a mount by root, which follows the property.
#

verify_runnable "global"

fs=$ROOT_TESTFS/usermount
dir=$TESTDIR/usermount

function cleanup
{
	datasetexists $fs && destroy_dataset $fs -f
	[[ -d $dir ]] && log_must rmdir $dir
}

# check nosuid|suid: how the file system is mounted
function check
{
	typeset uid=$(id -u $OTHER1) line=$(mount | grep "^$fs on ") how=suid

	log_must test -n "$line"
	log_note "$line"
	[[ $line == *", nosuid"[,\)]* ]] && how=nosuid
	log_must test $how == $1
	[[ $1 == suid ]] && uid=0
	log_must test "$(sudo -u $OTHER1 $dir/id -u)" == "$uid"
}

log_assert "A file system that is mounted by a user is nosuid"
log_onexit cleanup

log_must zfs create -o canmount=noauto -o mountpoint=$dir $fs
log_must zfs mount $fs
log_must cp $(whence -p id) $dir/id
log_must chmod 4755 $dir/id
log_must zfs unmount $fs
log_must zfs allow $STAFF1 mount $fs

# The user has to own the directory that the file system is mounted on.
log_must mkdir -p $dir
log_must chown $STAFF1 $dir

for setuid in on off; do
	log_must zfs set setuid=$setuid $fs

	log_note "mounted by $STAFF1, setuid=$setuid"
	log_must user_run $STAFF1 zfs mount $fs
	check nosuid
	log_must zfs unmount $fs

	log_note "mounted by root, setuid=$setuid"
	log_must zfs mount $fs
	[[ $setuid == on ]] && check suid || check nosuid
	log_must zfs unmount $fs
done

log_pass "A file system that is mounted by a user is nosuid"
