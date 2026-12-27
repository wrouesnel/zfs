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
#	"zfs set mountpoint=..." unmounts file systems.  If it fails, or if
#	another property of the same command does, the ones that were mounted
#	are mounted again, where their properties say now.
#
# STRATEGY:
#	1. Set a mountpoint together with a quota or a reservation that can't
#	   be set.  What was mounted is mounted at the new mountpoint, and
#	   what wasn't stays unmounted.  The error is only about the property
#	   that failed.
#	2. The same if the mountpoint is the property that fails, and if a
#	   file system is busy: everything is where it was.
#	3. The same with canmount=off, and to and from legacy and none.
#	4. The same with a mountpoint that can't be used: there is a second
#	   message, and the exit status stays.
#	5. File systems that were shared are shared again.
#

verify_runnable "global"

TOP=$TESTPOOL/setfail
FS=$TOP/fs
DIR=$TEST_BASE_DIR/setfail.$$
ERR=$DIR.err
OLDPOOL=setfail15.$$

function cleanup
{
	cd /
	datasetexists $TOP && destroy_dataset $TOP -r
	poolexists $OLDPOOL && destroy_pool $OLDPOOL
	rm -rf $DIR $DIR.new $DIR.own $DIR.legacy $DIR.file $DIR.disk $ERR $ERR.all
}

# fs, child and noauto are mounted; unmounted, noauto2 and off aren't.  own has
# a mountpoint of its own, and legacy is mounted by hand.
function setup_fs
{
	datasetexists $TOP && destroy_dataset $TOP -r
	rm -rf $DIR $DIR.new $DIR.own $DIR.legacy
	log_must mkdir -p $DIR.legacy
	log_must zfs create -o mountpoint=$DIR -o canmount=off $TOP
	log_must zfs create $FS
	log_must zfs create $FS/child
	log_must zfs create $FS/unmounted
	log_must zfs unmount $FS/unmounted
	log_must zfs create -o canmount=noauto $FS/noauto
	log_must zfs mount $FS/noauto
	log_must zfs create -o canmount=noauto $FS/noauto2
	log_must zfs create -o canmount=off $FS/off
	log_must zfs create -o mountpoint=$DIR.own $FS/own
	log_must zfs create -o mountpoint=legacy $FS/legacy
	log_must mount -t zfs $FS/legacy $DIR.legacy
	for d in $DIR/fs $DIR/fs/child $DIR/fs/noauto $DIR.own $DIR.legacy; do
		log_must eval "echo $d > $d/file"
	done
	log_must dd if=/dev/urandom of=$DIR/fs/data bs=1M count=2
	sync_pool ${TOP%%/*}
}

function expect_mounted # dataset directory [directory-at-setup]
{
	log_must test "$(zfs mount | awk -v ds=$1 '$1 == ds { print $2 }')" \
	    == "$2"
	log_must test "$(<$2/file)" == "${3:-$2}"
}

function expect_children # directory
{
	expect_mounted $FS/child $1/child $DIR/fs/child
	expect_mounted $FS/noauto $1/noauto $DIR/fs/noauto
	expect_mounted $FS/own $DIR.own
	expect_mounted $FS/legacy $DIR.legacy
	for fs in unmounted noauto2 off; do
		log_mustnot ismounted $FS/$fs
	done
}

function expect_all # directory
{
	expect_mounted $FS $1 $DIR/fs
	expect_children $1
}

# The command has to fail with the message, only that one, and with the status
# that it has without a mountpoint.
function set_fails # messages message property...
{
	typeset count=$1 message=$2 status
	shift 2

	zfs set "$@" $FS 2> $ERR.all
	status=$?
	# libshare in a debug build
	grep -v "^foreach_nfs_host_cb" $ERR.all > $ERR
	log_note "zfs set $(echo "$*" | cut -c 1-200): exit $status: $(<$ERR)"
	((status == want_status)) || log_fail "exit status $status," \
	    "expected $want_status"
	[[ $(head -n 1 $ERR) == *"$message"* ]] ||
	    log_fail "the first message isn't '$message'"
	(($(wc -l < $ERR) == count)) || log_fail "expected $count message(s)"
}

log_assert "A zfs set that fails doesn't leave file systems unmounted"
log_onexit cleanup

setup_fs
zfs set quota=1M $FS 2> $ERR
want_status=$?
log_must test $want_status -ne 0
log_must grep -q "size is less than" $ERR

for bad in quota=1M reservation=1E; do
	[[ $bad == quota* ]] && msg="size is less than" ||
	    msg="size is greater than"
	log_note "== mountpoint and $bad"
	setup_fs
	set_fails 1 "$msg" mountpoint=$DIR.new $bad
	expect_all $DIR.new
	set_fails 1 "$msg" $bad mountpoint=$DIR/fs
	expect_all $DIR/fs

	log_note "== canmount=off and $bad"
	set_fails 1 "$msg" canmount=off $bad
	log_mustnot ismounted $FS
	expect_children $DIR/fs
	set_fails 1 "$msg" canmount=on mountpoint=$DIR.new $bad
	log_mustnot ismounted $FS
	expect_children $DIR.new
	setup_fs
	set_fails 1 "$msg" canmount=noauto mountpoint=$DIR.new $bad
	expect_all $DIR.new

	log_note "== -u and $bad"
	set_fails 1 "$msg" -u mountpoint=$DIR/fs $bad
	expect_all $DIR.new

	for none in legacy none; do
		log_note "== $none and $bad"
		setup_fs
		set_fails 1 "$msg" mountpoint=$none $bad
		for fs in $FS $FS/child $FS/noauto; do
			log_mustnot ismounted $fs
		done
		expect_mounted $FS/own $DIR.own
		expect_mounted $FS/legacy $DIR.legacy
		set_fails 1 "$msg" mountpoint=$DIR.new $bad
		log_mustnot ismounted $FS
		[[ $none == none ]] && continue

		log_must zfs set -u mountpoint=legacy $FS
		log_must mkdir -p $DIR.new
		log_must mount -t zfs $FS $DIR.new
		set_fails 1 "$msg" mountpoint=$DIR/fs $bad
		expect_mounted $FS $DIR/fs
	done
done

log_note "== a busy file system"
setup_fs
for busy in $DIR/fs/child $DIR/fs; do
	log_must cd $busy
	set_fails 1 "cannot unmount '$busy'" mountpoint=$DIR.new
	expect_all $DIR/fs
	set_fails 1 "cannot unmount '$busy'" exec=off mountpoint=$DIR.new
	expect_all $DIR/fs
	log_must cd /
done
log_must test "$(get_prop exec $FS)" == "on"

log_note "== a mountpoint that can't be used"
setup_fs
log_must zfs destroy -r $FS/child
log_must zfs destroy -r $FS/noauto
log_must touch $DIR.file
set_fails 2 "size is less than" mountpoint=$DIR.file/fs quota=1M
log_must grep -q "cannot mount" $ERR
log_mustnot ismounted $FS
log_must zfs set mountpoint=$DIR/fs $FS
expect_mounted $FS $DIR/fs

log_note "== shared file systems"
setup_fs
log_must zfs set sharenfs=on $FS
# That mounts what can be shared.
log_must zfs unmount $FS/unmounted
if is_shared $FS && is_shared $FS/child; then
	set_fails 1 "size is less than" mountpoint=$DIR.new quota=1M
	for fs in $FS $FS/child; do
		log_must is_shared $fs
	done
	log_mustnot is_shared $DIR/fs
	expect_children $DIR.new
	log_must cd $DIR.new
	set_fails 1 "cannot unmount '$DIR.new'" mountpoint=$DIR/fs
	log_must cd /
	for fs in $FS $FS/child; do
		log_must is_shared $fs
	done
	log_must zfs set sharenfs=off $FS
	set_fails 1 "size is less than" sharenfs=on quota=1M
	log_must is_shared $FS
	log_must zfs set sharenfs=off $FS
else
	log_note "NFS can't be used here, not tested"
fi

# The limit for a string was 1024 bytes before pool version 16.
log_note "== a mountpoint that is too long for the pool, and exec=off"
destroy_dataset $TOP -r
log_must truncate -s $MINVDEVSIZE $DIR.disk
log_must zpool create -o version=15 -O mountpoint=none $OLDPOOL $DIR.disk
TOP=$OLDPOOL/setfail
FS=$TOP/fs
long=$DIR
while ((${#long} < 1100)); do
	long=$long/$(printf '%0100d' 0)
done
for order in "mountpoint=$long exec=off" "exec=on mountpoint=$long"; do
	setup_fs
	set_fails 1 "cannot set property" $order
	log_must test "$(get_prop mountpoint $FS)" == "$DIR/fs"
	expect_all $DIR/fs
	set_fails 1 "cannot set property" exec=off mountpoint=$long
	log_must test "$(get_prop exec $FS)" == "off"
done

log_pass "A zfs set that fails doesn't leave file systems unmounted"
