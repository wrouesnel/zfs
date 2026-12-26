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
#	Both sides of a mirror were written without the other.  An import
#	of both keeps the data of both: it uses one and leaves the other
#	one out, unwritten.
#
# STRATEGY:
#	1. Create a mirror, write to it, export it.
#	2. Import each side alone, write a file, export; give one side more
#	   txgs, then the other, then none.
#	3. Import both.  The pool works, 'zpool import' and 'zpool status'
#	   name the side that was left out.
#	4. Use the pool, clear and reopen it, export and import it again.
#	   The side stays out and its image doesn't change.
#	5. Import that side alone: its file is there.
#

verify_runnable "global"

log_onexit dv_cleanup

log_assert "An import never writes to a mirror side with data of its own"

for more in a b none; do
	dv_create mirror f:a f:b
	dv_write common 20
	log_must zpool export $DV_POOL
	dv_live_without b only_a 10 $([[ $more == a ]] && echo 60)
	sleep 2		# on a tie the later uberblock wins, in seconds
	dv_live_without a only_b 10 $([[ $more == b ]] && echo 60)
	[[ $more == a ]] && used=a out=b || used=b out=a
	image=$(dv_image $out)

	log_must eval "zpool import -d $DV_IN >$DV_KEEP/listing"
	log_must zpool import -d $DV_IN $DV_POOL
	log_must zpool status -v $DV_POOL
	dv_verify_left_out $out $image
	log_must cat $DV_KEEP/listing
	log_must grep -q "$DV_IN/$out .*may hold different data" $DV_KEEP/listing
	log_must dv_file_ok common
	log_must dv_file_ok only_$used

	dv_write later 20
	log_must zpool clear $DV_POOL
	dv_verify_left_out $out $image
	log_must zpool reopen $DV_POOL
	dv_verify_left_out $out $image
	log_must zpool scrub -w $DV_POOL
	dv_verify_left_out $out $image

	log_must zpool export $DV_POOL
	log_must zpool import -d $DV_IN $DV_POOL
	dv_verify_left_out $out $image
	log_must zpool export $DV_POOL
	[[ $(dv_image $out) == $image ]] || log_fail "ERROR: $out was written to"

	dv_verify_alone $used only_$out
	dv_cleanup
done

log_pass "An import never writes to a mirror side with data of its own"
