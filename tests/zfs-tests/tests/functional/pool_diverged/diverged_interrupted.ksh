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
#	If the system crashes while a side is being taken back with
#	'zpool online -f', the pool and that side can still be used.
#
# STRATEGY:
#	1. Use both sides of a mirror without the other, one of them for longer.
#	2. Leave the disks as a crash would after the uberblocks of the side
#	   were erased, and before the next sync.  The side is taken back.
#	3. The same if only a part of them was erased.  The import uses one
#	   side and leaves the other out; taking it back works again.
#	4. Crash during the resilver.  It goes on, and all files are good.
#

verify_runnable "global"

log_onexit dv_cleanup

function cleanup
{
	log_must set_tunable32 SCAN_SUSPEND_PROGRESS 0
	dv_cleanup
}

log_onexit cleanup
log_assert "An interrupted 'zpool online -f' leaves nothing unusable"

# Erase the uberblocks of a file vdev in some of its labels.
function erase # side labels...
{
	typeset f=$DV_IN/$1 l
	typeset -i kib=$(($(stat_size $DV_IN/$1) / 1024))
	typeset -A at
	shift
	at[0]=128 at[1]=384 at[2]=$((kib - 384)) at[3]=$((kib - 128))
	for l in "$@"; do
		log_must dd if=/dev/zero of=$f bs=1024 count=128 \
		    seek=${at[$l]} conv=notrunc
	done
}

# a is taken back into a pool that runs on b, and has all its files.
function good_alone # sides
{
	typeset s
	for s in "$@"; do
		log_must zpool import -d $DV_IN $DV_POOL
		log_must check_pool_status $DV_POOL state ONLINE
		log_must zpool export $DV_POOL
		dv_unplug $s
		log_must zpool import -d $DV_IN $DV_POOL
		for f in common only_b; do log_must dv_file_ok $f; done
		log_must zpool export $DV_POOL
		dv_plug $s
		log_must zpool import -d $DV_IN $DV_POOL
		dv_scrub
		log_must zpool export $DV_POOL
	done
	dv_cleanup
}

function apart # syncs on a, syncs on b
{
	dv_create mirror f:a f:b
	dv_write common 20
	log_must zpool export $DV_POOL
	dv_live_without b only_a 10 $1
	dv_live_without a only_b 10 $2
}

for longer in a b; do
	[[ $longer == a ]] && syncs="60 0" || syncs="0 60"

	log_note "case: all uberblocks erased, $longer has more txgs"
	apart $syncs
	erase a 0 1 2 3
	log_must zpool import -d $DV_IN $DV_POOL
	dv_is_left_out a && log_fail "ERROR: a was left out"
	dv_scrub
	for f in common only_b; do log_must dv_file_ok $f; done
	log_must zpool export $DV_POOL
	good_alone a b

	for labels in "0" "0 1" "0 1 2"; do
		log_note "case: labels $labels erased, $longer has more txgs"
		apart $syncs
		erase a $labels
		log_must zpool import -d $DV_IN $DV_POOL
		log_must zpool status -v $DV_POOL
		other=$([[ $longer == a ]] && echo b || echo a)
		dv_is_left_out $other || log_fail "ERROR: $other isn't left out"
		for f in common only_$longer; do log_must dv_file_ok $f; done
		log_must zpool export $DV_POOL
		# Nothing is lost on either side.
		dv_verify_alone $longer only_$other
		dv_cleanup
	done

	log_note "case: crash during the resilver, $longer had more txgs"
	apart $syncs
	dv_unplug a
	log_must zpool import -d $DV_IN $DV_POOL
	dv_plug a
	log_must set_tunable32 SCAN_SUSPEND_PROGRESS 1
	log_must zpool online -f $DV_POOL $DV_IN/a
	dv_is_left_out a && log_fail "ERROR: a wasn't taken back"
	dv_crash
	log_must set_tunable32 SCAN_SUSPEND_PROGRESS 0
	log_must zpool import -f -d $DV_IN $DV_POOL
	dv_is_left_out a && log_fail "ERROR: a was left out"
	log_must dv_file_ok only_b
	dv_scrub
	log_must zpool export $DV_POOL
	good_alone a b
done

log_pass "An interrupted 'zpool online -f' leaves nothing unusable"
