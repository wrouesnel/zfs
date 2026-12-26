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
#	The steps in zpoolconcepts(7) for a device that was left out work, for
#	a mirror and for a raidz.
#
# STRATEGY:
#	1. Use both sides of a pool without the other.
#	2. Look at the side that is left out, read-only.  It isn't changed.
#	3. Mirror: make it a pool of its own.  Both pools work together.
#	4. raidz: the same, by replacing its missing devices.
#	5. Take the side back.  All its copies are good after a scrub.
#	6. The same if the side has more txgs than the pool in use, which must
#	   not turn to the history of that side afterwards.
#

verify_runnable "global"

log_onexit dv_cleanup

log_assert "The data of a side that was left out can be kept or given up"

OTHER=${DV_POOL}_other

function check # keep|give_up vdevs...
{
	typeset what=$1 image guid
	shift
	log_note "case: $what: $*"
	dv_create "$@"
	dv_write common 20
	log_must zpool export $DV_POOL
	dv_live_without b only_a 10
	dv_live_without a only_b 10 60
	image=$(dv_image a)
	log_must zpool import -d $DV_IN $DV_POOL
	dv_verify_left_out a $image
	log_must zpool export $DV_POOL

	# Look first
	dv_unplug b
	log_must zpool import -d $DV_IN -o readonly=on $DV_POOL $OTHER
	log_must dv_file_ok only_a /$OTHER
	log_must zpool export $OTHER
	[[ $(dv_image a) == $image ]] || log_fail "ERROR: a was changed"

	if [[ $what == give_up ]]; then
		dv_plug b
		log_must zpool import -d $DV_IN $DV_POOL
		log_must zpool online -f $DV_POOL $DV_IN/a
		dv_scrub
		log_must zpool clear $DV_POOL
		log_must check_pool_status $DV_POOL state ONLINE
		log_must zpool scrub -w $DV_POOL
		log_must check_pool_status $DV_POOL scan "repaired 0B"
		log_must zpool export $DV_POOL
		dv_unplug b
		log_must zpool import -d $DV_IN $DV_POOL
		for f in common only_b; do log_must dv_file_ok $f; done
		log_must zpool export $DV_POOL
		dv_cleanup
		return
	fi

	log_must zpool import -d $DV_IN $DV_POOL $OTHER
	guid=$(zpool status -g $OTHER | awk '$2 == "UNAVAIL" {print $1}')
	if [[ $1 == mirror ]]; then
		log_must zpool detach $OTHER $guid
	else
		log_mustnot zpool detach $OTHER $guid
		log_mustnot zpool reguid $OTHER
		log_must truncate -s $MINVDEVSIZE $DV_IN/n
		log_must zpool replace -w -f $OTHER $guid $DV_IN/n
	fi
	log_must zpool reguid $OTHER
	dv_plug b
	log_must zpool import -d $DV_IN $DV_POOL
	for f in common only_a; do log_must dv_file_ok $f /$OTHER; done
	for f in common only_b; do log_must dv_file_ok $f; done
	log_must zpool export $OTHER
	log_must zpool export $DV_POOL
	dv_cleanup
}

for what in keep give_up; do
	check $what mirror f:a f:b
	check $what raidz1 f:a f:b
done

log_note "case: a side is given up that has more txgs than the pool in use"
for vdevs in "mirror" "raidz1"; do
	dv_create $vdevs f:a f:b
	dv_write common 20
	log_must zpool export $DV_POOL
	dv_live_without b only_a 10 200
	dv_unplug a
	log_must zpool import -d $DV_IN $DV_POOL
	dv_write only_b 10
	dv_plug a
	log_must zpool online -f $DV_POOL $DV_IN/a
	dv_is_left_out a && log_fail "ERROR: a wasn't taken back"
	log_must zpool reopen $DV_POOL
	dv_is_left_out a && log_fail "ERROR: a was left out again"
	log_must zpool export $DV_POOL
	for i in 1 2; do
		log_must zpool import -d $DV_IN $DV_POOL
		for s in a b; do
			dv_is_left_out $s && log_fail "ERROR: $s was left out"
		done
		for f in common only_b; do log_must dv_file_ok $f; done
		dv_scrub
		log_must zpool export $DV_POOL
	done
	dv_unplug b
	log_must zpool import -d $DV_IN $DV_POOL
	for f in common only_b; do log_must dv_file_ok $f; done
	log_must zpool export $DV_POOL
	dv_cleanup
done

log_pass "The data of a side that was left out can be kept or given up"
