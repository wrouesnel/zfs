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
#	As diverged_import, through a cache file, as at boot.
#
# STRATEGY:
#	1. Create a mirror with a cache file, write to each side alone.
#	2. Import from the cache file with both sides there.
#	3. One side is left out, unwritten.
#

verify_runnable "global"

log_onexit dv_cleanup

log_assert "An import from a cache file leaves a diverged side out"

DV_CACHE=$DV_KEEP/cachefile
dv_create mirror f:a f:b
dv_write common 20
# FreeBSD fails to write the first file in a new directory on UFS.
typeset -i i
for ((i = 0; i < 10; i++)); do
	[[ -s $DV_CACHE ]] && break
	log_must zpool set cachefile=none $DV_POOL
	log_must zpool set cachefile=$DV_CACHE $DV_POOL
	sync_pool $DV_POOL true
	sleep 1
done
log_must cp $DV_KEEP/cachefile $DV_KEEP/cachefile.both
log_must zpool export $DV_POOL
dv_live_without b only_a 10
dv_live_without a only_b 10 60
image=$(dv_image a)

log_must zpool import -c $DV_KEEP/cachefile.both $DV_POOL
dv_verify_left_out a $image
log_must dv_file_ok common
log_must dv_file_ok only_b
log_must zpool export $DV_POOL
dv_verify_alone b only_a

log_pass "An import from a cache file leaves a diverged side out"
