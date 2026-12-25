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
#	A read-only import leaves a diverged side out as well, and writes to
#	neither.
#
# STRATEGY:
#	1. Write to both sides alone, import both read-only.
#

verify_runnable "global"

log_onexit dv_cleanup

log_assert "A read-only import leaves a diverged side out"

dv_create mirror f:a f:b
dv_write common 20
log_must zpool export $DV_POOL
dv_live_without b only_a 10
dv_live_without a only_b 10 60
image_a=$(dv_image a) image_b=$(dv_image b)
log_must zpool import -d $DV_IN -o readonly=on $DV_POOL
dv_is_left_out a || log_fail "ERROR: a isn't left out: $(dv_state a)"
log_must dv_file_ok common
log_must dv_file_ok only_b
log_must zpool export $DV_POOL
[[ $(dv_image a) == $image_a ]] || log_fail "ERROR: a was written to"
[[ $(dv_image b) == $image_b ]] || log_fail "ERROR: b was written to"

log_pass "A read-only import leaves a diverged side out"
