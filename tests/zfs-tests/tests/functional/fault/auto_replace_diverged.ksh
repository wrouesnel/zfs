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
. $STF_SUITE/tests/functional/fault/fault.cfg

#
# DESCRIPTION:
#	With autoreplace=on, ZED relabels a disk that comes back and can't be
#	brought online, and replaces the old one with it.  It must not do that
#	to a disk that was written without the rest of the pool.
#
# STRATEGY:
#	1. Create a mirror of a scsi_debug disk and a file, with
#	   autoreplace=on and autoexpand=on.
#	2. Write to the scsi_debug disk alone, then remove it.
#	3. Import the pool from the file alone and write to it.
#	4. Bring the scsi_debug disk back.  ZED finds it.
#	5. The disk is left out, and nothing on it was changed.
#	6. 'zpool online -e' and 'zpool replace -f' don't change it either.
#	7. Stop ZED, import the pool without the disk, plug it in, and start ZED.
#	   Now it finds the disk while it handles the event for a device that
#	   couldn't be opened at import, and takes it for a blank one.
#	8. The disk is still left out, and nothing on it was changed.
#

verify_runnable "both"

function cleanup
{
	[[ -n $(zed_check) ]] || zed_start
	poolexists $TESTPOOL && log_must zpool status $TESTPOOL
	destroy_pool $TESTPOOL
	sed -i '/alias scsidebug/d' $VDEVID_CONF
	unload_scsi_debug
	log_must rm -rf $DIR
}

function disk_sum
{
	log_must blockdev --flushbufs /dev/$SD >/dev/null
	xxh128digest /dev/$SD
}

function verify_left_out
{
	typeset -i i

	for ((i = 0; i < 60; i++)); do
		zpool status $TESTPOOL | grep -q "may hold different data" && break
		sleep 1
	done
	sleep 10	# what ZED does after that
	log_must zpool status -v $TESTPOOL
	SD=$(get_debug_device)
	[[ $(disk_sum) == $sum ]] || log_fail "ERROR: ZED changed the disk"
	log_must eval "zpool status $TESTPOOL | grep -q 'may hold different data'"
}

DIR=$TEST_BASE_DIR/auto_replace_diverged

log_assert "ZED doesn't touch a disk that was written without the pool"
log_onexit cleanup

load_scsi_debug $SDSIZE $SDHOSTS $SDTGTS $SDLUNS '512b'
SD=$(get_debug_device)
SD_DEVICE_ID=$(get_persistent_disk_name $SD)
SD_HOST=$(get_scsi_host $SD)
echo "alias scsidebug /dev/disk/by-id/$SD_DEVICE_ID" >>$VDEVID_CONF
block_device_wait
SD_DEVICE=$(udevadm info -q all -n $DEV_DSKDIR/$SD | \
    awk -F'=' '/ID_VDEV=/ {print $2; exit}')
[ -z $SD_DEVICE ] && log_fail "vdev rule was not registered properly"

log_must mkdir -p $DIR/in $DIR/away
log_must truncate -s $((SDSIZE * 1024 * 1024)) $DIR/in/other
log_must zpool create -f -o autoreplace=on -o autoexpand=on \
    $TESTPOOL mirror $SD_DEVICE $DIR/in/other
log_must file_write -o create -f /$TESTPOOL/common -b 1048576 -c 10 -d R
log_must zpool export $TESTPOOL

# The scsi_debug disk alone
log_must mv $DIR/in/other $DIR/away/
log_must zpool import $TESTPOOL
log_must file_write -o create -f /$TESTPOOL/only_sd -b 1048576 -c 10 -d R
log_must zpool export $TESTPOOL
log_must mv $DIR/away/other $DIR/in/
block_device_wait
sum=$(disk_sum)
[[ -n $sum ]] || log_fail "ERROR: can't read the disk"
remove_disk $SD
block_device_wait

# The other side alone
log_must zpool import -d $DIR/in $TESTPOOL
log_must file_write -o create -f /$TESTPOOL/only_other -b 1048576 -c 10 -d R
sync_pool $TESTPOOL true

insert_disk $SD $SD_HOST
verify_left_out

zpool online -e $TESTPOOL $SD_DEVICE
[[ $(disk_sum) == $sum ]] || log_fail "ERROR: online -e changed the disk"
log_mustnot zpool replace -f $TESTPOOL $SD_DEVICE
[[ $(disk_sum) == $sum ]] || log_fail "ERROR: replace -f changed the disk"

log_must zpool export $TESTPOOL
remove_disk $SD
block_device_wait
zed_stop
log_must zpool import -d $DIR/in $TESTPOOL
insert_disk $SD $SD_HOST
block_device_wait
zed_start
verify_left_out

log_pass "ZED doesn't touch a disk that was written without the pool"
