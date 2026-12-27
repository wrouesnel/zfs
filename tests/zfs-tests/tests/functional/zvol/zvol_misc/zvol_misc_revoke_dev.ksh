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
#	revoke(2) closes the device of a volume with volmode=dev, even if a
#	process is using it.  I/O must not use the volume once it's closed.
#
# STRATEGY:
#	1. Create a volume with volmode=dev and primarycache=none, so that
#	   reads take a while.
#	2. Open its device, revoke it, and check that reads and writes on the
#	   old descriptor fail, and that the device can be opened again.
#	3. Revoke the device over and over during asynchronous reads and
#	   writes, and during read(2) and synchronous write(2).  Whether I/O
#	   is in progress when the volume is closed is up to chance.
#	4. Check that no wrong data was read, that the volume still has what
#	   was written, and that it can be destroyed.
#

verify_runnable "global"

typeset VOL=$TESTPOOL/revoke_dev
typeset DEV=$ZVOL_DEVDIR/$VOL
typeset OUT=$TEST_BASE_DIR/revoke_dev.out
typeset DATA=$TEST_BASE_DIR/revoke_dev.data
typeset hung=

function cleanup
{
	# If something hangs, so would everything below.
	[[ -n $hung ]] && return
	wait
	datasetexists $VOL && destroy_dataset $VOL
	rm -f $OUT $OUT.revoke $DATA
}

#
# A process that hangs can't be killed.  It must not have the output of the
# test open, or the test runner would wait for it.
#
function check_exit # pid what
{
	typeset -i i

	for ((i = 0; i < 1200; i++)); do
		kill -0 $1 2>/dev/null || return
		sleep 0.05
	done
	hung=yes
	log_fail "$2 hangs"
}

function revoke_dev
{
	python3 -c "import ctypes, os, sys
libc = ctypes.CDLL(None, use_errno=True)
if libc.revoke(b'$DEV') != 0:
    sys.exit('revoke: ' + os.strerror(ctypes.get_errno()))" \
	    >$OUT.revoke 2>&1 &
	check_exit $! "revoke(2)"
	wait $! || log_fail "$(<$OUT.revoke)"
}

# Read or write the volume again and again, until the time is over.
function dd_loop # seconds dd-operands...
{
	typeset -i end=$((SECONDS + $1)) good=0 bad=0
	shift

	while ((SECONDS < end)); do
		if dd "$@" bs=64k 2>/dev/null; then
			((good += 1))
		else
			((bad += 1))
		fi
	done
	echo "$good passes done, $bad failed"
	((good > 0 && bad > 0))
}

function revoke_during # command...
{
	typeset -i pid n=0

	"$@" >$OUT 2>&1 &
	pid=$!
	while kill -0 $pid 2>/dev/null; do
		((n > 10000)) && break
		revoke_dev
		sleep 0.1
		((n++))
	done
	check_exit $pid "$1"
	wait $pid || log_fail "$* failed: $(<$OUT)"
	log_note "$n revokes, $(<$OUT)"
}

log_onexit cleanup

log_assert "The device of a volume with volmode=dev can be revoked during I/O"

log_must zfs create -V 64M -o volmode=dev -o primarycache=none $VOL
block_device_wait $DEV

# The old descriptor doesn't work any more, but the device does.
exec 5<>$DEV
log_must eval "dd bs=64k count=1 <&5 >/dev/null"
revoke_dev
log_mustnot eval "dd bs=64k count=1 <&5 >/dev/null"
log_mustnot eval "dd if=/dev/zero bs=64k count=1 >&5"
exec 5<&-

log_must aio_reopen write 1 $DEV $DEV
revoke_during aio_reopen read 30 $DEV $DEV
revoke_during aio_reopen write 20 $DEV $DEV
log_must aio_reopen read 1 $DEV $DEV

log_must dd if=/dev/urandom of=$DATA bs=1M count=8
log_must dd if=$DATA of=$DEV bs=64k
revoke_during dd_loop 15 if=$DEV of=/dev/null count=128
revoke_during dd_loop 15 if=$DATA of=$DEV oflag=sync count=4
log_must eval "dd if=$DEV bs=64k count=128 | cmp - $DATA"

log_must zfs destroy $VOL

log_pass "The device of a volume with volmode=dev can be revoked during I/O"
