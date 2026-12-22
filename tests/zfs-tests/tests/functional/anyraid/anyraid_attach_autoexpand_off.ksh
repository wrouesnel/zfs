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
# Copyright (c) 2026 by Will Rouesnel
#

. $STF_SUITE/include/libtest.shlib

#
# DESCRIPTION:
# An attach to an AnyRAID vdev does not leave the vdev expanding: with
# autoexpand off, a larger child is not adopted until 'zpool online -e'.
#
# STRATEGY:
# 1. Create an anymirror1 vdev with autoexpand off and attach a device
# 2. Replace a child with a larger device and reopen the pool
# 3. Verify that the growth is pending (EXPANDSZ) and not adopted
# 4. Export and import, and verify that the vdev still did not grow
# 5. Verify that 'zpool online -e' adopts it
#

verify_runnable "global"

cleanup() {
	poolexists $TESTPOOL2 && destroy_pool $TESTPOOL2
	rm -f $TEST_BASE_DIR/vdev_file.{0,1,2,3}
	set_tunable64 ANYRAID_MIN_TILE_SIZE 1073741824
}

log_onexit cleanup

log_must truncate -s 512M $TEST_BASE_DIR/vdev_file.{0,1,2}
log_must truncate -s 1G $TEST_BASE_DIR/vdev_file.3
set_tunable64 ANYRAID_MIN_TILE_SIZE 67108864

log_assert "An AnyRAID attach does not leave the vdev expanding"

log_must zpool create -o autoexpand=off $TESTPOOL2 anymirror1 \
    $TEST_BASE_DIR/vdev_file.{0,1}
log_must zpool attach -w $TESTPOOL2 anymirror1-0 $TEST_BASE_DIR/vdev_file.2
size=$(zpool get -Hp -o value size $TESTPOOL2)

log_must zpool replace -w $TESTPOOL2 $TEST_BASE_DIR/vdev_file.0 \
    $TEST_BASE_DIR/vdev_file.3
log_must zpool reopen $TESTPOOL2
log_must zpool sync $TESTPOOL2

new_size=$(zpool get -Hp -o value size $TESTPOOL2)
esize=$(zpool get -Hp -o value expandsize $TESTPOOL2)
[[ "$esize" == "-" ]] && esize=0
[[ "$new_size" -eq "$size" ]] || \
	log_fail "the vdev grew with autoexpand off: $size -> $new_size"
[[ "$esize" -gt 0 ]] || log_fail "no pending expansion (expandsize $esize)"

log_must zpool export $TESTPOOL2
log_must zpool import -d $TEST_BASE_DIR $TESTPOOL2
new_size=$(zpool get -Hp -o value size $TESTPOOL2)
[[ "$new_size" -eq "$size" ]] || \
	log_fail "the vdev grew on import with autoexpand off: $size -> $new_size"

log_must zpool online -e $TESTPOOL2 $TEST_BASE_DIR/vdev_file.3
log_must zpool sync $TESTPOOL2
new_size=$(zpool get -Hp -o value size $TESTPOOL2)
[[ "$new_size" -gt "$size" ]] || \
	log_fail "'zpool online -e' did not expand: $size -> $new_size"

log_pass "An AnyRAID attach does not leave the vdev expanding"
