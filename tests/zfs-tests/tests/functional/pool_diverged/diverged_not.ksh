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
#	Devices that are only behind, or whose writes failed, haven't
#	diverged.  They are taken back and resilvered as always.
#
# STRATEGY:
#	1. Bring a side into each of these states, import both sides.
#	2. No side is left out, and after the resilver each side alone has
#	   all the files.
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
log_assert "Devices that haven't diverged are resilvered as always"

typeset files

# All sides are in use; each group of sides that is unplugged leaves a pool
# with every file.
function back # "sides to unplug" ...
{
	typeset f gone
	log_must zpool import -f -d $DV_IN $DV_POOL
	log_must zpool status -v $DV_POOL
	zpool status $DV_POOL | grep -q "different data" &&
	    log_fail "a side was left out"
	typeset d
	for d in $(zpool status -P $DV_POOL |
	    awk -v d=$DV_IN '$2 == "OFFLINE" && index($1, d) {print $1}'); do
		log_must zpool online $DV_POOL $d
	done
	log_must zpool clear $DV_POOL
	zpool status $DV_POOL | grep -q "different data" &&
	    log_fail "a side was left out"
	dv_scrub
	log_must zpool export $DV_POOL
	for gone in "$@"; do
		dv_unplug $gone
		log_must zpool import -d $DV_IN $DV_POOL
		for f in $files; do log_must dv_file_ok $f; done
		log_must zpool export $DV_POOL
		dv_plug $gone
		# The side that was away is behind now; catch up.
		log_must zpool import -d $DV_IN $DV_POOL
		dv_scrub
		log_must zpool export $DV_POOL
	done
	dv_cleanup
}

# Keep what's on the disks now, as a crash would.
function crash
{
	typeset s
	sync_pool $DV_POOL
	for s in $DV_IN/*; do log_must cp $s $DV_KEEP/${s##*/}.live; done
	log_must zpool export $DV_POOL
	for s in $DV_IN/*; do
		log_must eval "cat $DV_KEEP/${s##*/}.live >$s"
	done
}

function failed_writes # side
{
	log_must zinject -d $DV_IN/$1 -e io -T write -f 20 $DV_POOL
	dv_write during 20
	log_must eval "zinject -c all >/dev/null"
}

function two
{
	log_note "case: $*"
	dv_create mirror f:a f:b
	dv_write common 20
	files="common"
}

two "b was unplugged"
log_must zpool export $DV_POOL
dv_live_without b x 10; files="common x"
back a b

two "b was offline"
log_must zpool offline $DV_POOL $DV_IN/b
dv_write x 10; files="common x"
log_must zpool export $DV_POOL
back a b

two "b was offline, crash"
log_must zpool offline $DV_POOL $DV_IN/b
dv_write x 10; files="common x"
crash
back a b

two "b was resilvering, crash"
log_must zpool offline $DV_POOL $DV_IN/b
dv_write x 40
log_must set_tunable32 SCAN_SUSPEND_PROGRESS 1
log_must zpool online $DV_POOL $DV_IN/b
dv_write y 5; files="common x y"
crash
log_must set_tunable32 SCAN_SUSPEND_PROGRESS 0
back a b

two "writes to b failed"
failed_writes b; files="common during"
log_must zpool export $DV_POOL
back a b

two "writes to b failed, then b was unplugged"
failed_writes b
crash
dv_unplug b
log_must zpool import -f -d $DV_IN $DV_POOL
dv_write x 10; files="common during x"
log_must zpool export $DV_POOL
dv_plug b
back a b

two "a was offline and resilvered, writes to b failed, b was unplugged"
log_must zpool offline $DV_POOL $DV_IN/a
dv_write x 10
log_must zpool online $DV_POOL $DV_IN/a
log_must zpool wait -t resilver $DV_POOL
failed_writes b
crash
dv_unplug b
log_must zpool import -f -d $DV_IN $DV_POOL
dv_write y 10; files="common x during y"
log_must zpool export $DV_POOL
dv_plug b
back a b

two "power cut: only b has the last uberblock, then b was unplugged"
sync_pool $DV_POOL true
log_must cp $DV_IN/a $DV_KEEP/a.old
sync_pool $DV_POOL true
log_must cp $DV_IN/b $DV_KEEP/b.new
log_must zpool export $DV_POOL
log_must eval "cat $DV_KEEP/a.old >$DV_IN/a"
log_must eval "cat $DV_KEEP/b.new >$DV_IN/b"
dv_unplug b
log_must zpool import -f -d $DV_IN $DV_POOL
dv_write x 10; files="common x"
log_must zpool export $DV_POOL
dv_plug b
back a b

two "rewind to a checkpoint while b was away"
log_must zpool checkpoint $DV_POOL
dv_write gone 10
dv_syncs 60
log_must zpool export $DV_POOL
dv_unplug b
log_must zpool import -d $DV_IN --rewind-to-checkpoint $DV_POOL
dv_write x 10; files="common x"
log_must zpool export $DV_POOL
dv_plug b
back a b

log_note "case: uneven, a b c then b d"
dv_create mirror f:a f:b mirror f:c f:d
dv_write common 20
log_must zpool export $DV_POOL
dv_live_without d x 10
dv_live_without "a c" y 10; files="common y"
back "a c" "b d"

log_note "case: only the log mirror ran apart"
dv_create mirror f:a f:b log mirror f:c f:d
dv_write common 20
log_must zpool export $DV_POOL
dv_live_without d x 10
dv_live_without c y 10; files="common x y"
back a b

log_note "case: three-way, b c then a b"
dv_create mirror f:a f:b f:c
dv_write common 20
log_must zpool export $DV_POOL
dv_live_without a x 10
dv_live_without c y 10; files="common x y"
back "a b" "b c" "a c"

log_note "case: three-way, b away; writes to c failed; b resilvered; c back"
dv_create mirror f:a f:b f:c
dv_write common 20
log_must zpool export $DV_POOL
dv_unplug b
log_must zpool import -d $DV_IN $DV_POOL
failed_writes c
crash
dv_plug b
dv_unplug c
log_must zpool import -f -d $DV_IN $DV_POOL
log_must zpool wait -t resilver $DV_POOL
dv_write x 10; files="common during x"
log_must zpool export $DV_POOL
dv_plug c
back "a b" "b c" "a c"

two "b was faulted"
log_must zpool offline -f $DV_POOL $DV_IN/b
dv_write x 10; files="common x"
log_must zpool export $DV_POOL
back a b

two "c was being attached, crash"
log_must truncate -s $MINVDEVSIZE $DV_IN/c
log_must set_tunable32 SCAN_SUSPEND_PROGRESS 1
log_must zpool attach $DV_POOL $DV_IN/a $DV_IN/c
dv_write x 10; files="common x"
crash
log_must set_tunable32 SCAN_SUSPEND_PROGRESS 0
back "a b" "b c"

two "imported without a, a taken back by zpool reopen, crash"
log_must zpool export $DV_POOL
dv_unplug a
log_must zpool import -d $DV_IN $DV_POOL
dv_write x 10; files="common x"
dv_plug a
log_must zpool reopen $DV_POOL
log_must zpool wait -t resilver $DV_POOL
crash
back a b

two "a taken back by zpool reopen, writes to b failed, b was unplugged"
log_must zpool export $DV_POOL
dv_unplug a
log_must zpool import -d $DV_IN $DV_POOL
dv_write x 10
dv_plug a
log_must zpool reopen $DV_POOL
log_must zpool wait -t resilver $DV_POOL
failed_writes b
crash
dv_unplug b
log_must zpool import -f -d $DV_IN $DV_POOL
dv_write y 10; files="common x during y"
log_must zpool export $DV_POOL
dv_plug b
back a b

two "rewind with -T while b was away"
txg=$(zdb -lu $DV_IN/a | awk '/[ 	]txg = / && $3 > m {m = $3} END {print m}')
dv_write gone 10
dv_syncs 3	# many more would reuse blocks of the target txg
log_must zpool export $DV_POOL
dv_unplug b
log_must zpool import -d $DV_IN -FX -T $txg $DV_POOL
dv_write x 10; files="common x"
log_must zpool export $DV_POOL
dv_plug b
back a b

two "b was split off"
log_must zpool split $DV_POOL ${DV_POOL}_other
dv_write x 10; files="common x"
log_must zpool export $DV_POOL
back

log_note "case: device removal while b was offline"
dv_create mirror f:a f:b mirror f:c f:d
dv_write common 20
log_must zpool offline $DV_POOL $DV_IN/b
log_must zpool remove -w $DV_POOL mirror-1
dv_write x 10; files="common x"
log_must zpool export $DV_POOL
back a b

log_note "case: two mirrors, light writes while d was away"
dv_create mirror f:a f:b mirror f:c f:d
dv_write common 20
log_must zpool export $DV_POOL
dv_unplug d
log_must zpool import -d $DV_IN $DV_POOL
files="common"
for i in 1 2 3 4 5 6 7 8; do
	dv_write s$i 1
	dv_syncs 1
	files="$files s$i"
done
log_must zpool export $DV_POOL
dv_plug d
back "a c" "b d"

log_note "case: a spare is in use for d, d returns"
dv_create mirror f:a f:b mirror f:c f:d spare f:s
dv_write common 20
log_must zpool export $DV_POOL
dv_unplug d
log_must zpool import -d $DV_IN $DV_POOL
log_must zpool replace $DV_POOL $DV_IN/d $DV_IN/s
log_must zpool wait -t resilver $DV_POOL
dv_write x 10; files="common x"
log_must zpool export $DV_POOL
dv_plug d
back

log_note "case: pool version 28, b was unplugged"
dv_create -o version=28 mirror f:a f:b
dv_write common 20
log_must zpool export $DV_POOL
dv_live_without b x 10; files="common x"
back a b

log_pass "Devices that haven't diverged are resilvered as always"
