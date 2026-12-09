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
. $STF_SUITE/tests/functional/replacement/replacement.cfg

#
# DESCRIPTION:
# 'zpool resilver' must not start a healing resilver while a sequential
# rebuild is running.  'zpool attach -s' refuses to start a rebuild
# while a resilver runs or is scheduled, and the async thread does not
# start a resilver during a rebuild, but 'zpool resilver' scheduled one
# anyway.  The healing resilver could then end first and excise part of
# the new leaf's DTL, which trips an assertion in
# vdev_dtl_should_excise() when the rebuild completes.
#
# STRATEGY:
# 1. Create a mirror and write some data.
# 2. With scan progress suspended, attach a new leaf with
#    'zpool attach -s'.
# 3. Verify 'zpool resilver' fails with "currently sequentially
#    resilvering" and no healing resilver is scheduled or started.
# 4. Resume the rebuild and wait for it.
# 5. Verify exactly one resilver ran, a sequential one, the new leaf
#    needs no resilver, a scrub finds no errors, and 'zpool resilver'
#    works again (no rebuild running).
#

verify_runnable "global"

function cleanup
{
	log_must set_tunable32 SCAN_SUSPEND_PROGRESS \
	    $ORIG_SCAN_SUSPEND_PROGRESS
	log_must set_tunable32 REBUILD_SCRUB_ENABLED \
	    $ORIG_REBUILD_SCRUB_ENABLED
	poolexists $TESTPOOL1 && destroy_pool $TESTPOOL1
	rm -f ${VDEV_FILES[@]} $SPARE_VDEV_FILE
}

function resilver_types
{
	zpool events -v $TESTPOOL1 | \
	    awk '/resilver_type/ {gsub(/"/, "", $3); print $3}' | xargs
}

log_assert "'zpool resilver' is refused while a rebuild is running"

ORIG_SCAN_SUSPEND_PROGRESS=$(get_tunable SCAN_SUSPEND_PROGRESS)
ORIG_REBUILD_SCRUB_ENABLED=$(get_tunable REBUILD_SCRUB_ENABLED)

log_onexit cleanup

log_must truncate -s $VDEV_FILE_SIZE ${VDEV_FILES[0]} ${VDEV_FILES[1]} \
    $SPARE_VDEV_FILE
log_must zpool create -f $TESTPOOL1 mirror ${VDEV_FILES[0]} ${VDEV_FILES[1]}
log_must zfs create -o recordsize=128k $TESTPOOL1/$TESTFS
log_must fill_fs /$TESTPOOL1/$TESTFS 1 32 1048576 1 R
sync_pool $TESTPOOL1

# The scrub after the rebuild would hide what the rebuild left behind.
log_must set_tunable32 REBUILD_SCRUB_ENABLED 0
log_must set_tunable32 SCAN_SUSPEND_PROGRESS 1
log_must zpool events -c
log_must zpool attach -s $TESTPOOL1 ${VDEV_FILES[0]} $SPARE_VDEV_FILE
log_must is_pool_resilvering $TESTPOOL1

out=$(zpool resilver $TESTPOOL1 2>&1)
rc=$?
log_note "zpool resilver: rc=$rc: $out"
(( rc != 0 )) || log_fail "zpool resilver succeeded during a rebuild"
[[ "$out" == *"currently sequentially resilvering"* ]] || \
    log_fail "unexpected error from zpool resilver: $out"

# A healing resilver is set up in the next txg, even with scans suspended.
sync_pool $TESTPOOL1
sync_pool $TESTPOOL1
types=$(resilver_types)
log_note "resilver_start types during the rebuild: $types"
[[ "$types" == "sequential" ]] || \
    log_fail "resilvers during the rebuild: '$types', expected 'sequential'"
zpool status $TESTPOOL1

log_must set_tunable32 SCAN_SUSPEND_PROGRESS 0
log_must zpool wait -t resilver $TESTPOOL1
log_must is_pool_resilvered $TESTPOOL1
zpool status -v $TESTPOOL1

types=$(resilver_types)
log_note "resilver types after the rebuild: $types"
[[ "$types" == "sequential sequential" ]] || \
    log_fail "resilvers: '$types', expected one sequential start + finish"

# Nothing is left to resilver: the new leaf's DTL is empty.
log_must zpool resilver $TESTPOOL1
sync_pool $TESTPOOL1
log_mustnot is_pool_resilvering $TESTPOOL1

log_must zpool scrub -w $TESTPOOL1
log_must check_pool_status $TESTPOOL1 "errors" "No known data errors"
log_must check_pool_status $TESTPOOL1 "scan" "with 0 errors"
log_must verify_pool $TESTPOOL1

log_pass "'zpool resilver' is refused while a rebuild is running"
