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

#
# DESCRIPTION:
#	A volume with volmode=dev must not stay busy after revoke(2) of its
#	device, once all processes that had it open have closed it.
#
# STRATEGY:
#	1. Create a pool of its own, as a volume that stays busy can't be
#	   destroyed before a reboot, and a volume with volmode=dev.
#	2. For two processes and for one that have the device open: revoke
#	   it.  The volume can be destroyed once they have exited.
#	3. The same, but rename the volume before they exit.  That closes the
#	   old device, so the volume can be destroyed while they run.
#	4. The same, but export the pool after they have exited.
#	5. Check that the count of opens is right without a revoke(2), too:
#	   for a descriptor that a child inherits, and for O_EXCL.
#	6. Have the kernel open the device, with a LUN of ctl(4).  That has
#	   no file, and the volume is busy until the LUN is removed or
#	   the volume is renamed.
#

verify_runnable "global"

typeset POOL=revoke_dev_busy_pool
typeset VDEV=$TEST_BASE_DIR/revoke_dev_busy.vdev
typeset OUT=$TEST_BASE_DIR/revoke_dev_busy.out
typeset VOL=$POOL/vol
typeset NEW=$POOL/new
typeset DEV=$ZVOL_DEVDIR/$VOL
typeset pids= lun=

function cleanup
{
	exec 5<&-
	[[ -n $pids ]] && kill $pids
	[[ -n $lun ]] && ctladm remove -b block -l $lun
	wait
	poolexists $POOL && destroy_pool $POOL
	rm -f $VDEV $OUT
}

function create_volume
{
	log_must zfs create -V 16M -o volmode=dev $VOL
	block_device_wait $DEV
}

function open_dev # processes
{
	typeset -i i

	for ((i = 0; i < $1; i++)); do
		sleep 1000 <$DEV &
		pids="$pids $!"
	done
	for ((i = 0; i < 100; i++)); do
		(( $(fstat $DEV | sed 1d | wc -l) == $1 )) && return
		sleep 0.1
	done
	log_fail "the device isn't open"
}

function close_dev
{
	log_must kill $pids
	wait $pids
	pids=
}

function revoke_dev
{
	log_must python3 -c "import ctypes, os, sys
libc = ctypes.CDLL(None, use_errno=True)
if libc.revoke(b'$DEV') != 0:
    sys.exit('revoke: ' + os.strerror(ctypes.get_errno()))"
}

function create_lun
{
	log_must eval "ctladm create -b block -o file=$DEV >$OUT"
	lun=$(awk '/LUN ID:/ {print $3}' $OUT)
	log_must test -n "$lun"
}

log_onexit cleanup

log_assert "A volume with volmode=dev doesn't stay busy after revoke(2)"

log_must truncate -s 256M $VDEV
log_must zpool create -f -O mountpoint=none $POOL $VDEV

for n in 2 1; do
	create_volume
	open_dev $n
	revoke_dev
	close_dev
	log_must zfs destroy $VOL

	create_volume
	open_dev $n
	revoke_dev
	log_must zfs rename $VOL $NEW
	block_device_wait $ZVOL_DEVDIR/$NEW
	log_must dd if=$ZVOL_DEVDIR/$NEW of=/dev/null bs=64k count=1
	log_must zfs destroy $NEW
	close_dev

	create_volume
	open_dev $n
	revoke_dev
	close_dev
	log_must zpool export $POOL
	log_must zpool import -d $TEST_BASE_DIR $POOL
	log_must zfs destroy $VOL
done

# A child closes its copy of the descriptor.  The volume is still open.
create_volume
exec 5<$DEV
log_must eval "dd bs=64k count=1 <&5 >/dev/null"
log_mustnot zfs destroy $VOL
log_must eval "dd bs=64k count=1 <&5 >/dev/null"
exec 5<&-

# O_EXCL keeps others out, until the device is closed.
log_must python3 -c "import errno, os
for i in range(2):
    fd = os.open('$DEV', os.O_RDWR | os.O_EXCL)
    try:
        os.open('$DEV', os.O_RDONLY)
    except OSError as e:
        assert e.errno == errno.EBUSY, e
    else:
        raise SystemExit('a second open succeeded')
    os.close(fd)"
log_must zfs destroy $VOL

# The module isn't loaded by default, and might not be there.
if kldload -n ctl; then
	create_volume
	create_lun
	log_mustnot zfs destroy $VOL
	# Someone else's close doesn't close the volume for the LUN.
	log_must dd if=$DEV of=/dev/null bs=64k count=1
	log_mustnot zfs destroy $VOL
	log_must ctladm remove -b block -l $lun
	lun=
	log_must zfs destroy $VOL

	# A rename closes the volume for the LUN, too.
	create_volume
	create_lun
	log_must zfs rename $VOL $NEW
	block_device_wait $ZVOL_DEVDIR/$NEW
	log_must zfs destroy $NEW
	log_must ctladm remove -b block -l $lun
	lun=
else
	log_note "no ctl(4), so opens without a file are not tested"
fi

log_pass "A volume with volmode=dev doesn't stay busy after revoke(2)"
