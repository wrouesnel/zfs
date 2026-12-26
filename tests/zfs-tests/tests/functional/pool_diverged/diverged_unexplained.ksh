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
#	A device that is only behind is left out if nothing is left that can
#	tell.  It can be taken back without losing anything, and the import of
#	a pool that needs it still works.
#
# STRATEGY:
#	1. Let writes to one side of a mirror fail, take it away, replace the
#	   other side, and bring it back.  It is left out.
#	2. 'zpool online -f' takes it back; every file is good on it alone.
#	3. The same for a device whose attach was interrupted.
#	4. If it has the only copy of some data, 'zpool status' says so, and
#	   the data can be read once it was taken back.
#	5. If the pool can't be imported without it, it is used, and the
#	   history says so.
#

verify_runnable "global"

log_onexit dv_cleanup

function cleanup
{
	log_must eval "zinject -c all >/dev/null"
	log_must set_tunable32 SCAN_SUSPEND_PROGRESS 0
	dv_cleanup
}

log_onexit cleanup
log_assert "A device that is left out needlessly can be taken back"

function errors_on # side file [percent]
{
	log_must zinject -d $DV_IN/$1 -e io -T write -f ${3:-20} $DV_POOL
	dv_write $2 10
	log_must eval "zinject -c all >/dev/null"
	[[ -n $3 ]] && dv_lose $2 $1
}

function replace # old new
{
	log_must truncate -s $MINVDEVSIZE $DV_IN/$2
	log_must zpool replace -f $DV_POOL $DV_IN/$1 $DV_IN/$2
	zpool wait -t replace,resilver $DV_POOL
}

function take_back # side files...
{
	typeset s=$1 image=$(dv_image $1)
	shift
	log_must zpool status -v $DV_POOL
	dv_verify_left_out $s $image
	zpool online $DV_POOL $DV_IN/$s
	dv_verify_left_out $s $image
	log_must zpool online -f $DV_POOL $DV_IN/$s
	dv_is_left_out $s && log_fail "ERROR: $s wasn't taken back"
	dv_scrub
	for f in "$@"; do log_must dv_file_ok $f; done
	log_must zpool clear $DV_POOL
	log_must check_pool_status $DV_POOL state ONLINE
	log_must check_pool_status $DV_POOL scan "with 0 errors"
}

log_note "case: b had errors, a was replaced while it was away"
dv_create mirror f:a f:b
dv_write common 20
errors_on b err 60
log_must zpool export $DV_POOL
dv_unplug b
log_must zpool import -d $DV_IN $DV_POOL
replace a c
dv_write later 5
dv_syncs 140
dv_plug b
zpool online $DV_POOL $DV_IN/b
log_must check_pool_status $DV_POOL status "may hold different data"
log_mustnot eval "zpool status $DV_POOL | grep -q 'MISSING DATA'"
log_must eval "zpool status -j $DV_POOL | grep -q '\"aux\": *\"DIVERGED\"'"
take_back b common err later
log_must zpool export $DV_POOL
dv_unplug c
log_must zpool import -d $DV_IN $DV_POOL
for f in common err later; do log_must dv_file_ok $f; done
log_must zpool export $DV_POOL
dv_cleanup

log_note "case: d was being attached, a was replaced while it was away"
dv_create f:a
dv_write common 20
log_must truncate -s $MINVDEVSIZE $DV_IN/d
log_must set_tunable32 SCAN_SUSPEND_PROGRESS 1
log_must zpool attach -f $DV_POOL $DV_IN/a $DV_IN/d
dv_write during 5
log_must zpool export $DV_POOL
log_must set_tunable32 SCAN_SUSPEND_PROGRESS 0
dv_unplug d
log_must zpool import -d $DV_IN $DV_POOL
replace a c
dv_syncs 140
dv_plug d
zpool online $DV_POOL $DV_IN/d
take_back d common during
log_must zpool export $DV_POOL
dv_cleanup

log_note "case: b has the only copy of some data"
dv_create mirror f:a f:b
dv_write common 20
errors_on b on_a 60
errors_on a on_b 60
log_must zpool export $DV_POOL
dv_unplug b
log_must zpool import -d $DV_IN $DV_POOL
replace a c
log_mustnot dv_file_ok on_b
dv_syncs 140
log_must zpool export $DV_POOL
dv_unplug a
dv_plug b
log_must zpool import -d $DV_IN $DV_POOL
log_must zpool status -v $DV_POOL
log_must eval "zpool status $DV_POOL | grep -q 'MISSING DATA'"
log_mustnot dv_file_ok on_b
image=$(dv_image b)
dv_verify_left_out b $image
log_must zpool online -f $DV_POOL $DV_IN/b
dv_scrub
for f in common on_b; do log_must dv_file_ok $f; done
log_must zpool export $DV_POOL
dv_cleanup

log_note "case: b ran apart, and has the only copy of some older data"
dv_create mirror f:a f:b
dv_write common 20
errors_on a on_b 60
log_must zpool export $DV_POOL
dv_live_without a - 0 5
dv_live_without b later 5 140
image=$(dv_image b)
log_must zpool import -d $DV_IN $DV_POOL
log_must zpool status -v $DV_POOL
dv_verify_left_out b $image
log_must eval "zpool status $DV_POOL | grep -q 'MISSING DATA'"
log_must eval "zpool status -j $DV_POOL | grep -q 'MISSING DATA'"
log_must zpool online -f $DV_POOL $DV_IN/b
dv_scrub
for f in common on_b later; do log_must dv_file_ok $f; done
log_must zpool export $DV_POOL
dv_cleanup

log_note "case: the pool can't be imported without b"
dv_create mirror f:a f:b mirror f:c f:d
dv_write common 20
errors_on b err
log_must zpool export $DV_POOL
dv_unplug b
log_must zpool import -d $DV_IN $DV_POOL
replace a e
dv_syncs 140
log_must zpool export $DV_POOL
dv_unplug a e
dv_plug b
log_must zpool import -d $DV_IN $DV_POOL
log_must zpool status -v $DV_POOL
dv_is_left_out b && log_fail "ERROR: b was left out"
log_must dv_file_ok common
log_must eval "zpool history -i $DV_POOL | \
    grep -q 'used vdev $DV_IN/b .*may hold different data'"
log_must zpool export $DV_POOL

log_pass "A device that is left out needlessly can be taken back"
