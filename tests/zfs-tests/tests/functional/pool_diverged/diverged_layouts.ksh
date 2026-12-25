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
#	As diverged_import, for every layout that two groups of devices can
#	each run alone.
#
# STRATEGY:
#	1. For each layout create a pool, run each group alone, import all.
#	2. All devices of the losing group are left out, unwritten.
#	3. The losing group imports alone with its file.
#

verify_runnable "global"

log_onexit dv_cleanup

log_assert "Diverged sides are left out in every layout that has them"

function check # "side 1" "side 2" vdevs...
{
	typeset one=$1 two=$2 s
	typeset -A image
	shift 2

	log_note "layout: $*"
	dv_create "$@"
	dv_write common 20
	log_must zpool export $DV_POOL
	dv_live_without "$two" only_1 10
	dv_live_without "$one" only_2 10 60
	for s in $one; do image[$s]=$(dv_image $s); done
	log_must zpool import -d $DV_IN $DV_POOL
	log_must zpool status -v $DV_POOL
	for s in $one; do dv_verify_left_out $s ${image[$s]}; done
	log_must dv_file_ok common
	log_must dv_file_ok only_2
	log_must zpool export $DV_POOL
	for s in $one; do
		[[ $(dv_image $s) == ${image[$s]} ]] ||
		    log_fail "ERROR: $s was written to"
	done
	dv_verify_alone "$two" only_1
	dv_cleanup
}

check "a" "b c" mirror f:a f:b f:c
check "a c" "b d" mirror f:a f:b mirror f:c f:d
check "a c" "b d" mirror f:a f:b special mirror f:c f:d
check "a c" "b d" mirror f:a f:b dedup mirror f:c f:d
check "a c" "b d" mirror f:a f:b log mirror f:c f:d
check "a" "b" raidz1 f:a f:b
check "a b" "c d" raidz2 f:a f:b f:c f:d

log_pass "Diverged sides are left out in every layout that has them"
