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
#	A replication stream that moves a file system doesn't unmount legacy
#	file systems and clones elsewhere, unless they are mounted below it.
#
# STRATEGY:
#	Receive a stream that moves a file system, with and without -u:
#	1. with a legacy child that is mounted once, twice (Linux), and with an
#	   open file,
#	2. with a legacy mountpoint of its own,
#	3. with legacy children that are mounted below it: they have to be
#	   unmounted, and there is a warning,
#	4. with a legacy child that is mounted where it is moved to,
#	5. with clones that are legacy, busy, or mounted below it,
#	6. with legacy children that are gone at the source, and one that was
#	   created again: the old ones are destroyed,
#	7. with new file systems that have the old names: they are mounted,
#	8. with an encrypted legacy child.
#

verify_runnable "global"

log_assert "A receive that moves a file system leaves legacy ones mounted"
log_onexit moved_cleanup

for u in "" -u; do
	log_note "== a legacy child $u"
	setup_replica
	set_legacy $DST/a/f/child $DIR/l1
	move_source
	exec 9< $DIR/l1/file
	receive_moved $u
	log_mustnot grep -q "unmount" $ERR
	mounted_at $DST/b/f $DIR/top/dst/b/f
	mounted_at $DST/b/f/child $DIR/l1
	log_must eval "cat <&9 > /dev/null"
	exec 9>&-

	if is_linux; then
		log_note "== a legacy child, mounted twice $u"
		setup_replica
		set_legacy $DST/a/f/child $DIR/l1 $DIR/l2
		move_source
		receive_moved $u
		mounted_at $DST/b/f $DIR/top/dst/b/f
		mounted_at $DST/b/f/child $DIR/l1 $DIR/l2
	fi

	log_note "== legacy itself, and its child isn't $u"
	setup_replica
	set_legacy $DST/a/f $DIR/l1
	log_must zfs set mountpoint=$DIR/own $DST/a/f/child
	ismounted $DST/a/f/child || log_must zfs mount $DST/a/f/child
	move_source
	receive_moved $u
	mounted_at $DST/b/f $DIR/l1
	mounted_at $DST/b/f/child $DIR/own

	log_note "== two legacy children that are mounted below it $u"
	setup_replica
	log_must zfs create -o mountpoint=legacy $DST/a/f/local
	set_legacy $DST/a/f/child $DIR/top/dst/a/f/child
	set_legacy $DST/a/f/local $DIR/top/dst/a/f/local
	move_source
	receive_moved $u
	mounted_at $DST/b/f $DIR/top/dst/b/f
	for fs in child local; do
		[[ $fs == local ]] && ! datasetexists $DST/b/f/local && continue
		not_mounted $DST/b/f/$fs
	done
	log_must eval "grep 'warning.*mounted again with mount(8)' $ERR |" \
	    "grep -q '$DST/a/f/child'"
	log_must eval "grep 'warning.*mounted again with mount(8)' $ERR |" \
	    "grep -q '$DST/a/f/local'"

	log_note "== a legacy child that is mounted at the new place $u"
	setup_replica
	set_legacy $DST/a/f/child $DIR/top/dst/b/f
	move_source
	receive_moved $u
	mounted_at $DST/b/f $DIR/top/dst/b/f
	if [[ -n $(mounts_of $DST/b/f/child) ]]; then
		log_must zfs unmount $DST/b/f
		mounted_at $DST/b/f/child $DIR/top/dst/b/f
	fi

	log_note "== clones, one of them busy $u"
	setup_replica
	log_must zfs clone -o mountpoint=legacy $DST/a/f@1 $TOP/clone
	log_must mount -t zfs $TOP/clone $DIR/l1
	log_must zfs clone -o mountpoint=$DIR/own $DST/a/f@1 $TOP/busy
	move_source
	log_must cd $DIR/own
	receive_moved $u
	log_must cd /
	log_must test "$(mounts_of $TOP/clone)" == "$DIR/l1"
	log_must test "$(mounts_of $TOP/busy)" == "$DIR/own"
	mounted_at $DST/b/f $DIR/top/dst/b/f
	mounted_at $DST/b/f/child $DIR/top/dst/b/f/child

	log_note "== a clone that is mounted below it $u"
	setup_replica
	log_must zfs set mountpoint=$DIR/own $DST/a/f
	log_must zfs clone -o mountpoint=$DIR/own/clone $DST/a/f@1 $TOP/clone
	move_source
	receive_moved $u
	mounted_at $DST/b/f $DIR/own
	mounted_at $DST/b/f/child $DIR/own/child
	log_must test "$(mounts_of $TOP/clone)" == "$DIR/own/clone"

	log_note "== the old names are used for new file systems $u"
	setup_replica
	set_legacy $DST/a/f/child $DIR/l1
	log_must zfs rename $SRC/a/f $SRC/b/f
	log_must eval "echo new > $DIR/top/src/b/f/child/file"
	log_must zfs create $SRC/a/f
	log_must zfs create $SRC/a/f/child
	log_must eval "echo new > $DIR/top/src/a/f/child/file"
	log_must zfs snapshot -r $SRC@2
	log_must eval "zfs send -R -i @1 $SRC@2 > $STREAM"
	log_must eval "zfs receive -F $u $DST < $STREAM"
	mounted_at $DST/b/f/child $DIR/l1
	if [[ -z $u ]]; then
		mounted_at $DST/a/f/child $DIR/top/dst/a/f/child
	else
		log_mustnot ismounted $DST/a/f/child
	fi

	for again in no yes; do
		log_note "== legacy children gone, created again: $again $u"
		setup_replica
		log_must zfs create $SRC/a/f/two
		log_must zfs snapshot -r $SRC@1b
		log_must eval "zfs send -R -i @1 $SRC@1b | zfs receive -F $DST"
		set_legacy $DST/a/f/child $DIR/l1
		set_legacy $DST/a/f/two $DIR/l2
		log_must zfs destroy -r $SRC/a/f/child
		log_must zfs destroy -r $SRC/a/f/two
		log_must zfs rename $SRC/a/f $SRC/b/f
		log_must eval "echo new > $DIR/top/src/b/f/file"
		if [[ $again == yes ]]; then
			log_must zfs create $SRC/b/f/child
			log_must eval "echo new > $DIR/top/src/b/f/child/file"
		fi
		log_must zfs snapshot -r $SRC@2
		log_must eval "zfs send -R -i @1b $SRC@2 > $STREAM"
		log_must eval "zfs receive -F $u $DST < $STREAM"
		mounted_at $DST/b/f $DIR/top/dst/b/f
		log_mustnot datasetexists $DST/b/f/two
		log_must test -z "$(zfs list -H -o name -r $DST | grep recv-)"
		log_must test -z "$(mount | grep "$DIR/l[12] ")"
		if [[ $again == yes ]]; then
			log_must datasetexists $DST/b/f/child@2
			ismounted $DST/b/f/child ||
			    log_must zfs mount $DST/b/f/child
			mounted_at $DST/b/f/child $DIR/top/dst/b/f/child
		else
			log_mustnot datasetexists $DST/b/f/child
		fi
	done
done

log_note "== an encrypted legacy child"
setup_replica
log_must zfs destroy -r $DST
log_must zfs destroy -r $SRC/a/f/child
log_must zfs destroy -r $SRC@1
log_must eval "echo password | zfs create -o encryption=on" \
    "-o keyformat=passphrase $SRC/a/f/child"
log_must zfs snapshot -r $SRC@1
log_must eval "zfs send -w -R $SRC@1 | zfs receive $DST"
log_must eval "echo password | zfs load-key $DST/a/f/child"
set_legacy $DST/a/f/child $DIR/l1
move_source -w
receive_moved
mounted_at $DST/b/f $DIR/top/dst/b/f
mounted_at $DST/b/f/child $DIR/l1

log_pass "A receive that moves a file system leaves legacy ones mounted"
