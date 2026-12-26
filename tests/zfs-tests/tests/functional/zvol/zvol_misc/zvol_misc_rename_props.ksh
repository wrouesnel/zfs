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

#
# DESCRIPTION:
# A property set on a volume, or a rollback, must act on that volume, also
# while the device of another volume that had this name before is not
# renamed yet.  The same goes for a volume of another pool that happens to
# have the same object number, and for the device of a snapshot.
#
# STRATEGY:
# 1. Hold up the pool's zvol taskq, which renames the devices: change the
#    volmode of a volume that is open.
# 2. With their devices open, rename volume "a" to "old" and "new" to "a".
# 3. Set volsize and readonly on "a" and on "old", and check both volumes
#    and what their devices let through.
# 4. Rename "a" away and back, and roll it back.
# 5. Swap two parents of a volume in the same way, and set its volsize.
# 6. Let the taskq go on, and check the size and content of all volumes
#    through their devices, then again after an export and import.
#

verify_runnable "global"

typeset POOL=rename_props
typeset POOL2=rename_props2
typeset VDEV=$TEST_BASE_DIR/rename_props.dat
typeset DIR2=$TEST_BASE_DIR/rename_props2
typeset DATA=$TEST_BASE_DIR/rename_props.data
typeset DEV=$ZVOL_DEVDIR/$POOL
typeset -i MB=$((1024 * 1024))
typeset volmode_pid=

function cleanup
{
	exec 6<&- 8<&- 9<&- 7<&-
	[[ -n $volmode_pid ]] && wait $volmode_pid
	poolexists $POOL && destroy_pool $POOL
	poolexists $POOL2 && destroy_pool $POOL2
	rm -rf $VDEV $DIR2 $DATA.*
}

function make_volume # name
{
	log_must zfs create -V 16M -o volmode=dev $POOL/$1
	block_device_wait $DEV/$1
	log_must dd if=/dev/urandom of=$DATA.${1//\//_} bs=1M count=16
	log_must dd if=$DATA.${1//\//_} of=$DEV/$1 bs=1M conv=fsync,notrunc
}

function check_volsize # name megabytes [pool]
{
	typeset size=$(get_prop volsize ${3:-$POOL}/$1)

	[[ $size == $(($2 * MB)) ]] ||
	    log_fail "${3:-$POOL}/$1 has volsize $size, not $2M"
}

function write_device # device file
{
	dd if=$2 of=$DEV/$1 bs=4k count=1 conv=fsync,notrunc
}

function check_device # name data megabytes
{
	typeset size

	block_device_wait $DEV/$1
	size=$(dd if=$DEV/$1 bs=1M | wc -c)
	((size == $3 * MB)) || log_fail "the device of $1 has $size bytes"
	log_must eval "dd if=$DEV/$1 bs=1M | cmp -n $size - $DATA.$2"
}

function check_all
{
	check_volsize a 16
	check_volsize old 16
	check_volsize parent/vol 8
	check_volsize parent-old/vol 16
	log_must test "$(get_prop readonly $POOL/a)" = "off"
	log_must test "$(get_prop readonly $POOL/old)" = "on"
	check_device a new 16
	check_device a@snap new 16
	check_volsize new 16 $POOL2
	log_must test "$(get_prop readonly $POOL2/new)" = "off"
	check_device old a 16
	check_device parent/vol parent-new_vol 8
	check_device parent-old/vol parent_vol 16
}

log_onexit cleanup

log_assert "Properties are set on the right volume while devices are renamed"

log_must truncate -s 512M $VDEV
log_must zpool create -O mountpoint=none $POOL $VDEV
make_volume a
make_volume new

# A copy of the pool has volumes with the same object numbers.
log_must_busy zpool export $POOL
log_must mkdir -p $DIR2
log_must cp $VDEV $DIR2/copy
log_must zpool import -d $VDEV $POOL
log_must zpool reguid $POOL
log_must zpool import -d $DIR2 $POOL $POOL2
log_must test $(get_prop objsetid $POOL/new) -eq \
    $(get_prop objsetid $POOL2/new)
block_device_wait $ZVOL_DEVDIR/$POOL2/new

log_must zfs create $POOL/parent
log_must zfs create $POOL/parent-new
make_volume parent/vol
make_volume parent-new/vol
make_volume busy
log_must zfs snapshot $POOL/new@snap
log_must zfs set snapdev=visible $POOL/new
block_device_wait $DEV/new@snap

exec 8<$DEV/a
exec 9<$DEV/new
exec 6<$DEV/parent/vol

# 1. The change of volmode waits in the taskq until the volume is closed.
exec 7<$DEV/busy
zfs set volmode=full $POOL/busy &
volmode_pid=$!
for i in {1..60}; do
	[[ $(get_prop volmode $POOL/busy) == "full" ]] && break
	sleep 1
done
log_must test "$(get_prop volmode $POOL/busy)" = "full"

# 2. The device of "old" is still called "a" now, and that of "a" "new".
log_must zfs rename $POOL/a $POOL/old
log_must zfs rename $POOL/new $POOL/a

# 3. volsize and readonly
log_must zfs set volsize=8M $POOL/a
check_volsize old 16
check_volsize a 8
check_volsize new 16 $POOL2

log_must zfs set readonly=on $POOL/a
log_must write_device a $DATA.a
log_mustnot write_device new /dev/zero
log_must dd if=/dev/zero of=$ZVOL_DEVDIR/$POOL2/new bs=4k count=1 \
    conv=fsync,notrunc

log_must zfs set readonly=on $POOL/old
log_mustnot write_device a /dev/zero

log_must zfs set readonly=off $POOL/a
log_mustnot write_device a /dev/zero
log_must write_device new $DATA.new

# 4. The snapshot has the old volsize.
log_must zfs rename $POOL/a $POOL/away
log_must zfs rename $POOL/away $POOL/a
log_must zfs set volsize=12M $POOL/a
check_volsize a 12
log_must zfs rollback $POOL/a@snap
check_volsize a 16
check_volsize old 16

# 5. Parents
log_must zfs rename $POOL/parent $POOL/parent-old
log_must zfs rename $POOL/parent-new $POOL/parent
log_must zfs set volsize=8M $POOL/parent/vol
check_volsize parent-old/vol 16
check_volsize parent/vol 8

kill -0 $volmode_pid || log_fail "the zvol taskq was not held up"

# 6. Everything is as it was set, also after an import
# "busy" comes last, since the devices are renamed after that.
exec 6<&- 8<&- 9<&- 7<&-
log_must wait $volmode_pid
volmode_pid=
check_all
log_must_busy zpool export $POOL
log_must zpool import -d $VDEV $POOL
check_all

log_pass "Properties are set on the right volume while devices are renamed"
