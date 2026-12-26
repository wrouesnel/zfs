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
#	A side is recognized as diverged even if a device that it was used
#	with has been replaced since, on this side, on the other, or on both.
#
# STRATEGY:
#	1. Use both sides of a pool without the other.
#	2. Replace the devices of the side in use, bring the other side back
#	   by an import and by 'zpool online'.
#	3. Replace the missing devices on the other side instead, and on both.
#	4. The other side is left out, unwritten, and still works alone.
#

verify_runnable "global"

log_onexit dv_cleanup

log_assert "A diverged side is recognized after devices were replaced"

# Replace the devices of a side that is in use, or is missing.
function replace # sides...
{
	typeset s
	for s in "$@"; do
		log_must truncate -s $MINVDEVSIZE $DV_IN/$s.new
		log_must zpool replace -f $DV_POOL $DV_IN/$s $DV_IN/$s.new
	done
	log_must zpool wait -t replace,resilver $DV_POOL
}

function check # where how "our side" "their side" vdevs...
{
	typeset where=$1 how=$2 ours=$3 theirs=$4 s new= tnew=
	typeset -A image
	shift 4

	log_note "case: replaced $where, $how: $*"
	for s in $ours; do new="$new $s.new"; done
	for s in $theirs; do tnew="$tnew $s.new"; done
	dv_create "$@"
	dv_write common 20
	log_must zpool export $DV_POOL

	# Their life.  What replaces our devices there stays there.
	dv_unplug $ours
	log_must zpool import -d $DV_IN $DV_POOL
	dv_write only_theirs 10
	if [[ $where != here ]]; then
		for s in $ours; do
			log_must truncate -s $MINVDEVSIZE $DV_IN/$s.there
			log_must zpool replace -f $DV_POOL $DV_IN/$s \
			    $DV_IN/$s.there
		done
		log_must zpool wait -t replace,resilver $DV_POOL
	fi
	log_must zpool export $DV_POOL
	[[ $where == here ]] ||
	    for s in $ours; do dv_unplug $s.there; done
	dv_plug $ours

	# Our life
	dv_unplug $theirs
	log_must zpool import -d $DV_IN $DV_POOL
	dv_write only_ours ${LIGHT:-10}
	[[ $where == there ]] || replace $ours
	dv_syncs 60
	for s in $theirs; do image[$s]=$(xxh128digest $DV_AWAY/$s); done
	if [[ $how == online ]]; then
		dv_plug $theirs
		for s in $theirs; do zpool online $DV_POOL $DV_IN/$s; done
	else
		log_must zpool export $DV_POOL
		[[ $where == there ]] || dv_unplug $ours
		dv_plug $theirs
		log_must zpool import -d $DV_IN $DV_POOL
	fi
	log_must zpool status -v $DV_POOL
	for s in $theirs; do dv_verify_left_out $s ${image[$s]}; done
	for f in common only_ours; do log_must dv_file_ok $f; done
	log_must zpool export $DV_POOL
	for s in $theirs; do
		[[ $(dv_image $s) == ${image[$s]} ]] ||
		    log_fail "ERROR: $s was written to"
	done

	# They still have their file
	for s in $ours $new; do [[ -e $DV_IN/$s ]] && dv_unplug $s; done
	log_must zpool import -d $DV_IN $DV_POOL
	for f in common only_theirs; do log_must dv_file_ok $f; done
	log_must zpool export $DV_POOL
	dv_cleanup
}

for how in import online; do
	check here $how "a" "b" mirror f:a f:b
done
check there import "a" "b" mirror f:a f:b
check both import "a" "b" mirror f:a f:b
check here import "a c" "b d" mirror f:a f:b special mirror f:c f:d
check here import "a c" "b d" mirror f:a f:b dedup mirror f:c f:d
check here import "a c" "b d" mirror f:a f:b log mirror f:c f:d
check there import "a c" "b d" mirror f:a f:b special mirror f:c f:d
check here import "a b" "c d" raidz2 f:a f:b f:c f:d
check here import "a b" "c d" draid2:1d:4c:0s f:a f:b f:c f:d
check here import "a c" "b x d" mirror f:a f:b f:x mirror f:c f:d

# Our side hardly writes anything: some of the mirrors stay idle.
LIGHT=1
for where in here there both; do
	check $where import "a c e g" "b d f h" mirror f:a f:b mirror f:c f:d \
	    mirror f:e f:f mirror f:g f:h
done
check here import "a c" "b x d" mirror f:a f:b f:x mirror f:c f:d

log_pass "A diverged side is recognized after devices were replaced"
