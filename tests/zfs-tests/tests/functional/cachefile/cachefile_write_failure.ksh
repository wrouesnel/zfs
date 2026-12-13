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
. $STF_SUITE/tests/functional/cachefile/cachefile.cfg
. $STF_SUITE/tests/functional/cachefile/cachefile.kshlib

#
# DESCRIPTION:
#	A cachefile update that fails part way through (here: ENOSPC)
#	must leave the previous cachefile intact, and must not leave a
#	temporary file behind.
#
# STRATEGY:
#	1. Put the cachefile on a small tmpfs and create a one-disk pool
#	   that uses it. Save a copy of the file.
#	2. Create a second pool with many disks on another cachefile, so
#	   its config alone is larger than a page, and export it.
#	3. Fill the tmpfs, then import the second pool with the tmpfs
#	   cachefile. The new cachefile is larger than the old one, so the
#	   write cannot fit.
#	4. Verify the import succeeds, the cachefile is byte-for-byte the
#	   saved copy, it still lists the first pool, and no
#	   <cachefile>.tmp is left.
#	5. Verify the first pool imports from (a copy of) that cachefile.
#	6. Free the space, update the cachefile again, and verify it now
#	   lists both pools and no temporary file is left.
#	7. Export both pools and verify the cachefile is removed or empty.
#

verify_runnable "global"

DIR=$TEST_BASE_DIR/cachefile_write_failure
MNT=$TEST_BASE_DIR/cachefile_write_failure.mnt
CF=$MNT/zpool.cache
SAVED=$TEST_BASE_DIR/cachefile_write_failure.saved
NDISKS=24

function cleanup
{
	poolexists $TESTPOOL1 && destroy_pool $TESTPOOL1
	poolexists $TESTPOOL2 && destroy_pool $TESTPOOL2
	if mount | grep -q " $MNT "; then
		log_must_busy umount $MNT
	fi
	rm -f $DIR/vdev* $SAVED $CPATH1 $CPATH2
	rmdir $DIR $MNT 2>/dev/null
	return 0
}

log_assert "A failed cachefile update keeps the previous cachefile intact."
log_onexit cleanup

log_must mkdir -p $DIR $MNT
log_must mount -t tmpfs -o size=1m tmpfs $MNT

log_must truncate -s $MINVDEVSIZE $DIR/vdev.a
typeset -i i=0
typeset bvdevs=""
while ((i < NDISKS)); do
	log_must truncate -s $MINVDEVSIZE $DIR/vdev.b$i
	bvdevs="$bvdevs $DIR/vdev.b$i"
	((i += 1))
done

# 1. The first pool lives in the tmpfs cachefile.
log_must zpool create -o cachefile=$CF $TESTPOOL1 $DIR/vdev.a
log_must pool_in_cache $TESTPOOL1 $CF
log_must cp $CF $SAVED

# 2. The second pool's config alone must not fit in the pages the old
# cachefile frees when it is truncated.
log_must zpool create -o cachefile=$CPATH2 $TESTPOOL2 $bvdevs
typeset -i bsize=$(stat_size $CPATH2)
typeset -i asize=$(stat_size $SAVED)
log_note "cachefile sizes: $TESTPOOL1 $asize, $TESTPOOL2 $bsize"
if ((bsize <= 8192)); then
	log_fail "$TESTPOOL2 config ($bsize bytes) too small for this test"
fi
log_must zpool export $TESTPOOL2

# 3. Fill the tmpfs, then make the kernel rewrite the cachefile with
# both pools.
dd if=/dev/zero of=$MNT/fill bs=4k 2>/dev/null
dd if=/dev/zero of=$MNT/fill2 bs=512 2>/dev/null
log_mustnot eval "dd if=/dev/zero of=$MNT/probe bs=4k count=1 2>/dev/null"
rm -f $MNT/probe

log_must zpool import -d $DIR -o cachefile=$CF $TESTPOOL2

# 4. The old cachefile survives, and no temporary file is left.
ls -la $MNT
if [[ ! -s $CF ]]; then
	log_fail "cachefile removed or emptied by a failed update"
fi
log_must cmp $CF $SAVED
log_must pool_in_cache $TESTPOOL1 $CF
log_mustnot pool_in_cache $TESTPOOL2 $CF
log_must eval "zdb -C -U $CF | grep -q \"name: '$TESTPOOL1'\""
log_mustnot test -e $CF.tmp

# 5. The pool listed before is still importable from that cachefile.
log_must cp $CF $CPATH1
rm -f $MNT/fill $MNT/fill2
log_must zpool export $TESTPOOL1
log_must zpool import -c $CPATH1 $TESTPOOL1
log_must zpool set cachefile=$CF $TESTPOOL1

# 6. With space available, the update succeeds and lists both pools.
log_must pool_in_cache $TESTPOOL1 $CF
log_must pool_in_cache $TESTPOOL2 $CF
log_must eval "zdb -C -U $CF | grep -q \"name: '$TESTPOOL2'\""
log_mustnot test -e $CF.tmp

# 7. No pools left: the cachefile goes away (or is empty).
log_must zpool export $TESTPOOL1
log_must zpool export $TESTPOOL2
if [[ -s $CF ]]; then
	log_fail "cachefile still has contents after the last export"
fi
log_mustnot test -e $CF.tmp

log_pass "A failed cachefile update keeps the previous cachefile intact."
