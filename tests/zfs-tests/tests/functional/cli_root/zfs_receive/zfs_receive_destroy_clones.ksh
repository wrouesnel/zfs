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

. $STF_SUITE/tests/functional/cli_root/zfs_receive/zfs_receive_moved.kshlib

#
# DESCRIPTION:
#	If a snapshot or a file system is gone at the source, "zfs receive -F"
#	of a replication stream destroys it, or keeps it with a temporary name
#	while there are clones.  Clones that aren't mounted below it stay
#	mounted, and can be in use.
#
# STRATEGY:
#	Destroy a snapshot, and then a file system, at the source, and receive
#	the next streams, with and without -u:
#	1. with a legacy and a normal clone elsewhere that are in use: they stay
#	   mounted, and both streams arrive.  Without the clones, the next
#	   receive destroys what was left,
#	2. with a clone that is mounted below the file system: it is mounted
#	   again.  If it is legacy, there is a warning.  If it is busy (Linux),
#	   the receive fails, and everything is mounted afterwards,
#	3. without clones: a file system and its child are destroyed, also if
#	   they are legacy,
#	4. without -F: nothing is destroyed or unmounted.
#

verify_runnable "global"

F=$DST/a/f

function setup_destroy
{
	setup_replica
	# Reading at the replica must not count as a change of it, for 4.
	log_must zfs set atime=off $TOP
	log_must zfs snapshot -r $SRC@2
	log_must eval "zfs send -R -i @1 $SRC@2 | zfs receive -F $DST"
}

function destroy_source # snapshot|filesystem
{
	if [[ $1 == snapshot ]]; then
		log_must zfs destroy $SRC/a/f@1
	else
		log_must zfs destroy -r $SRC/a/f
	fi
}

#
# Send what changed since @N-1, and receive it.  With a clone, the exit status
# is 1 although everything arrived, so it is only in $status.
#
function receive_next # N [option...]
{
	typeset n=$1
	shift

	log_must eval "echo $n > $DIR/top/src/b/file"
	log_must zfs snapshot -r $SRC@$n
	log_must eval "zfs send -R -i @$((n - 1)) $SRC@$n > $STREAM"
	zfs receive $* $DST < $STREAM 2> $ERR
	status=$?
	log_note "zfs receive $*: exit status $status, $(<$ERR)"
}

function received # N
{
	log_must test "$(get_prop guid $SRC@$1)" == "$(get_prop guid $DST@$1)"
	log_must test "$(get_prop guid $SRC/b@$1)" == \
	    "$(get_prop guid $DST/b@$1)"
	ismounted $DST/b || log_must zfs mount $DST/b
	log_must test "$(<$DIR/top/dst/b/file)" == "$1"
}

function temporary # snapshot|filesystem: how many temporary names there are
{
	zfs list -H -o name -t $1 -r $DST | grep -c "[/@]recv-[0-9]*-[0-9]*$"
}

function clones_in_use
{
	log_must test "$(mounts_of $TOP/legacy)" == "$DIR/l1"
	log_must test "$(mounts_of $TOP/normal)" == "$DIR/own"
	log_must test "$(cat <&9)" == "old"
	log_must test "$(cat file)" == "old"
	exec 9<&-
	exec 9< $DIR/l1/file
}

log_assert "A receive that destroys something leaves clones elsewhere mounted"
log_onexit moved_cleanup

for u in "" -u; do
	for what in snapshot filesystem; do
		log_note "== clones elsewhere, $what $u"
		setup_destroy
		log_must zfs clone -o mountpoint=legacy $F@1 $TOP/legacy
		log_must mount -t zfs $TOP/legacy $DIR/l1
		log_must zfs clone -o mountpoint=$DIR/own $F@1 $TOP/normal
		exec 9< $DIR/l1/file
		log_must cd $DIR/own
		destroy_source $what
		for n in 3 4; do
			receive_next $n -F $u
			log_mustnot grep -q "unmount\|busy" $ERR
			received $n
			clones_in_use
		done
		if [[ $what == snapshot ]]; then
			log_mustnot datasetexists $F@1
			log_must ismounted $F
		else
			log_mustnot datasetexists $F
			log_must test "$(temporary filesystem)" -eq 1
		fi
		log_must test "$(temporary snapshot)" -ge 1
		log_must test "$(zfs get -H -r -t snapshot -o value \
		    defer_destroy $DST | grep -c on)" -ge 1

		log_must cd /
		exec 9<&-
		log_must zfs destroy $TOP/legacy
		log_must zfs destroy $TOP/normal
		receive_next 5 -F $u
		log_must test $status -eq 0
		received 5
		log_must test "$(temporary snapshot)" -eq 0
		log_must test "$(temporary filesystem)" -eq 0
	done

	log_note "== a clone that is mounted below it $u"
	setup_destroy
	log_must zfs set mountpoint=$DIR/own $F
	log_must zfs clone -o mountpoint=$DIR/own/clone $F@1 $TOP/clone
	destroy_source filesystem
	receive_next 3 -F $u
	received 3
	log_mustnot datasetexists $F
	log_must test "$(mounts_of $TOP/clone)" == "$DIR/own/clone"
	log_must test "$(<$DIR/own/clone/file)" == "old"

	log_note "== a legacy clone that is mounted below it $u"
	setup_destroy
	log_must zfs set mountpoint=$DIR/own $F
	log_must zfs clone -o mountpoint=legacy $F@1 $TOP/clone
	log_must mkdir $DIR/own/clone
	log_must mount -t zfs $TOP/clone $DIR/own/clone
	destroy_source filesystem
	receive_next 3 -F $u
	received 3
	log_mustnot datasetexists $F
	not_mounted $TOP/clone
	log_must grep -q \
	    "warning.*'$TOP/clone'.*mounted again with mount(8)" $ERR

	if is_linux; then
		log_note "== a busy clone that is mounted below it $u"
		setup_destroy
		log_must zfs set mountpoint=$DIR/own $F
		log_must zfs clone -o mountpoint=$DIR/own/clone $F@1 $TOP/clone
		destroy_source filesystem
		log_must cd $DIR/own/clone
		receive_next 3 -F $u
		log_must test $status -ne 0
		log_must grep -q "busy" $ERR
		log_must test "$(mounts_of $TOP/clone)" == "$DIR/own/clone"
		log_must test "$(mounts_of $F)" == "$DIR/own"
		log_must cd /
	fi

	for legacy in "" child both; do
		log_note "== no clones, legacy: ${legacy:-none} $u"
		setup_destroy
		[[ -n $legacy ]] && set_legacy $F/child $DIR/l1
		[[ $legacy == both ]] && set_legacy $F $DIR/l2
		destroy_source filesystem
		receive_next 3 -F $u
		log_must test $status -eq 0
		received 3
		log_mustnot datasetexists $F
		log_must test "$(temporary filesystem)" -eq 0
		log_must test -z "$(mounts_of $F)$(mounts_of $F/child)"
	done

	log_note "== without -F $u"
	setup_destroy
	log_must zfs clone -o mountpoint=legacy $F@1 $TOP/legacy
	log_must mount -t zfs $TOP/legacy $DIR/l1
	log_must zfs clone -o mountpoint=$DIR/own $F@1 $TOP/normal
	exec 9< $DIR/l1/file
	log_must cd $DIR/own
	destroy_source snapshot
	receive_next 3 $u
	received 3
	log_must datasetexists $F@1
	clones_in_use
	destroy_source filesystem
	receive_next 4 $u
	received 4
	log_must datasetexists $F@1 $F@2
	log_must ismounted $F
	clones_in_use
	log_must cd /
	exec 9<&-
done

log_pass "A receive that destroys something leaves clones elsewhere mounted"
