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
# Description:
# Verify that a process working in a snapshot keeps it mounted even if it
# only stats or statfses its working directory.  Once the snapshot is
# unmounted, getcwd(2) fails in that process.
#
# Strategy:
# 1. Automount a snapshot, with a short expiry time.
# 2. Change to the snapshot's root directory and, for three expiry periods,
#    only stat or only statfs ".".
# 3. getcwd(2) must still return the snapshot's path, and the snapshot must
#    not have been unmounted and mounted again.
#

. $STF_SUITE/tests/functional/snapdir/snapdir.kshlib
. $STF_SUITE/tests/functional/snapdir/snapdir.cfg

verify_runnable "both"

log_assert "Verify that a process working in a snapshot keeps it mounted"

if ! is_linux ; then
	log_unsupported "EXPIRE_SNAPSHOT tunable only available on Linux"
fi

save_tunable EXPIRE_SNAPSHOT

function cleanup
{
	# First, so the snapshot doesn't expire while the pool is destroyed.
	restore_tunable EXPIRE_SNAPSHOT
	destroy_pool $TESTPOOL
}

mp=$TESTDIR/fs/$SNAPROOT/snap

# The ID of the snapshot's mount; a new mount gets a new one.
function snap_mount_id
{
	awk -v mp=$mp '$5 == mp { print $1 }' /proc/self/mountinfo
}

log_onexit cleanup

# Set snapshot expiry time to something we can test sanely.
log_must set_tunable64 EXPIRE_SNAPSHOT 2

create_pool $TESTPOOL $DISKS
log_must zfs create -o snapdir=visible -o mountpoint=$TESTDIR/fs $TESTPOOL/$TESTFS
log_must zfs snapshot $TESTPOOL/$TESTFS@snap

for call in stat statvfs; do
	log_must ls -l $mp
	id=$(snap_mount_id)
	log_must test -n "$id"

	log_must python3 -c '
import os, sys, time
mp, call = sys.argv[1], getattr(os, sys.argv[2])
os.chdir(mp)
end = time.monotonic() + 6
while time.monotonic() < end:
    call(".")
    time.sleep(0.25)
if os.getcwd() != mp:
    sys.exit("getcwd: " + os.getcwd())
' $mp $call
	log_must test "$(snap_mount_id)" == "$id"
done

log_pass "A process working in a snapshot keeps it mounted."
