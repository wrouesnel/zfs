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
#	A disk with write errors drops out and comes back, again and again,
#	while the others stay.  It is always taken back and resilvered.
#
# STRATEGY:
#	1. For a mirror, a raidz2 and a dRAID: let writes to a disk fail, take
#	   the disk away, use the pool, bring the disk back.  Do that for each
#	   disk in turn, for a short time and for a long one.
#	2. No disk is ever left out, and every file is good afterwards.
#	3. The same if two disks have had errors before one of them drops out.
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
log_assert "A disk that drops out and comes back is always resilvered"

typeset files
typeset -i n

function errors_on # side
{
	n+=1
	log_must zinject -d $DV_IN/$1 -e io -T write -f 10 $DV_POOL
	dv_write err_$n 5
	log_must eval "zinject -c all >/dev/null"
	[[ $layout == mirror ]] && dv_lose err_$n $1
	files="$files err_$n"
}

function drops_out # side how txgs
{
	n+=1
	case $2 in
	offline) log_must zpool offline $DV_POOL $DV_IN/$1 ;;
	vanish)
		dv_unplug $1
		log_must zpool reopen $DV_POOL
		;;
	export)
		log_must zpool export $DV_POOL
		dv_unplug $1
		log_must zpool import -d $DV_IN $DV_POOL
		;;
	esac
	dv_write out_$n 2
	files="$files out_$n"
	dv_syncs $3
	case $2 in
	offline) log_must zpool online $DV_POOL $DV_IN/$1 ;;
	vanish)
		dv_plug $1
		log_must zpool online $DV_POOL $DV_IN/$1
		;;
	export)
		log_must zpool export $DV_POOL
		dv_plug $1
		log_must zpool import -d $DV_IN $DV_POOL
		;;
	esac
	zpool status $DV_POOL | grep -q "different data" && {
		log_must zpool status -v $DV_POOL
		log_fail "ERROR: $1 was left out ($2, $3 txgs)"
	}
	# ZED, if it runs, may have faulted the disk for its errors.
	typeset -i i
	for ((i = 0; i < 10; i++)); do
		[[ $(dv_state $1) == *ONLINE* ]] && return
		log_must zpool clear $DV_POOL $DV_IN/$1
		sleep 1
	done
	log_fail "ERROR: $1 isn't back: $(dv_state $1)"
}

function all_good
{
	typeset f
	dv_scrub
	for f in $files; do log_must dv_file_ok $f; done
	log_must zpool clear $DV_POOL
	log_must check_pool_status $DV_POOL state ONLINE
}

# With this ashift, a device keeps its last 16 uberblocks.
DV_SIZE=640M
for layout in "mirror" "raidz2" "draid2:1d:4c:0s" "raidz1"; do
	case $layout in
	mirror) set -A disks a b ;;
	raidz1) set -A disks a b c ;;
	*) set -A disks a b c d ;;
	esac
	log_note "case: $layout, one disk after the other"
	files=common n=0
	dv_create -o ashift=13 $layout ${disks[@]/#/f:}
	dv_write common 10
	for txgs in 3 24; do
		for how in offline vanish export; do
			for d in ${disks[@]}; do
				errors_on $d
				drops_out $d $how $txgs
				log_must zpool wait -t resilver $DV_POOL
			done
		done
	done
	all_good
	log_must zpool export $DV_POOL
	dv_cleanup

	log_note "case: $layout, errors on two disks before one drops out"
	files=common n=0
	dv_create -o ashift=13 $layout ${disks[@]/#/f:}
	dv_write common 10
	errors_on b
	errors_on a
	drops_out b export 24
	all_good
	log_must zpool export $DV_POOL
	dv_cleanup
done

DV_SIZE=
log_note "case: three-way mirror, offline during a resilver"
for end in "" crash; do
	dv_create -o ashift=13 mirror f:a f:b f:d
	dv_write common 20
	files="common x y z"
	log_must zpool offline $DV_POOL $DV_IN/d
	dv_write x 20
	log_must zpool offline $DV_POOL $DV_IN/a
	dv_write z 2
	log_must set_tunable32 SCAN_SUSPEND_PROGRESS 1
	log_must zpool online $DV_POOL $DV_IN/d
	dv_write y 5
	log_must zpool offline $DV_POOL $DV_IN/d
	log_must set_tunable32 SCAN_SUSPEND_PROGRESS 0
	log_must zpool online $DV_POOL $DV_IN/a
	log_must zpool wait -t resilver $DV_POOL
	log_must zpool offline $DV_POOL $DV_IN/b
	dv_write w 5
	if [[ -n $end ]]; then
		dv_crash
		log_must zpool import -f -d $DV_IN $DV_POOL
	fi
	log_must zpool online $DV_POOL $DV_IN/d
	dv_is_left_out d && log_fail "ERROR: d was left out"
	log_must zpool online $DV_POOL $DV_IN/b
	all_good
	log_must zpool export $DV_POOL
	dv_cleanup
done

log_note "case: raidz1 of three, errors on b, then the others are replaced"
files=common n=0 layout=raidz1
dv_create -o ashift=13 raidz1 f:a f:b f:c
dv_write common 10
errors_on b
log_must zpool export $DV_POOL
dv_unplug b
log_must zpool import -d $DV_IN $DV_POOL
for d in a c; do
	log_must truncate -s $MINVDEVSIZE $DV_IN/$d.new
	log_must zpool replace -w -f $DV_POOL $DV_IN/$d $DV_IN/$d.new
done
dv_syncs 24
dv_plug b
log_must zpool online $DV_POOL $DV_IN/b
dv_is_left_out b && log_fail "ERROR: b was left out"
all_good
log_must zpool export $DV_POOL
dv_cleanup

log_note "case: power cuts that leave one side an uberblock ahead"
dv_create -o ashift=13 mirror f:a f:b
dv_write common 20
files=common
for i in 1 2; do
	sync_pool $DV_POOL true
	log_must cp $DV_IN/a $DV_KEEP/a.live
	sync_pool $DV_POOL true
	log_must cp $DV_IN/b $DV_KEEP/b.live
	log_must zpool export $DV_POOL
	for s in a b; do log_must eval "cat $DV_KEEP/$s.live >$DV_IN/$s"; done
	dv_unplug b
	log_must zpool import -f -d $DV_IN $DV_POOL
	dv_write cut_$i 5
	files="$files cut_$i"
	log_must zpool export $DV_POOL
	dv_plug b
	log_must zpool import -f -d $DV_IN $DV_POOL
	dv_is_left_out b && log_fail "ERROR: b was left out"
	log_must zpool wait -t resilver $DV_POOL
done
all_good
log_must zpool export $DV_POOL
dv_cleanup

log_note "case: rewind with a device present that is being resilvered"
dv_create mirror f:a f:b
dv_write common 20
files=common
log_must zpool offline $DV_POOL $DV_IN/b
dv_write x 20
log_must set_tunable32 SCAN_SUSPEND_PROGRESS 1
log_must zpool online $DV_POOL $DV_IN/b
dv_syncs 3
txg=$(zdb -e -p $DV_IN -u $DV_POOL | awk '/txg = / {print $3; exit}')
dv_syncs 3
log_must zpool export $DV_POOL
log_must set_tunable32 SCAN_SUSPEND_PROGRESS 0
[[ -n $txg ]] || log_fail "ERROR: no txg"
log_must zpool import -d $DV_IN -FX -T $txg $DV_POOL
dv_is_left_out b && log_fail "ERROR: b was left out"
all_good
log_must zpool export $DV_POOL

log_pass "A disk that drops out and comes back is always resilvered"
