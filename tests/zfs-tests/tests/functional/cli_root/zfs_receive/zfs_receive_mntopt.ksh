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
. $STF_SUITE/include/mount_options.shlib

#
# DESCRIPTION:
#	When "zfs receive" changes properties that are mount options, they
#	take effect in the mounted target and its mounted descendants.
#
# STRATEGY:
#	1. Receive an incremental stream into a mounted file system with a
#	   mounted child, and change the mount options to the restrictive and
#	   to the permissive values: with -o, -F -o, -u -o, with properties in
#	   the stream (-p, -R), and with -x of received values.
#	2. The new values are in force.  With -x of local values, the old ones
#	   stay.
#	3. The values also follow if the target isn't mounted, but its child
#	   is, and a volume can be the target.
#	4. A replication stream moves a file system to another parent.  It has
#	   the values of that parent, and so has its legacy child, if a mount
#	   of that one is left (Linux: the second one is).
#	5. Temporary mount options stay if the values don't change (Linux).
#	6. If another file system is mounted over the child, there is a
#	   warning, the receive succeeds, and the other one isn't changed
#	   (Linux).
#	7. If a receive fails, the values in force are the ones that the
#	   properties have.
#

verify_runnable "global"

TOP=$TESTPOOL/recvopt
SRC=$TOP/src
DST=$TOP/dst
DIR=$TEST_BASE_DIR/recvopt.$$
STREAM=$DIR.stream

function cleanup
{
	exec 9>&-
	is_linux && [[ $(stat -f -c %T $DIR/dst/fs/child) == tmpfs ]] &&
	    umount $DIR/dst/fs/child
	for d in $DIR.legacy $DIR.legacy2; do
		ismounted $d && umount $d
	done
	datasetexists $TOP && destroy_dataset $TOP -r
	rm -rf $DIR $DIR.legacy $DIR.legacy2 $DIR.own $DIR.err $STREAM
}

# The checks change the target, which has to be undone before a receive.  Mount
# it again after that, because a rollback can turn readonly=on into a
# temporary mount option.
function undo_changes # snapshot
{
	log_must zfs rollback $DST/fs@$1
	log_must zfs unmount $DST/fs
	log_must zfs mount $DST/fs
	log_must zfs mount $DST/fs/child
}

# dst/fs and dst/fs/child, received from src and mounted with the values that
# dst has.  src has a second snapshot, with the given properties set before.
function setup_fs # [property=value...]
{
	datasetexists $SRC && destroy_dataset $SRC -r
	datasetexists $DST && destroy_dataset $DST -r
	rm -rf $DIR/dst
	log_must zfs create $SRC
	log_must zfs create $SRC/child
	mntopt_fill $DIR/src $DIR/src/child
	log_must zfs snapshot -r $SRC@1
	log_must zfs create $DST
	log_must eval "zfs send -R $SRC@1 | zfs receive $DST/fs"
	[[ -z $from ]] || log_must zfs set $from $DST
	undo_changes 1
	log_must touch $DIR/src/new $DIR/src/child/new
	(($# == 0)) || log_must zfs set $* $SRC
	log_must zfs snapshot -r $SRC@2
	mntopt_expect "$what, before" $DIR/dst/fs $from
	mntopt_expect "$what, before" $DIR/dst/fs/child $from
	undo_changes 1
}

function receive # send-arguments : receive-arguments
{
	typeset args="$*"
	log_must eval "zfs send ${args%%:*} | zfs receive ${args#*:}" \
	    "2> $DIR.err"
	log_mustnot grep -q "warning" $DIR.err
}

function expect_both # value...
{
	mntopt_expect "$what" $DIR/dst/fs $*
	mntopt_expect "$what" $DIR/dst/fs/child $*
}

log_assert "Mount options that zfs receive changes are in force"
log_onexit cleanup

# A file system that was mounted with readonly=on can be read-only again at the
# end of a receive, whatever the property is.  That isn't about its mount.
mntopt_flags_only="readonly=off"

log_must zfs create -o mountpoint=$DIR -o canmount=off \
    $(for g in $MNTOPT_GROUPS; do
	mntopt_args -o $(mntopt_values $g permissive)
    done) $TOP
from=
what=setup
setup_fs
mntopt_check_setuid $DIR/src

for group in $MNTOPT_GROUPS; do for way in restrictive permissive; do
	to=$(mntopt_values $group $way)
	from=$(mntopt_values $group $(mntopt_reverse $way))
	names=
	for p in $to; do
		names="$names ${p%=*}"
	done

	for opts in "" $([[ $group == access && $way == restrictive ]] &&
	    echo "-F -u"); do
		what="$way, $opts -o"
		log_note "== $what"
		setup_fs
		# A writer keeps the target busy.
		[[ $from == *readonly=on* || $opts == -F ]] ||
		    exec 9>> $DIR/dst/fs/child/file
		receive -i @1 $SRC@2 : $opts $(mntopt_args -o $to) $DST/fs
		expect_both $to
		exec 9>&-
	done

	# Every option doesn't need both groups.
	if [[ $group == program ]]; then
		what="$way, -R"
		log_note "== $what"
		setup_fs $to
		receive -R -i @1 $SRC@2 : -F $DST/fs
		expect_both $to

		what="$way, -x of local values"
		log_note "== $what"
		setup_fs
		log_must zfs set $from $DST/fs
		log_must zfs set $to $DST
		receive -i @1 $SRC@2 : $(mntopt_args -x $names) $DST/fs
		expect_both $from
		continue
	fi

	what="$way, -p"
	log_note "== $what"
	setup_fs $to
	receive -p -i @1 $SRC@2 : $DST/fs
	expect_both $to

	what="$way, -x of received values"
	log_note "== $what"
	log_must zfs set $from $DST
	log_must zfs snapshot $SRC@3
	undo_changes 2
	receive -i @2 $SRC@3 : $(mntopt_args -x $names) $DST/fs
	expect_both $from

	what="$way, a rename in a replication stream"
	log_note "== $what"
	datasetexists $SRC && destroy_dataset $SRC -r
	datasetexists $DST && destroy_dataset $DST -r
	for fs in $SRC $SRC/a $SRC/b $SRC/a/moved $SRC/a/moved/legacy; do
		log_must zfs create $fs
	done
	mntopt_fill $DIR/src/a/moved $DIR/src/a/moved/legacy
	log_must zfs snapshot -r $SRC@1
	log_must eval "zfs send -R $SRC@1 | zfs receive $DST"
	log_must zfs set mountpoint=legacy $DST/a/moved/legacy
	log_must mkdir -p $DIR.legacy $DIR.legacy2
	log_must mount -t zfs $DST/a/moved/legacy $DIR.legacy
	is_linux && log_must mount -t zfs $DST/a/moved/legacy $DIR.legacy2
	log_must zfs set $from $DST/a
	log_must zfs set $to $DST/b
	mntopt_expect "$what, before" $DIR.legacy $from
	log_must zfs rename $SRC/a/moved $SRC/b/moved
	log_must zfs snapshot -r $SRC@2
	receive -R -i @1 $SRC@2 : -F $DST
	log_must datasetexists $DST/b/moved/legacy
	mntopt_expect "$what" $DIR/dst/b/moved $to
	for d in $DIR.legacy $DIR.legacy2; do
		ismounted $d || continue
		mntopt_expect "$what" $d $to
		log_must umount $d
	done
done; done

# The target isn't mounted, but the child is.
from=
for canmount in noauto off; do
	what="canmount=$canmount"
	log_note "== $what"
	setup_fs
	log_must zfs set mountpoint=$DIR.own $DST/fs/child
	log_must zfs unmount $DST/fs
	log_must zfs set canmount=$canmount $DST/fs
	# The mountpoint of the child is gone from it.
	log_must zfs rollback $DST/fs@1
	log_must zfs mount $DST/fs/child
	receive -i @1 $SRC@2 : -o exec=off $DST/fs
	log_mustnot ismounted $DST/fs
	mntopt_expect "$what" $DIR.own exec=off
	log_must zfs unmount $DST/fs/child
	log_must zfs snapshot $SRC@3
	receive -i @2 $SRC@3 : -u -o exec=on $DST/fs
	log_mustnot ismounted $DST/fs
	log_mustnot ismounted $DST/fs/child
done

# A volume, also one that replaces a mounted file system
what=volume
setup_fs
log_must zfs create -V 16M $SRC/vol
log_must zfs snapshot $SRC/vol@1
log_must zfs snapshot $SRC/vol@2
receive $SRC/vol@1 : $DST/vol
receive -i @1 $SRC/vol@2 : -o readonly=on $DST/vol
log_must zfs create -o exec=off $DST/other
receive $SRC/vol@1 : -F $DST/other
log_must test "$(get_prop type $DST/other)" == "volume"

# A failed receive: the only stream is cut off, or the second of two
for opts in -i -I; do
	what="failed receive of $opts"
	setup_fs
	log_must dd if=/dev/urandom of=$DIR/src/data bs=1M count=4
	log_must zfs snapshot $SRC@3
	log_must eval "zfs send $opts @1 $SRC@3 > $STREAM"
	log_must truncate -s 3M $STREAM
	log_mustnot eval \
	    "zfs receive -o exec=off -o setuid=off $DST/fs < $STREAM"
	# A new mount doesn't change what is in force.
	set -A now
	for d in fs fs/child; do for p in exec setuid; do
		now[${#now[*]}]=$(mntopt_in_force $DIR/dst/$d $p)
	done; done
	log_note "in force after a $what: ${now[*]}"
	log_must zfs unmount $DST/fs
	log_must zfs mount $DST/fs
	log_must zfs mount $DST/fs/child
	set -A new
	for d in fs fs/child; do for p in exec setuid; do
		new[${#new[*]}]=$(mntopt_in_force $DIR/dst/$d $p)
	done; done
	[[ "${now[*]}" == "${new[*]}" ]] ||
	    log_fail "$what: ${now[*]}, but ${new[*]} when mounted again"
done

if is_linux; then
	# Temporary mount options
	what="temporary options"
	setup_fs
	log_must zfs unmount $DST/fs
	log_must zfs mount -o nosuid $DST/fs
	log_must zfs mount -o noexec $DST/fs/child
	receive -i @1 $SRC@2 : -o setuid=on -o devices=off $DST/fs
	mntopt_expect "$what" $DIR/dst/fs setuid=off exec=on
	mntopt_expect "$what" $DIR/dst/fs/child exec=off
	for d in $DIR/dst/fs $DIR/dst/fs/child; do
		[[ ,$(mntopt_flags $d), == *,nodev,* ]] ||
		    log_fail "$what: devices=off isn't in force on $d"
	done

	# Another file system over the child
	what="hidden child"
	setup_fs
	log_must mount -t tmpfs tmpfs $DIR/dst/fs/child
	flags=$(mntopt_flags $DIR/dst/fs/child)
	log_must eval "zfs send -i @1 $SRC@2 |" \
	    "zfs receive -o exec=off $DST/fs 2> $DIR.err"
	log_must grep -q "warning: .*$DST/fs/child" $DIR.err
	log_must test "$(mntopt_flags $DIR/dst/fs/child)" == "$flags"
	mntopt_expect "$what" $DIR/dst/fs exec=off
	log_must umount $DIR/dst/fs/child
fi

log_pass "Mount options that zfs receive changes are in force"
