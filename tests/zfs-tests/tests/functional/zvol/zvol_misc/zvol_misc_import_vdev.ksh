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
# https://www.illumos.org/license/CDDL.
#

#
# Copyright (c) 2026 by Will Rouesnel. All rights reserved.
#

. $STF_SUITE/include/libtest.shlib

#
# DESCRIPTION:
# A volume can be rolled back or resized while a pool on it is imported.
#
# The import opens its vdevs with the pool namespace lock held.  If a
# command that has locked or suspended the volume needs that lock, both
# wait for each other.
#
# FreeBSD doesn't support pools on volumes by default.  But there, an open
# of the volume can make an import of any pool wait, as the open waits for
# the volume with the GEOM topology lock held.  So use a pool on a disk of
# its own, and keep opening the volume.
#
# STRATEGY:
# 1. Create a pool on a volume (Linux) or disk, export it and take a
#    snapshot of the volume.
# 2. Roll back the volume in one loop, set its volsize in another, and
#    import and export the pool in a third one.
# 3. Verify that none of them hangs, and that the pool is intact.
#

verify_runnable "global"

typeset VOL=$TESTPOOL/import_vdev
typeset POOL=import_vdev
typeset COUNT=$TEST_BASE_DIR/import_vdev
typeset -i DURATION=30
typeset DEV=$ZVOL_DEVDIR/$VOL
typeset vdev=$DEV pids=

function cleanup
{
	rm -f $COUNT.run
	exec 9<&-
	wait
	poolexists $POOL && destroy_pool $POOL
	datasetexists $VOL && destroy_dataset $VOL -r
	[[ $vdev != $DEV ]] && mdconfig -d -u ${vdev#/dev/}
	rm -f $COUNT.*
}

function import_pool
{
	zpool import -N -o readonly=on -c $COUNT.cache $POOL &&
	    zpool export $POOL
}

# Pause for less than 0.1 s between the commands.  That is likely to make them
# hang, but on Linux hardly any import succeeds: it can't while the volume is
# resized, or its partitions are scanned again after a rollback.  So after
# 20 s, leave more time there.
function repeat # name command...
{
	typeset name=$1
	typeset -i n=0
	shift

	while [[ -e $COUNT.run ]]; do
		"$@" >/dev/null 2>&1 && ((n += 1))
		echo $n >$COUNT.$name
		if is_linux && ((SECONDS - start > 20)); then
			sleep 0.$((RANDOM % 10))
		else
			sleep 0.0$((RANDOM % 10))
		fi
	done
}

log_onexit cleanup

log_assert "A volume can be rolled back while a pool on it is imported"

log_must zfs create -V 256M -o volmode=geom $VOL
block_device_wait $DEV
if is_freebsd; then
	log_must truncate -s 256M $COUNT.disk
	vdev=/dev/$(mdconfig -a -t vnode -f $COUNT.disk)
	log_must test -c $vdev
	exec 9<$DEV
fi
log_must zpool create -f -O mountpoint=none $POOL $vdev
log_must zpool set cachefile=$COUNT.zpool $POOL
log_must cp $COUNT.zpool $COUNT.cache
log_must_busy zpool export $POOL
log_must zfs snapshot $VOL@snap

typeset -i start=$SECONDS
log_must touch $COUNT.run
echo 0 >$COUNT.import
repeat rollback zfs rollback $VOL@snap &
pids="$pids $!"
repeat volsize zfs set volsize=256M $VOL &
pids="$pids $!"
repeat import import_pool &
pids="$pids $!"
if is_freebsd; then
	repeat open dd if=$DEV of=/dev/null bs=4k count=1 &
	pids="$pids $!"
fi

# Many imports may fail, so go on until some have succeeded.  The file is
# empty for a moment while its loop writes to it.
for ((i = 0; i < 120; i++)); do
	sleep 1
	n=$(<$COUNT.import)
	((i >= DURATION && ${n:-0} >= 3)) && break
done
log_must rm $COUNT.run
typeset -i end=$((SECONDS + 60))
for pid in $pids; do
	while kill -0 $pid 2>/dev/null; do
		((SECONDS > end)) &&
		    log_fail "one of the loops hangs"
		sleep 1
	done
done
log_note "$(<$COUNT.rollback) rollbacks, $(<$COUNT.volsize) volsize," \
    "$(<$COUNT.import) imports"

for name in rollback volsize import; do
	log_must test $(<$COUNT.$name) -gt 0
done

exec 9<&-
log_must zfs rollback $VOL@snap
# On Linux, the partitions are scanned again after a rollback.
block_device_wait $DEV
log_must zpool import -d ${vdev%/*} $POOL
log_must zpool scrub -w $POOL
log_must check_pool_status $POOL "errors" "No known data errors"

log_pass "A volume can be rolled back while a pool on it is imported"
