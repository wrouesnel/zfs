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
#	Scanning for a pool whose top-level vdevs fail to load neither
#	crashes nor hangs.
#	The top-level vdevs load in parallel, and one that fails is marked
#	CANT_OPEN.  Its device must stay open until the other top-level vdevs
#	are done loading, since they may have I/O to it in flight.
#
# STRATEGY:
#	1. Create a pool with many file vdevs, each one a top-level vdev.
#	2. Give each top-level vdev an allocation bias that is too long for
#	   vdev_load() to read back, so that loading any of them fails.
#	3. Export the pool and scan for it many times, with both the kernel
#	   (zpool import without a pool name, which loads the pool with
#	   spa_tryimport()) and zdb.
#	4. Verify that each scan finds the pool and each zdb run fails,
#	   rather than crashing or hanging.
#

verify_runnable "global"

typeset VDIR=$TEST_BASE_DIR/import_vdev_load_failed
typeset -i NVDEVS=16
typeset -i ATTEMPTS=100

function cleanup
{
	poolexists $TESTPOOL1 && destroy_pool $TESTPOOL1
	rm -rf $VDIR
}

log_onexit cleanup

log_assert "Scanning for a pool whose top-level vdevs fail to load is safe"

log_must mkdir -p $VDIR
typeset vdevs=$(seq -f "$VDIR/vdev%g" $NVDEVS)
log_must truncate -s $MINVDEVSIZE $vdevs
log_must zpool create -f $TESTPOOL1 $vdevs

#
# vdev_load() reads the allocation bias from this entry of the top-level
# vdev ZAP into a 64-byte buffer, and fails the vdev on any error other than
# ENOENT.  It is a valid user property name, so set one longer than that.
#
typeset bias=$(printf "%0100d" 0)
for vdev in $vdevs; do
	log_must zpool set org.zfsonlinux:allocation_bias=$bias $TESTPOOL1 $vdev
done
log_must zpool export $TESTPOOL1

#
# Importing the pool by name fails with the EOVERFLOW from vdev_load(), which
# libzfs does not expect, so only scan for it.
#
for i in $(seq $ATTEMPTS); do
	log_must eval "zpool import -d $VDIR | grep -q 'pool: $TESTPOOL1\$'"
	log_mustnot zdb -e -p $VDIR $TESTPOOL1
done

log_pass "Scanning for a pool whose top-level vdevs fail to load is safe"
