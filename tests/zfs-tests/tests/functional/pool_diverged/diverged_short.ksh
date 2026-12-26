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
#	Devices from two diverged lives that only make a pool together: using
#	both would mix two histories.  If one side is complete, it is used.
#
# STRATEGY:
#	1. Two mirrors, a+b and c+d.  Run a+c alone, then b+d alone.
#	2. Unplug b and c: a is from one life, d from the other.
#	3. The import fails, names the devices, and writes to neither.
#	4. A read-only import works, and writes to neither.
#	5. Plug in b: b+d is complete and is used, a is left out.
#	6. The same if a has the best uberblock, or if c had write errors.
#	7. After many more txgs a is still left out if b is there.
#

verify_runnable "global"

log_onexit dv_cleanup

log_assert "Devices of two histories aren't imported as one pool"

function cleanup
{
	log_must eval "zinject -c all >/dev/null"
	dv_cleanup
}

log_onexit cleanup

for more in b a errors long; do
	dv_create mirror f:a f:b mirror f:c f:d
	dv_write common 20
	log_must zpool export $DV_POOL
	if [[ $more == errors ]]; then
		dv_unplug b d
		log_must zpool import -d $DV_IN $DV_POOL
		log_must zinject -d $DV_IN/c -e io -T write -f 5 $DV_POOL
		dd if=/dev/urandom of=/$DV_POOL/err bs=1M count=10
		zpool sync $DV_POOL
		log_must eval "zinject -c all >/dev/null"
		zpool status $DV_POOL | grep -q SUSPENDED &&
		    log_must zpool clear $DV_POOL
		log_must zpool export $DV_POOL
		dv_plug b d
	fi
	case $more in
	a)	one=10 two=0 ;;
	long)	one=0 two=60 ;;
	*)	one=0 two=10 ;;
	esac
	dv_live_without "b d" one 10 $one
	dv_live_without "a c" two 10 $two
	dv_unplug b c
	image_a=$(dv_image a) image_d=$(dv_image d)

	# Their uberblocks don't overlap any more, so there is no proof, and the
	# import would use a.  But b is here in time.
	if [[ $more == long ]]; then
		log_must eval "zpool import -d $DV_IN >$DV_KEEP/listing"
		[[ $(dv_image a) == $image_a ]] ||
		    log_fail "ERROR: a was written to"
		dv_plug b
		log_must zpool import -d $DV_IN $DV_POOL
		dv_verify_left_out a $image_a
		log_must dv_file_ok two
		log_must zpool export $DV_POOL
		dv_plug c
		dv_verify_alone "b d" one
		dv_cleanup
		continue
	fi

	log_must eval "zpool import -d $DV_IN >$DV_KEEP/listing 2>&1"
	zpool import -d $DV_IN $DV_POOL >$DV_KEEP/out 2>&1
	rc=$?
	[[ $(dv_image a) == $image_a ]] || log_fail "ERROR: a was written to"
	[[ $(dv_image d) == $image_d ]] || log_fail "ERROR: d was written to"
	(( rc != 0 )) || log_fail "ERROR: the import wasn't refused"
	log_must cat $DV_KEEP/listing $DV_KEEP/out
	log_must grep -q "may hold different data" $DV_KEEP/listing
	for s in a b c d; do log_must grep -q "/$s\$" $DV_KEEP/out; done

	log_must zpool import -d $DV_IN -o readonly=on $DV_POOL
	log_must dv_file_ok common
	log_must zpool export $DV_POOL
	[[ $(dv_image a) == $image_a ]] || log_fail "ERROR: a was written to"
	[[ $(dv_image d) == $image_d ]] || log_fail "ERROR: d was written to"

	dv_plug b
	log_must zpool import -d $DV_IN $DV_POOL
	dv_verify_left_out a $image_a
	log_must dv_file_ok common
	log_must dv_file_ok two
	log_must zpool export $DV_POOL
	dv_plug c
	dv_verify_alone "b d" one
	dv_cleanup
done

log_pass "Devices of two histories aren't imported as one pool"
