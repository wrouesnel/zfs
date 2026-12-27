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

. $STF_SUITE/tests/functional/cli_root/zfs_mount/zfs_mount.kshlib

#
# DESCRIPTION:
# "mount -o remount MOUNTPOINT" passes the options in the mount table back to
# the kernel.  It must not change how extended attributes are stored.
#
# STRATEGY:
# 1. For xattr=dir, sa and off, remount by mountpoint, read-only and back.
#    Check where a new xattr is stored, and that "zfs get" says the same.
# 2. Change the property after a remount, in both directions, and roll back.
#    The new value must stay in force.
# 3. Mount with the noxattr, xattr, dirxattr and saxattr options.  "zfs get"
#    must report what is in force, also after a remount by mountpoint.
# 4. Change the property while the file system is being remounted.
#

verify_runnable "global"

FS=$TESTPOOL/$TESTFS.xattr
MNT=$TESTDIR.xattr
STOP=$TEST_BASE_DIR/remount_xattr_stop.$$
typeset looppid=

function cleanup
{
	touch $STOP
	[[ -n $looppid ]] && wait $looppid
	rm -f $STOP
	datasetexists $FS && destroy_dataset $FS -r
	[[ -d $MNT ]] && rmdir $MNT
}

#
# Remount by mountpoint.  mount.zfs may not know SELinux's "seclabel", which
# is in the mount table too, so pass the other options by hand in that case.
#
function remount_mountpoint # [option]
{
	typeset opts=$(awk -v m="$MNT" '$2 == m { print $4 }' /proc/mounts)

	if [[ ,$opts, == *,seclabel,* ]]; then
		opts=$(echo ",$opts," | sed 's/,seclabel,/,/; s/^,//; s/,$//')
		mount -o $opts,remount${1:+,$1} $FS $MNT
	else
		mount -o remount${1:+,$1} $MNT
	fi
}

# Where is a new xattr stored?  Prints "sa", "dir" or "off".
function xattr_kind
{
	typeset file out

	file=$(mktemp $MNT/file.XXXXXX) || return 1
	if ! set_xattr test value $file 2>/dev/null; then
		echo off
		return
	fi
	sync_pool $TESTPOOL >/dev/null
	out=$(zdb -dddddd $FS $(get_objnum $file))
	if echo "$out" | grep -q "user.test = value"; then
		echo sa
	elif echo "$out" | grep -qE "^[[:space:]]+xattr[[:space:]]+[0-9]+"; then
		echo dir
	else
		echo "unknown"
	fi
}

# Check what is in force, and that "zfs get" reports it
function check_xattr # kind source when
{
	typeset kind=$(xattr_kind)
	typeset got=$(zfs get -H -o value,source xattr $FS)

	[[ $kind == $1 ]] ||
	    log_fail "$3: new xattrs are stored as '$kind', expected '$1'"
	[[ $got == "$1"$'\t'"$2" ]] ||
	    log_fail "$3: zfs get says '$got', expected '$1 $2'"
	log_note "$3: $kind, $2"
}

log_assert "A remount doesn't change how extended attributes are stored"
log_onexit cleanup

log_must zfs create -o mountpoint=$MNT $FS

# 1. A remount by mountpoint keeps what the property says
for kind in dir sa off; do
	log_must zfs set xattr=$kind $FS
	check_xattr $kind local "xattr=$kind"
	log_must remount_mountpoint
	check_xattr $kind local "xattr=$kind, remounted"
	log_must remount_mountpoint ro
	log_must remount_mountpoint rw
	check_xattr $kind local "xattr=$kind, remounted ro and rw"
	log_must zfs unmount $FS
	log_must zfs mount $FS
done

# 2. A property that is set after a remount wins, and survives a rollback
for kinds in "dir sa" "sa dir" "off dir" "dir off"; do
	log_must zfs set xattr=${kinds% *} $FS
	log_must remount_mountpoint
	log_must zfs set xattr=${kinds#* } $FS
	check_xattr ${kinds#* } local "xattr=${kinds% *}, remounted, then set"
	log_must zfs snapshot $FS@snap
	log_must zfs rollback $FS@snap
	check_xattr ${kinds#* } local "the same after a rollback"
	log_must zfs destroy $FS@snap
done

# 3. Temporary options: property, option, what is in force, source
while read prop opt kind source; do
	log_must zfs set xattr=$prop $FS
	log_must zfs unmount $FS
	log_must zfs mount -o $opt $FS
	check_xattr $kind $source "xattr=$prop, mounted with $opt"
	log_must remount_mountpoint
	check_xattr $kind $source "xattr=$prop, mounted with $opt, remounted"
	log_must zfs snapshot $FS@snap
	log_must zfs rollback $FS@snap
	check_xattr $kind $source "xattr=$prop, mounted with $opt, rolled back"
	log_must zfs destroy $FS@snap
	log_must zfs set xattr=$prop $FS
	check_xattr $prop local "xattr=$prop, set again"
done <<-EOF
	dir xattr    dir local
	sa  xattr    sa  local
	off xattr    sa  temporary
	dir noxattr  off temporary
	sa  noxattr  off temporary
	sa  dirxattr dir temporary
	off dirxattr dir temporary
	dir saxattr  sa  temporary
	dir dirxattr dir local
EOF

# 4. A property that is set during a remount wins
log_must zfs set xattr=sa $FS
(
	while [[ ! -e $STOP ]]; do
		remount_mountpoint || exit 1
	done
) &
looppid=$!
for i in {1..10}; do
	for kind in dir sa; do
		log_must zfs set xattr=$kind $FS
		check_xattr $kind local "xattr=$kind, set during remounts"
	done
done
touch $STOP
log_must wait $looppid
looppid=

log_pass "A remount doesn't change how extended attributes are stored"
