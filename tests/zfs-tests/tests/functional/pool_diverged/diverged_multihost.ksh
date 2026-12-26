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
#	The activity check of a multihost pool writes to the devices early in
#	the import.  It must not write to a side that diverged.
#
# STRATEGY:
#	1. As diverged_import, with multihost=on.
#	2. A device that is only behind: a second host is still refused.
#	3. The best uberblock is on a side that is not complete, the other side is.
#

verify_runnable "global"

log_onexit dv_cleanup

function cleanup
{
	dv_cleanup
	log_must mmp_clear_hostid
}

. $STF_SUITE/tests/functional/mmp/mmp.kshlib
[[ -e $HOSTID_FILE ]] && log_unsupported "System has a $HOSTID_FILE"
log_onexit cleanup
log_assert "The multihost claim isn't written to a diverged side"

log_must mmp_set_hostid $HOSTID1
dv_create -o multihost=on mirror f:a f:b
dv_write common 20
log_must zpool export $DV_POOL
dv_live_without b only_a 10
dv_live_without a only_b 10 100

image=$(dv_image a)
log_must mmp_clear_hostid
log_must mmp_set_hostid $HOSTID2
log_must zpool import -f -d $DV_IN $DV_POOL
dv_verify_left_out a $image
log_must dv_file_ok only_b
log_must zpool export $DV_POOL
log_must mmp_clear_hostid
log_must mmp_set_hostid $HOSTID1
dv_verify_alone b only_a
dv_cleanup

log_note "a device that is only behind doesn't let a second host in"
dv_create -o multihost=on mirror f:a f:b mirror f:c f:d
dv_write common 20
log_must zpool export $DV_POOL
dv_live_without d x 10
dv_live_without "a c" y 10
ZFS_HOSTID=$HOSTID1 zhack -d $DV_IN action idle -t 40 $DV_POOL &
pid=$!
sleep 15
log_must mmp_clear_hostid
log_must mmp_set_hostid $HOSTID2
log_mustnot zpool import -f -d $DV_IN $DV_POOL
wait $pid || log_fail "ERROR: the first host lost the pool"
log_must zpool import -f -d $DV_IN $DV_POOL
log_must zpool wait -t resilver $DV_POOL
zpool status $DV_POOL | grep -q "different data" &&
    log_fail "ERROR: a device that is only behind was left out"
log_must dv_file_ok y
log_must zpool export $DV_POOL

dv_cleanup

log_note "the best uberblock is on a side that isn't complete"
log_must mmp_clear_hostid
log_must mmp_set_hostid $HOSTID1
dv_create -o multihost=on mirror f:a f:b mirror f:c f:d
dv_write common 20
log_must zpool export $DV_POOL
dv_live_without "b d" one 10 60
dv_unplug a c
log_must zpool import -d $DV_IN $DV_POOL
dv_write two 10
log_must zpool offline $DV_POOL $DV_IN/c
log_must zpool export $DV_POOL
dv_plug a
image=$(dv_image a)
log_must mmp_clear_hostid
log_must mmp_set_hostid $HOSTID2
zpool import -f -d $DV_IN $DV_POOL
rc=$?
[[ $(dv_image a) == $image ]] || log_fail "ERROR: a was written to"
(( rc == 0 )) || log_fail "ERROR: the complete side wasn't imported"
dv_verify_left_out a $image
log_must dv_file_ok common
log_must dv_file_ok two
log_must zpool export $DV_POOL
dv_plug c
log_must mmp_clear_hostid
log_must mmp_set_hostid $HOSTID1
dv_verify_alone "b d" one

log_pass "The multihost claim isn't written to a diverged side"
