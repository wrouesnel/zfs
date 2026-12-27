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
#	A replication stream that moves a file system leaves it mounted, also
#	if it has a mountpoint of its own.
#
# STRATEGY:
#	1. Receive a stream that moves a mounted file system with a child, with
#	   and without -u: with an inherited mountpoint, with their own ones,
#	   with canmount=noauto, and with encryption.  They are mounted where
#	   their mountpoint says, with the new data.
#	2. If it wasn't mounted, it still isn't.
#	3. If two file systems swap their names, both stay mounted.
#	4. If the stream is cut off, they are mounted as well.
#

verify_runnable "global"

log_assert "A file system that a receive moves is mounted afterwards"
log_onexit moved_cleanup

for u in "" -u; do
	log_note "== inherited $u"
	setup_replica
	move_source
	receive_moved $u
	mounted_at $DST/b/f $DIR/top/dst/b/f
	mounted_at $DST/b/f/child $DIR/top/dst/b/f/child

	log_note "== its own mountpoint $u"
	setup_replica
	log_must zfs set mountpoint=$DIR/own $DST/a/f
	move_source
	receive_moved $u
	mounted_at $DST/b/f $DIR/own
	mounted_at $DST/b/f/child $DIR/own/child

	log_note "== its own mountpoint, for the child only $u"
	setup_replica
	log_must zfs set mountpoint=$DIR/own $DST/a/f/child
	move_source
	receive_moved $u
	mounted_at $DST/b/f $DIR/top/dst/b/f
	mounted_at $DST/b/f/child $DIR/own

	log_note "== its own mountpoint and canmount=noauto $u"
	setup_replica
	log_must zfs set mountpoint=$DIR/own $DST/a/f
	log_must zfs set canmount=noauto $DST/a/f
	ismounted $DST/a/f || log_must zfs mount $DST/a/f
	ismounted $DST/a/f/child || log_must zfs mount $DST/a/f/child
	move_source
	receive_moved $u
	mounted_at $DST/b/f $DIR/own
	mounted_at $DST/b/f/child $DIR/own/child

	log_note "== its own mountpoint, not mounted $u"
	setup_replica
	log_must zfs set mountpoint=$DIR/own $DST/a/f
	log_must zfs unmount $DST/a/f
	move_source
	receive_moved $u
	not_mounted $DST/b/f $DST/b/f/child
done

log_note "== encrypted, with its own mountpoint"
setup_replica
log_must zfs destroy -r $SRC
log_must zfs destroy -r $DST
for fs in $SRC $SRC/a $SRC/b; do
	log_must zfs create $fs
done
log_must eval "echo password | zfs create -o encryption=on" \
    "-o keyformat=passphrase $SRC/a/f"
log_must zfs create $SRC/a/f/child
log_must zfs snapshot -r $SRC@1
log_must eval "zfs send -w -R $SRC@1 | zfs receive $DST"
log_must eval "echo password | zfs load-key $DST/a/f"
log_must zfs set mountpoint=$DIR/own $DST/a/f
ismounted $DST/a/f || log_must zfs mount $DST/a/f
ismounted $DST/a/f/child || log_must zfs mount $DST/a/f/child
move_source -w
receive_moved
mounted_at $DST/b/f $DIR/own
mounted_at $DST/b/f/child $DIR/own/child

log_note "== two that swap their names"
setup_replica
log_must zfs create $SRC/b/f
log_must eval "echo old > $DIR/top/src/b/f/file"
log_must zfs snapshot $SRC/b/f@1
log_must eval "zfs send $SRC/b/f@1 | zfs receive $DST/b/f"
log_must zfs set mountpoint=$DIR/own $DST/a/f
log_must zfs set mountpoint=$DIR/l1 $DST/b/f
log_must zfs rename $SRC/b/f $SRC/other
move_source
log_must zfs rename $SRC/other $SRC/a/f
log_must eval "echo new > $DIR/top/src/a/f/file"
log_must zfs destroy -r $SRC@2
log_must zfs snapshot -r $SRC@2
log_must eval "zfs send -R -i @1 $SRC@2 > $STREAM"
receive_moved
mounted_at $DST/b/f $DIR/own
mounted_at $DST/b/f/child $DIR/own/child
mounted_at $DST/a/f $DIR/l1

log_note "== a stream that is cut off"
setup_replica
log_must zfs set mountpoint=$DIR/own $DST/a/f
move_source
log_must eval "head -c $(($(stat_size $STREAM) - 400)) $STREAM > $STREAM.cut"
log_mustnot eval "zfs receive -F $DST < $STREAM.cut"
rm -f $STREAM.cut
log_must test "$(mounts_of $DST/b/f)" == "$DIR/own"
log_must test "$(mounts_of $DST/b/f/child)" == "$DIR/own/child"

log_pass "A file system that a receive moves is mounted afterwards"
