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
#	A side that was written without the other comes back while the pool
#	runs.  'zpool online', 'clear' and 'reopen' don't take it back.
#	https://github.com/openzfs/zfs/issues/14640
#
# STRATEGY:
#	1. Offline a, write only_b, export.
#	2. Import a alone, write only_a.
#	3. Plug b in, try to online it, clear and reopen.
#	4. b is left out and its image is unchanged.
#	5. Import both.  b has more txgs, so it is used now; a is left out.
#	6. Import each side alone: its file is there.
#

verify_runnable "global"

log_onexit dv_cleanup

log_assert "A diverged side isn't taken back into a running pool"

dv_create mirror f:a f:b
dv_write common 20
log_must zpool offline $DV_POOL $DV_IN/a
dv_write only_b 10
dv_syncs 60
log_must zpool export $DV_POOL
image=$(dv_image b)
dv_unplug b
log_must zpool import -d $DV_IN $DV_POOL
dv_write only_a 10
dv_plug b

zpool online $DV_POOL $DV_IN/b >$DV_KEEP/out 2>&1
dv_verify_left_out b $image
log_must cat $DV_KEEP/out
log_must grep -q "may hold different data" $DV_KEEP/out
log_mustnot grep -q "zpool replace" $DV_KEEP/out
log_must zpool clear $DV_POOL $DV_IN/b
dv_verify_left_out b $image
log_must zpool reopen $DV_POOL
dv_verify_left_out b $image
log_mustnot zpool initialize $DV_POOL $DV_IN/b
log_mustnot zpool trim $DV_POOL $DV_IN/b
zpool offline $DV_POOL $DV_IN/b
zpool online $DV_POOL $DV_IN/b
dv_verify_left_out b $image
log_must dv_file_ok only_a
log_must zpool export $DV_POOL
[[ $(dv_image b) == $image ]] || log_fail "ERROR: b was written to"

image=$(dv_image a)
log_must zpool import -d $DV_IN $DV_POOL
zpool online $DV_POOL $DV_IN/a	# offline in the config of b
dv_verify_left_out a $image
log_must dv_file_ok only_b
log_must zpool export $DV_POOL
dv_verify_alone b only_a
dv_verify_alone a only_b

log_pass "A diverged side isn't taken back into a running pool"
