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
#	A cachefile path that is a symbolic link is updated through the
#	link: the link stays, still points at the same target, and the
#	target gets the new contents, or keeps its old contents if the
#	update fails.
#
# STRATEGY:
#	1. Make the cachefile path a relative symlink to a file in another
#	   directory, a small tmpfs, and create a pool that uses it.
#	2. Create a second pool on the same cachefile path; verify the link
#	   is unchanged and the target lists both pools.
#	3. Fill the tmpfs, export the second pool and import it again with
#	   a larger config (more pools in the file); verify the link is
#	   unchanged and the target still holds the previous contents.
#	4. Export everything: the link stays and the target is removed or
#	   empty.
#	5. A dangling link: the first update creates the target and keeps
#	   the link.
#	6. A symlink loop: the update fails, and the link is left alone.
#

verify_runnable "global"

DIR=$TEST_BASE_DIR/cachefile_symlink
LINKDIR=$DIR/etc
MNT=$TEST_BASE_DIR/cachefile_symlink.mnt
LINK=$LINKDIR/zpool.cache
TARGET=$MNT/real.cache
SAVED=$TEST_BASE_DIR/cachefile_symlink.saved
NDISKS=24

function cleanup
{
	typeset p
	for p in $TESTPOOL1 $TESTPOOL2 $TESTPOOL3; do
		poolexists $p && destroy_pool $p
	done
	if mount | grep -q " $MNT "; then
		log_must_busy umount $MNT
	fi
	rm -f $DIR/vdev* $LINKDIR/* $SAVED
	rmdir $LINKDIR $DIR $MNT 2>/dev/null
	return 0
}

function link_points_at # <link> <expected target text>
{
	[[ -L $1 ]] || return 1
	[[ "$(readlink $1)" == "$2" ]]
}

log_assert "A symlinked cachefile is updated through the link."
log_onexit cleanup

log_must mkdir -p $LINKDIR $MNT
log_must mount -t tmpfs -o size=1m tmpfs $MNT
log_must truncate -s $MINVDEVSIZE $DIR/vdev.a $DIR/vdev.c
typeset -i i=0
typeset bvdevs=""
while ((i < NDISKS)); do
	log_must truncate -s $MINVDEVSIZE $DIR/vdev.b$i
	bvdevs="$bvdevs $DIR/vdev.b$i"
	((i += 1))
done

# 1. A relative link into another directory.
RELTARGET=../../cachefile_symlink.mnt/real.cache
log_must ln -s $RELTARGET $LINK
log_must zpool create -o cachefile=$LINK $TESTPOOL1 $DIR/vdev.a
ls -la $LINKDIR $MNT
log_must link_points_at $LINK $RELTARGET
log_must test -f $TARGET
log_must pool_in_cache $TESTPOOL1 $TARGET
log_mustnot test -e $TARGET.tmp
log_mustnot test -e $LINK.tmp

# 2. A second update goes through the link too.
log_must zpool create -o cachefile=$LINK $TESTPOOL3 $DIR/vdev.c
log_must link_points_at $LINK $RELTARGET
log_must pool_in_cache $TESTPOOL1 $TARGET
log_must pool_in_cache $TESTPOOL3 $TARGET

# 3. A failed update keeps the target's old contents.
log_must zpool create -o cachefile=$CPATH2 $TESTPOOL2 $bvdevs
log_must zpool export $TESTPOOL2
log_must cp $TARGET $SAVED
dd if=/dev/zero of=$MNT/fill bs=4k 2>/dev/null
dd if=/dev/zero of=$MNT/fill2 bs=512 2>/dev/null
log_must zpool import -d $DIR -o cachefile=$LINK $TESTPOOL2
ls -la $LINKDIR $MNT
log_must link_points_at $LINK $RELTARGET
log_must cmp $TARGET $SAVED
log_mustnot pool_in_cache $TESTPOOL2 $TARGET
log_mustnot test -e $TARGET.tmp
log_mustnot test -e $LINK.tmp
rm -f $MNT/fill $MNT/fill2

# 4. The last export removes the target (or empties it), not the link.
log_must zpool export $TESTPOOL2
log_must zpool export $TESTPOOL1
log_must zpool export $TESTPOOL3
ls -la $LINKDIR $MNT
log_must link_points_at $LINK $RELTARGET
if [[ -s $TARGET ]]; then
	log_fail "target still has contents after the last export"
fi

# 5. A dangling link: the update creates the target.
rm -f $TARGET
log_must zpool import -d $DIR -o cachefile=$LINK $TESTPOOL1
log_must link_points_at $LINK $RELTARGET
log_must pool_in_cache $TESTPOOL1 $TARGET
log_must zpool export $TESTPOOL1

# 6. A symlink loop: nothing is written and the link is left alone.
log_must rm -f $LINK
log_must ln -s zpool.cache $LINK
log_must zpool import -d $DIR -o cachefile=$LINK $TESTPOOL1
log_must link_points_at $LINK zpool.cache
log_mustnot test -e $LINK.tmp
log_must zpool export $TESTPOOL1

log_pass "A symlinked cachefile is updated through the link."
