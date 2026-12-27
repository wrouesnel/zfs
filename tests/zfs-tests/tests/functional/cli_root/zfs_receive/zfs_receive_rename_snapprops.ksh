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

. $STF_SUITE/include/libtest.shlib

#
# DESCRIPTION:
#	If a replication stream renames a dataset, the properties of all
#	snapshots of its descendants are received, and the receive succeeds
#	without a message.
#
# STRATEGY:
#	1. Replicate a tree with snapshot properties.
#	2. At the source, move a file system that has children: to another
#	   parent, below a new one, by swapping two names, or together with a
#	   child that moves elsewhere.  Move a volume.  Destroy a tree.  Also
#	   change nothing.
#	3. Change the properties of the first snapshot, take a second one, and
#	   receive an incremental replication stream, with and without -u.
#	4. The exit status is 0, there is no message, and the replica has the
#	   same snapshots with the same properties, as received ones.
#	5. The same with no snapshot properties at all, without -u.
#
# zfs_receive_export_race checks that a receive still fails, with a message, if
# the properties of a snapshot can't be set.
#

verify_runnable "global"

TOP=$TESTPOOL/recvnames
SRC=$TOP/src
DST=$TOP/dst
STREAM=$TEST_BASE_DIR/recvnames.$$.stream
OUT=$TEST_BASE_DIR/recvnames.$$.out

function cleanup
{
	datasetexists $TOP && destroy_dataset $TOP -r
	rm -f $STREAM $OUT.*
}

# All snapshots below a dataset, and their properties
function list_props # dataset
{
	zfs get -r -H -t snapshot -o name,property,value \
	    test:old,test:new,test:second $1 | sed "s|^$1||" | sort
}

function setup_replica # yes|no: with snapshot properties
{
	datasetexists $TOP && log_must destroy_dataset $TOP -r
	for fs in $TOP $SRC $SRC/a $SRC/b $SRC/a/f $SRC/a/f/child \
	    $SRC/a/f/child/deep $SRC/a/g $SRC/a/g/child; do
		log_must zfs create $fs
	done
	log_must zfs create -s -V 16m $SRC/a/f/vol
	log_must zfs snapshot -r $SRC@1
	if [[ $1 == yes ]]; then
		for fs in $(zfs list -r -H -o name -t snapshot $SRC); do
			log_must zfs set test:old=1-$fs $fs
		done
	fi
	log_must eval "zfs send -R $SRC@1 | zfs receive $DST"
}

function change_source # how
{
	case $1 in
	nothing)
		;;
	other_parent)
		log_must zfs rename $SRC/a/f $SRC/b/f
		;;
	new_parent)
		log_must zfs create $SRC/new
		log_must zfs rename $SRC/a/f $SRC/new/f
		;;
	new_parents)
		log_must zfs create -p $SRC/new/deeper
		log_must zfs rename $SRC/a/f $SRC/new/deeper/f
		;;
	swap)
		log_must zfs rename $SRC/a/f $SRC/a/tmp
		log_must zfs rename $SRC/a/g $SRC/a/f
		log_must zfs rename $SRC/a/tmp $SRC/a/g
		;;
	child_elsewhere)
		log_must zfs rename $SRC/a/f $SRC/b/f
		log_must zfs rename $SRC/b/f/child $SRC/b/child
		;;
	child_to_new_parent)
		log_must zfs rename $SRC/a/f $SRC/b/f
		log_must zfs create $SRC/new
		log_must zfs rename $SRC/b/f/child $SRC/new/child
		;;
	volume)
		log_must zfs rename $SRC/a/f/vol $SRC/b/vol
		;;
	destroyed)
		log_must zfs destroy -r $SRC/a/f
		;;
	esac
}

log_assert "Snapshot properties are received if a parent is renamed"
log_onexit cleanup

for props in yes no; do
	for how in nothing other_parent new_parent new_parents swap \
	    child_elsewhere child_to_new_parent volume destroyed; do
		for u in "" -u; do
			[[ $props == no && -n $u ]] && continue
			log_note "== $how, properties: $props, flags: $u"
			setup_replica $props
			change_source $how
			if [[ $props == yes ]]; then
				for fs in $(zfs list -r -H -o name \
				    -t snapshot $SRC); do
					log_must zfs set test:old=2-$fs \
					    test:new=2-$fs $fs
				done
			fi
			log_must zfs snapshot -r $SRC@2
			[[ $props == yes ]] && \
			    log_must zfs set test:second=2 $SRC@2
			log_must eval "zfs send -R -i @1 $SRC@2 > $STREAM"
			zfs receive $u -F $DST < $STREAM > $OUT.msg 2>&1
			rc=$?
			log_note "receive: exit status $rc: $(<$OUT.msg)"
			list_props $SRC > $OUT.src
			list_props $DST > $OUT.dst
			log_must diff $OUT.src $OUT.dst
			log_must test $rc -eq 0
			log_must test ! -s $OUT.msg
			log_must eval "zfs get -r -H -t snapshot -o source" \
			    "test:old,test:new,test:second $DST |" \
			    "sort -u > $OUT.source"
			log_mustnot grep -qv "^received\$\|^-\$" $OUT.source
		done
	done
done

log_pass "Snapshot properties are received if a parent is renamed"
