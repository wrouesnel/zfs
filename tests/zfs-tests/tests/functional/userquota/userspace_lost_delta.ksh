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
# When a read error made the space accounting of a user miss some space,
# freeing that space must not make the user's usage wrap to a huge number,
# which would put them over any quota.
#
# STRATEGY:
# 1. Create a filesystem with files of many users, so that the user used
#    object is stored in a real block (see userspace_read_error).
# 2. Make that object unreadable, and create a file owned by $QUSER1.
#    Its space can't be accounted yet.
# 3. Lose the delta, by unmounting the filesystem.
# 4. Clear the error and remove the file.  The usage must be 0, and
#    $QUSER1 must be able to write with a quota set, and be accounted
#    correctly, also after export and import.
# 5. Do the same, but lose the delta by taking a snapshot while it is
#    deferred, and rolling back to it.
#

verify_runnable "global"

TESTPOOL2=testpool_usld
VDEV=$TEST_BASE_DIR/vdev_usld
FS=$TESTPOOL2/fs

function cleanup
{
	zinject -c all >/dev/null 2>&1
	destroy_pool $TESTPOOL2
	rm -f $VDEV
}

function reimport
{
	log_must zpool export $TESTPOOL2
	log_must zpool import -d $TEST_BASE_DIR $TESTPOOL2
}

# Create a file for $QUSER1 while the user used object can't be read.
function make_unaccounted
{
	reimport
	log_must zinject -b $objset:ffffffffffffffff:0:0 -e io $TESTPOOL2
	log_must dd if=/dev/urandom of=$mntpnt/lost bs=128k count=8 status=none
	log_must chown $QUSER1 $mntpnt/lost
	sync_pool $TESTPOOL2
}

# Remove the file and check the usage of $QUSER1.
function check_removed
{
	log_must test "$(zfs get -Hpo value userused@$QUSER1 $FS)" == 0
	log_must rm $mntpnt/lost
	sync_pool $TESTPOOL2
	reimport
	log_must test "$(zfs get -Hpo value userused@$QUSER1 $FS)" == 0
	log_must test "$(zfs get -Hpo value userobjused@$QUSER1 $FS)" == 0

	log_must zfs set userquota@$QUSER1=100M $FS
	log_must zfs set userobjquota@$QUSER1=100 $FS
	sync_pool $TESTPOOL2
	log_must user_run $QUSER1 \
	    "dd if=/dev/urandom of=$mntpnt/after bs=128k count=2"
	sync_pool $TESTPOOL2
	typeset used=$(zfs get -Hpo value userused@$QUSER1 $FS)
	log_must test $used -ge 262144
	log_must test $used -lt 1048576
	log_must test "$(zfs get -Hpo value userobjused@$QUSER1 $FS)" == 1
	log_must rm $mntpnt/after
	log_must zfs set userquota@$QUSER1=none $FS
	log_must zfs set userobjquota@$QUSER1=none $FS
	sync_pool $TESTPOOL2
	log_must test "$(zfs get -Hpo value userused@$QUSER1 $FS)" == 0
}

log_onexit cleanup

log_assert "A user's usage doesn't wrap if some of it wasn't accounted"

log_must truncate -s $MINVDEVSIZE $VDEV
log_must zpool create -O compression=off -O atime=off $TESTPOOL2 $VDEV
log_must zfs create $FS
mntpnt=$(get_prop mountpoint $FS)
log_must chmod 777 $mntpnt
objset=$(printf "%x" $(get_prop objsetid $FS))
for ((i = 1; i <= 200; i++)); do
	echo $i > $mntpnt/f$i
	chown $((10000 + i)) $mntpnt/f$i || log_fail "chown f$i"
done
sync_pool $TESTPOOL2

log_note "The delta is lost when the filesystem is unmounted"
make_unaccounted
log_must zfs unmount $FS
log_must zinject -c all
log_must zfs mount $FS
check_removed

log_note "The delta is lost by a rollback"
make_unaccounted
log_must zfs snapshot $FS@snap
log_must zinject -c all
log_must zfs rollback $FS@snap
check_removed

log_pass "A user's usage doesn't wrap if some of it wasn't accounted"
