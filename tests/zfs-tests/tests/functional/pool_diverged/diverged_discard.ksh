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

. $STF_SUITE/tests/functional/pool_diverged/pool_diverged.kshlib

#
# DESCRIPTION:
#	A side that was left out can only be given up explicitly.  It is then
#	rebuilt in full: it may have overwritten blocks from before the split,
#	which the pool's record of missing txgs doesn't cover.
#
# STRATEGY:
#	1. a deletes an old file and writes over its blocks; b gets more txgs.
#	2. Import both.  'zpool replace' of a, with -f too, is refused.
#	3. Clear the label of a, replace it, wait for the resilver.
#	4. Detach nothing, unplug b: every file is intact on a.
#

verify_runnable "global"

log_onexit dv_cleanup

log_assert "A diverged side is only given up explicitly, and rebuilt in full"

DV_SIZE=640M
dv_create mirror f:a f:b
dv_write common 20
dv_write old 200
log_must zpool export $DV_POOL
dv_unplug b
log_must zpool import -d $DV_IN $DV_POOL
log_must rm /$DV_POOL/old
dv_syncs 4
dv_write only_a 350
log_must zpool export $DV_POOL
dv_plug b
dv_live_without a only_b 5 120
image=$(dv_image a)

log_must zpool import -d $DV_IN $DV_POOL
dv_verify_left_out a $image
log_mustnot zpool replace $DV_POOL $DV_IN/a
log_mustnot zpool replace -f $DV_POOL $DV_IN/a
log_mustnot zpool attach -f $DV_POOL $DV_IN/b $DV_IN/a
log_mustnot zpool add -f $DV_POOL spare $DV_IN/a
dv_verify_left_out a $image

log_must zpool labelclear -f $DV_IN/a
log_must zpool replace -f $DV_POOL $DV_IN/a
log_must zpool wait -t replace,resilver $DV_POOL
log_must check_pool_status $DV_POOL state ONLINE
log_must zpool export $DV_POOL
dv_unplug b
log_must zpool import -d $DV_IN $DV_POOL
for f in common old only_b; do log_must dv_file_ok $f; done

log_pass "A diverged side is only given up explicitly, and rebuilt in full"
