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
#	Nothing is missed in a mirror that isn't written to.  If each of its
#	disks was away in turn, it looks as if they had been used separately.
#	The pool can still be imported with any of them.
#
# STRATEGY:
#	1. Create a pool with a log or dedup mirror that stays unused.
#	2. Use the pool without d, then without c, for a short and a long time.
#	3. Import it with both, then without d.  It works, and all files are
#	   good.
#	4. The same with a disk of another mirror missing for long, and with
#	   write errors on c before.
#

verify_runnable "global"

log_onexit dv_cleanup

function cleanup
{
	log_must eval "zinject -c all >/dev/null"
	dv_cleanup
}

log_onexit cleanup
log_assert "A pool with an idle mirror can be imported with any of its disks"

# With this ashift, a device keeps its last 16 uberblocks.
for class in log dedup; do
	for how in "" missing errors; do
		for syncs in 2 60; do
			log_note "case: $class, $how, $syncs syncs"
			files="common x y"
			dv_create -o ashift=13 mirror f:a f:b $class mirror f:c f:d
			dv_write common 20
			if [[ $how == errors ]]; then
				log_must zinject -d $DV_IN/c -e io -T write \
				    -f 50 $DV_POOL
				dv_syncs 3
				log_must eval "zinject -c all >/dev/null"
			fi
			log_must zpool export $DV_POOL
			if [[ $how == missing ]]; then
				dv_unplug b
				log_must zpool import -d $DV_IN $DV_POOL
				dv_write old 5
				log_must zpool export $DV_POOL
				files="$files old"
			fi
			dv_live_without d x 10
			dv_live_without c y 10 $syncs

			log_must zpool import -d $DV_IN $DV_POOL
			for f in $files; do log_must dv_file_ok $f; done
			log_must zpool status -v $DV_POOL
			log_must zpool export $DV_POOL

			dv_unplug d
			log_must zpool import -d $DV_IN $DV_POOL
			log_must zpool status -v $DV_POOL
			for f in $files; do log_must dv_file_ok $f; done
			dv_write z 5
			log_must zpool scrub -w $DV_POOL
			log_must check_pool_status $DV_POOL errors \
			    "No known data errors"
			log_must zpool export $DV_POOL
			dv_cleanup
		done
	done
done

log_note "case: d is gone before both were ever there together again"
for class in log dedup; do
	dv_create -o ashift=13 mirror f:a f:b $class mirror f:c f:d
	dv_write common 20
	log_must zpool export $DV_POOL
	dv_live_without d x 10
	dv_live_without c y 10 60
	dv_unplug d
	log_must zpool import -d $DV_IN $DV_POOL
	for f in common x y; do log_must dv_file_ok $f; done
	# The pool works without a log.
	[[ $class == log ]] || log_must eval "zpool history -i $DV_POOL | \
	    grep -q 'used vdev $DV_IN/c .*may hold different data'"
	log_must zpool export $DV_POOL
	dv_cleanup
done

log_pass "A pool with an idle mirror can be imported with any of its disks"
