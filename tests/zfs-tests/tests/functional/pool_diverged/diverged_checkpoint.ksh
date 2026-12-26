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
#	A rewind to a checkpoint starts by writing labels, and goes back to a
#	config that doesn't know that the sides were used separately.  It is
#	refused while a diverged side is connected.
#
# STRATEGY:
#	1. Take a checkpoint, run both sides alone.
#	2. Import both with --rewind-to-checkpoint: refused, a is named, and
#	   nothing is written.
#	3. A read-only import of the checkpoint still works.
#	4. Without a the rewind works.  a still has its data.
#

verify_runnable "global"

log_onexit dv_cleanup

log_assert "A checkpoint rewind isn't written to a diverged side"

dv_create mirror f:a f:b
dv_write common 20
log_must zpool checkpoint $DV_POOL
log_must zpool export $DV_POOL
dv_live_without b only_a 10
dv_live_without a only_b 10 60
image_a=$(dv_image a) image_b=$(dv_image b)

zpool import -d $DV_IN --rewind-to-checkpoint $DV_POOL >$DV_KEEP/out 2>&1
rc=$?
[[ $(dv_image a) == $image_a ]] || log_fail "ERROR: a was written to"
[[ $(dv_image b) == $image_b ]] || log_fail "ERROR: b was written to"
(( rc != 0 )) || log_fail "ERROR: the rewind wasn't refused"
log_must cat $DV_KEEP/out
log_must grep -q "$DV_IN/a" $DV_KEEP/out
log_mustnot grep -q "$DV_IN/b" $DV_KEEP/out

log_must zpool import -d $DV_IN -o readonly=on --rewind-to-checkpoint $DV_POOL
log_must dv_file_ok common
log_must zpool export $DV_POOL
[[ $(dv_image a) == $image_a ]] || log_fail "ERROR: a was written to"

dv_unplug a
log_must zpool import -d $DV_IN --rewind-to-checkpoint $DV_POOL
log_must dv_file_ok common
log_mustnot dv_file_ok only_b
log_must zpool export $DV_POOL
dv_plug a
dv_verify_alone b only_a

log_pass "A checkpoint rewind isn't written to a diverged side"
