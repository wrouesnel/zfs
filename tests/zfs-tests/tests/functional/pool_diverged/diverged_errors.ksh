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
#	A side is recognized as diverged even if the side in use has had
#	write errors.
#
# STRATEGY:
#	1. Use one side of a mirror, then the other, with write errors.
#	2. Import both.  The first side is left out, unwritten.
#	3. The same with a raidz2 of four disks.
#

verify_runnable "global"

log_onexit dv_cleanup

function cleanup
{
	log_must eval "zinject -c all >/dev/null"
	dv_cleanup
}

log_onexit cleanup
log_assert "A diverged side is recognized if ours had write errors"

function check # "our side" "their side" vdevs...
{
	typeset ours=$1 theirs=$2 s
	typeset -A image
	shift 2

	log_note "layout: $*"
	dv_create "$@"
	dv_write common 20
	log_must zpool export $DV_POOL
	dv_live_without "$ours" only_theirs 10
	dv_unplug $theirs
	log_must zpool import -d $DV_IN $DV_POOL
	for s in $ours; do
		log_must zinject -d $DV_IN/$s -e io -T write -f 3 $DV_POOL
		dd if=/dev/urandom of=/$DV_POOL/during_$s bs=1M count=20
		zpool sync $DV_POOL
		log_must eval "zinject -c all >/dev/null"
		zpool status $DV_POOL | grep -q SUSPENDED &&
		    log_must zpool clear $DV_POOL
	done
	dv_write only_ours 10
	dv_syncs 60
	log_must zpool status -v $DV_POOL
	log_must zpool export $DV_POOL
	dv_plug $theirs
	for s in $theirs; do image[$s]=$(dv_image $s); done
	log_must zpool import -d $DV_IN $DV_POOL
	for s in $theirs; do dv_verify_left_out $s ${image[$s]}; done
	for f in common only_ours; do log_must dv_file_ok $f; done
	log_must zpool export $DV_POOL
	for s in $theirs; do
		[[ $(dv_image $s) == ${image[$s]} ]] ||
		    log_fail "ERROR: $s was written to"
	done
	dv_verify_alone "$ours" only_theirs
	dv_cleanup
}

check "a" "b" mirror f:a f:b
check "a b" "c d" raidz2 f:a f:b f:c f:d

log_pass "A diverged side is recognized if ours had write errors"
