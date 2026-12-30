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
# Copyright (c) 2017 Open-E, Inc. All Rights Reserved.
#

. $STF_SUITE/tests/functional/cli_root/zpool_reopen/zpool_reopen.shlib

#
# DESCRIPTION:
# Test if zpool reopen with no arguments works correctly.
#
# STRATEGY:
# 1. Create a pool.
# 2. Remove a disk.
# 3. Reopen a pool and verify the state of the removed disk:
#    a. UNAVAIL if no I/O was issued to it before the reopen.
#    b. REMOVED if ZFS had marked it so before the reopen.
# 4. "Plug back" disk.
# 5. Reopen a pool and verify if removed disk is marked online again.
# 6. Check if reopen caused resilver start.
# 7. Repeat for the other state.
#

verify_runnable "global"

function cleanup
{
	# bring back removed disk online for further tests
	insert_disk $REMOVED_DISK $scsi_host
	poolexists $TESTPOOL && destroy_pool $TESTPOOL
	clear_labels $REMOVED_DISK $DISK2
	log_must restore_tunable TXG_TIMEOUT
}

log_assert "Testing zpool reopen with no arguments"
log_onexit cleanup
log_must save_tunable TXG_TIMEOUT

set_removed_disk
scsi_host=$(get_scsi_host $REMOVED_DISK)

typeset timeout=$(get_tunable TXG_TIMEOUT)

for state in "UNAVAIL" "REMOVED"; do
	# Idle pools write their uberblocks every zfs_txg_timeout seconds.
	# Avoid that until the reopen, so that nothing is written to the
	# removed disk unless the test does it.
	log_must set_tunable32 TXG_TIMEOUT 3600
	# 1. Create a pool.
	log_must zpool create -f $TESTPOOL mirror $REMOVED_DISK_ID $DISK2
	sync_pool $TESTPOOL
	# 2. Remove a disk.
	remove_disk $REMOVED_DISK
	if [[ $state == "REMOVED" ]]; then
		log_must generate_random_file /$TESTPOOL/lost $SMALL_FILE_SIZE
		sync_pool $TESTPOOL
		log_must wait_vdev_state $TESTPOOL "$REMOVED_DISK_ID" "REMOVED"
	else
		log_must check_vdev_state $TESTPOOL "$REMOVED_DISK_ID" "ONLINE"
	fi
	# 3. Reopen a pool and verify the state of the removed disk.
	log_must zpool reopen
	log_must check_vdev_state $TESTPOOL "$REMOVED_DISK_ID" "$state"
	# The resilver needs new transaction groups to start and to end.
	log_must set_tunable32 TXG_TIMEOUT $timeout
	# Write some data to the pool
	log_must generate_random_file /$TESTPOOL/data $SMALL_FILE_SIZE
	sync_pool $TESTPOOL
	# 4. "Plug back" disk.
	insert_disk $REMOVED_DISK $scsi_host
	# 5. Reopen a pool and verify if removed disk is marked online again.
	log_must zpool reopen
	log_must check_state $TESTPOOL "$REMOVED_DISK_ID" "online"
	# 6. Check if reopen caused resilver start.
	log_must wait_for_resilver_end $TESTPOOL $MAXTIMEOUT

	# clean up
	log_must zpool destroy $TESTPOOL
	clear_labels $REMOVED_DISK $DISK2
done

log_pass "Zpool reopen with no arguments test passed"
