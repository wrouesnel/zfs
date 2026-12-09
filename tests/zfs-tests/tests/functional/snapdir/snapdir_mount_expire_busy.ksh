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
# Copyright (c) 2026, TrueNAS.
#

. $STF_SUITE/tests/functional/snapdir/snapdir.kshlib
. $STF_SUITE/tests/functional/snapdir/snapdir.cfg

verify_runnable "both"

log_assert "Verify that busy snapshot automounts do not expire."

if ! is_linux ; then
	log_unsupported "EXPIRE_SNAPSHOT tunable only available on Linux"
fi

save_tunable EXPIRE_SNAPSHOT

function cleanup
{
	destroy_pool $TESTPOOL
	restore_tunable EXPIRE_SNAPSHOT
}

log_onexit cleanup

# Set snapshot expiry time to something we can test sanely.
typeset -i expire=3
log_must set_tunable64 EXPIRE_SNAPSHOT $expire

# Create a pool and a snapshot, with some files we can stat later
create_pool $TESTPOOL $DISKS
log_must zfs create -o snapdir=visible -o mountpoint=$TESTDIR/fs $TESTPOOL/$TESTFS
for s in {1..5} ; do
	log_must touch $TESTDIR/fs/$s
done
log_must zfs snapshot $TESTPOOL/$TESTFS@snap

typeset snapdir=$TESTDIR/fs/$SNAPROOT/snap

# The mount ID of the snapshot mount, so we can tell if it was expired and
# then remounted by a later access.
function snap_mount_id
{
	awk -v mp=$snapdir '$5 == mp { print $1 }' /proc/self/mountinfo | xargs
}

#
# Keep the mount busy for two expiry periods, accessing it every half
# second and checking after each access that it's still the same mount.
#
# The expiry timer only unmounts the snapshot once it has been idle for
# $expire seconds. A check is only meaningful if it completed within
# $expire seconds of the access before the one it follows: then the mount
# was still due to be there at its own access, which pushed the expiry
# on again. If the test was stalled for longer than that (eg on a loaded
# CI host), the mount may have expired correctly, so we start over with
# a fresh mount instead of failing. If every check is meaningful and
# sees the same mount, the mount was never expired while busy.
#
typeset -F3 t_start t_prev t_access t_check
typeset -i tries=0 checks stalled
while true ; do
	(( tries++ < 10 )) || \
	    log_fail "every attempt stalled for ${expire}s or more"

	# Trigger the mount
	t_prev=$SECONDS
	log_must ls -l $snapdir >/dev/null
	log_must test "$(get_mount_paths $TESTPOOL/$TESTFS@snap)" == "$snapdir"
	mntid=$(snap_mount_id)
	log_must test -n "$mntid"

	checks=0
	stalled=0
	t_start=$SECONDS
	while (( SECONDS - t_start < 2 * expire )) ; do
		t_access=$SECONDS
		log_must test -f $snapdir/$(( checks % 5 + 1 ))
		sleep 0.5
		paths=$(get_mount_paths $TESTPOOL/$TESTFS@snap)
		id=$(snap_mount_id)
		t_check=$SECONDS
		if (( t_check - t_prev >= expire - 0.25 )) ; then
			log_note "check finished" \
			    "$(printf %.2f $(( t_check - t_prev )))s" \
			    "after the previous access; starting over"
			stalled=1
			break
		fi
		log_must test "$paths" == "$snapdir"
		log_must test "$id" == "$mntid"
		(( checks++ ))
		t_prev=$t_access
	done
	(( stalled )) || break
done
log_note "busy mount stayed mounted for $checks checks (attempt $tries)"

# Wait for the expiry, then check it has been unmounted
log_note "waiting for the idle snapshot to expire"
typeset -i i
for i in {1..60} ; do
	[[ -z "$(get_mount_paths $TESTPOOL/$TESTFS@snap)" ]] && break
	sleep 0.5
done
log_must test -z "$(get_mount_paths $TESTPOOL/$TESTFS@snap)"

log_pass "Busy snapshot automounts do not expire."
