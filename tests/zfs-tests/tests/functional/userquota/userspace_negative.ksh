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

. $STF_SUITE/include/libtest.shlib
. $STF_SUITE/tests/functional/userquota/userquota_common.kshlib

#
# DESCRIPTION:
# Usage that went below zero in an existing pool, and so shows as almost 2^64
# bytes, is corrected as soon as it changes.  Enabling project quotas on a pool
# that has files already doesn't make the usage of their project negative.
#
# STRATEGY:
# 1. Import a pool in which the recorded usage of user 5000 is negative, in
#    bytes and in objects.  The user has no files.
# 2. Create a file for this user.  The usage must be that of the file, also
#    after export and import, and 0 after the file is removed.
# 3. On Linux, create a pool without project quotas, and files in it.  Enable
#    the feature, and remove the files.  The usage of project 0 must not be
#    negative.
#

verify_runnable "global"

TESTPOOL2=testpool_usng
POOLFILE=userspace_negative.dat
VDEV=$TEST_BASE_DIR/$POOLFILE
FS=$TESTPOOL2/fs

function cleanup
{
	destroy_pool $TESTPOOL2
	rm -f $VDEV
}

function usage
{
	zfs get -Hpo value $1 $FS
}

log_onexit cleanup

log_assert "Negative usage is corrected when it changes"

log_must eval "bzcat $STF_SUITE/tests/functional/userquota/$POOLFILE.bz2 \
    >$VDEV"
log_must zpool import -d $TEST_BASE_DIR $TESTPOOL2
mntpnt=$(get_prop mountpoint $FS)

# As unsigned numbers of 20 digits, these are beyond 2^63.
used=$(usage userused@5000)
objs=$(usage userobjused@5000)
log_note "user 5000: $used bytes, $objs objects"
log_must eval "[[ '$used' == 184467440* && '$objs' == 184467440* ]]"

log_must dd if=/dev/urandom of=$mntpnt/file bs=128k count=2 status=none
log_must chown 5000 $mntpnt/file
sync_pool $TESTPOOL2
for when in "" "after import"; do
	used=$(usage userused@5000)
	log_note "user 5000 $when: $used bytes"
	log_must test "$used" -ge 262144
	log_must test "$used" -lt 1048576
	log_must test "$(usage userobjused@5000)" == 1
	log_must zpool export $TESTPOOL2
	log_must zpool import -d $TEST_BASE_DIR $TESTPOOL2
done
log_must rm $mntpnt/file
sync_pool $TESTPOOL2
log_must test "$(usage userused@5000)" == 0
log_must test "$(usage userobjused@5000)" == 0
destroy_pool $TESTPOOL2

if is_linux; then
	log_must rm -f $VDEV
	log_must truncate -s $MINVDEVSIZE $VDEV
	log_must zpool create -o feature@project_quota=disabled $TESTPOOL2 $VDEV
	log_must zfs create $FS
	mntpnt=$(get_prop mountpoint $FS)
	for i in 1 2 3 4; do
		log_must dd if=/dev/urandom of=$mntpnt/f$i bs=128k count=8 \
		    status=none
	done
	sync_pool $TESTPOOL2
	log_must zpool set feature@project_quota=enabled $TESTPOOL2
	log_must zfs unmount $FS
	log_must zfs mount $FS
	log_must dd if=/dev/urandom of=$mntpnt/new bs=128k count=1 status=none
	sync_pool $TESTPOOL2
	log_must rm $mntpnt/f1 $mntpnt/f2 $mntpnt/f3 $mntpnt/f4
	sync_pool $TESTPOOL2
	used=$(usage projectused@0)
	log_note "project 0: $used bytes"
	log_must eval "[[ '$used' == [0-9]* && \${#used} -lt 10 ]]"
fi

log_pass "Negative usage is corrected when it changes"
