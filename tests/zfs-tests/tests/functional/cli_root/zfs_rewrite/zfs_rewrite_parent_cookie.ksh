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

# DESCRIPTION:
#	zfs rewrite -N records the directory entry cookie of files and
#	directories that have none or a stale one, such as objects linked
#	by an implementation that didn't record cookies, without rewriting
#	their data.
#
# STRATEGY:
#	1. Receive a dataset with objects that OpenZFS 2.4.1 created (no
#	   cookie) or renamed (a stale cookie): directories, one of them
#	   under a fat ZAP directory, files with data, a hard link and a
#	   symlink.
#	2. Save the files' checksums and block pointers.
#	3. Run zfs rewrite -N -r on directories of it, and zfs rewrite -N
#	   without -r on another directory.
#	4. Check with zdb that every file and directory, including the
#	   directories given on the command line, has a valid cookie, and
#	   that the symlink still has none.
#	5. Check that the files' checksums and block pointers are unchanged.
#	6. On Linux, open directories by file handle after a remount and check
#	   that the name of each one and of each ancestor is found by its
#	   cookie, without searching a directory (dirent_name kstat).
#	7. Check that -N is refused with options that rewrite data.
#	8. Check that -N needs write permission on the object: an
#	   unprivileged user can record the cookie of their own directory,
#	   not of a directory or a file they can't write.
#	9. Through a read-only mount of the writable file system (Linux: a
#	   bind mount, FreeBSD: nullfs), check that -N on a file is refused
#	   with EROFS, as opening it for write is, and on Linux that -N on a
#	   directory is too (the ioctl handler checks the mount).
#	10. On Linux, if idmapped mounts are supported, check that write
#	   permission is checked against the owner as the mount the
#	   directory was opened through maps it: a user who owns a directory
#	   only through an idmapped mount can record its cookie there, not
#	   through the file system's own mount.
#	11. Check that -N reports an error for an object from before file
#	   system version 5, which can't have a cookie, and records it once
#	   the object has been converted.
#	12. Remove the newest link of a file and that link's directory, which
#	   the file still records as its parent.  Check that -N leaves the
#	   file alone without an error, also when the directory's object
#	   number is used again by a file.
#	13. Do the same, but leave the parents' object numbers inside larger
#	   dnodes, as after dnodesize was raised on an existing file system.

. $STF_SUITE/include/libtest.shlib

verify_runnable "global"

typeset tmp=$TEST_BASE_DIR/zfs_rewrite_parent_cookie
typeset ds=$TESTPOOL/parent_cookie
typeset mnt=$tmp.mnt
typeset stream=$STF_SUITE/tests/functional/exportfs/blockfiles/older_module.zsend.bz2
typeset user=zrwnuser
typeset group=zrwngroup
typeset -i uid1=1000000 gid1=1000000 uid2=2000000 gid2=2000000

function cleanup
{
	typeset m
	# Before removing anything, which these would reach.
	for m in $tmp.ro $tmp.idmap; do
		if [[ -d $m ]]; then
			umount $m 2>/dev/null
			log_must rmdir $m
		fi
	done
	# mounted under the other one
	datasetexists $ds.v4 && destroy_dataset $ds.v4 -r
	datasetexists $ds.reuse && destroy_dataset $ds.reuse -r
	datasetexists $ds.inner && destroy_dataset $ds.inner -r
	datasetexists $ds && destroy_dataset $ds -r
	rm -rf $tmp.*
	del_user $user
	del_group $group
}

# Check that each path's object has the given cookie state.
function check_cookies # state path...
{
	typeset want=$1
	typeset p obj state
	shift
	log_must sync_pool $TESTPOOL
	for p in "$@"; do
		obj=$(get_objnum $mnt/$p)
		state=$(zdb -ddddd $(zfs list -H -o name $mnt/$p) $obj |
		    awk '/^\tcookie\t/ { print $3 }')
		[[ -n $state ]] || state=absent
		[[ $state == $want ]] ||
		    log_fail "$p ($obj): cookie $state, expected $want"
		log_note "$p ($obj): cookie $state"
	done
}

log_assert "zfs rewrite -N records directory entry cookies, not data"
log_onexit cleanup

# See exportfs_parent_cookie for how the stream was made.
log_must eval "bzcat $stream | zfs recv -o mountpoint=$mnt $ds"

set -A stale small/StaleRenamed small/StaleReused small/StaleAgain \
    big/StaleRenamed big/StaleReused big/StaleAgain \
    other/StaleMoved-small other/StaleMoved-big data/f1
set -A absent small/Unrecorded small/UnrecordedFile big/Unrecorded \
    big/Unrecorded/sub big/UnrecordedFile data data/f0 data/f2 \
    big/link solo
check_cookies stale ${stale[@]}
check_cookies absent ${absent[@]} big/sym

log_must sync_pool $TESTPOOL
for f in f0 f1 f2; do
	xxh128digest $mnt/data/$f > $tmp.$f.hash
	log_must eval "zdb -Ovv $ds data/$f |
	    awk '/ L0 / { print \$3 }' > $tmp.$f.bps"
done

log_must zfs rewrite -N -r $mnt/small $mnt/big $mnt/other $mnt/data
log_must zfs rewrite -N $mnt/solo
check_cookies valid small big other ${stale[@]} ${absent[@]}
check_cookies absent big/sym

log_must sync_pool $TESTPOOL
for f in f0 f1 f2; do
	log_must [ "$(xxh128digest $mnt/data/$f)" = \
	    "$(cat $tmp.$f.hash)" ]
	log_must eval "zdb -Ovv $ds data/$f |
	    awk '/ L0 / { print \$3 }' > $tmp.$f.bps2"
	log_must [ -s $tmp.$f.bps ]
	log_must cmp $tmp.$f.bps $tmp.$f.bps2
done

if is_linux; then
	log_must python3 - $mnt $ds big/Unrecorded/sub \
	    small/StaleRenamed big/StaleReused other/StaleMoved-big \
	    solo <<'PY'
import ctypes, os, subprocess, sys

libc = ctypes.CDLL(None, use_errno=True)
mnt, ds, rels = sys.argv[1], sys.argv[2], sys.argv[3:]

class FH(ctypes.Structure):
    _fields_ = [("handle_bytes", ctypes.c_uint), ("handle_type", ctypes.c_int),
                ("f_handle", ctypes.c_ubyte * 128)]

def handle(p):
    fh, mid = FH(handle_bytes=128), ctypes.c_int()
    if libc.name_to_handle_at(-100, p.encode(), ctypes.byref(fh),
                              ctypes.byref(mid), 0) != 0:
        sys.exit("name_to_handle_at %s: %s" %
                 (p, os.strerror(ctypes.get_errno())))
    return fh

def kstats():
    lines = open("/proc/spl/kstat/zfs/dirent_name").read().splitlines()
    return {w[0]: int(w[2]) for w in (l.split() for l in lines[2:])}

fails = 0
for rel, fh in [(r, handle(mnt + "/" + r)) for r in rels]:
    for c in ("unmount", "mount"):
        subprocess.run(["zfs", c, ds], check=True)
    mfd = os.open(mnt, os.O_RDONLY | os.O_DIRECTORY)
    k0 = kstats()
    fd = libc.open_by_handle_at(mfd, ctypes.byref(fh), os.O_RDONLY)
    k1 = kstats()
    os.close(mfd)
    if fd < 0:
        print("FAIL: open_by_handle_at %s: %s" %
              (rel, os.strerror(ctypes.get_errno())))
        fails += 1
        continue
    got = os.readlink("/proc/self/fd/%d" % fd)
    os.close(fd)
    hits = k1["cookie_hits"] - k0["cookie_hits"]
    searches = k1["searches"] - k0["searches"]
    # the directory and each ancestor below the root, by cookie
    want = len(rel.split("/"))
    msg = "%s: %s, cookie_hits +%d, searches +%d" % (rel, got, hits,
                                                      searches)
    if got != mnt + "/" + rel or hits != want or searches != 0:
        print("FAIL: %s, expected cookie_hits +%d, searches +0" %
              (msg, want))
        fails += 1
    else:
        print("ok: " + msg)
sys.exit(1 if fails else 0)
PY
fi

for opt in -C -P -S -W "-o 0" "-l 131072"; do
	log_mustnot zfs rewrite -N $opt $mnt/data/f0
done

# Write permission on the object is needed: a directory can't have a
# writable descriptor, so the kernel checks it; a file needs one.
log_must add_group $group
log_must add_user $group $user
log_must chown $user $mnt/perm/mine
log_mustnot user_run $user zfs rewrite -N $mnt/perm/theirs
log_mustnot user_run $user zfs rewrite -N $mnt/perm/mine/theirs.f
log_must user_run $user zfs rewrite -N $mnt/perm/mine
check_cookies absent perm/theirs perm/mine/theirs.f
check_cookies valid perm/mine

# A read-only mount refuses -N, though the file system doesn't.
log_must mkdir $tmp.ro
if is_linux; then
	log_must mount --bind $mnt $tmp.ro
	log_must mount -o remount,bind,ro $tmp.ro
else
	log_must mount -t nullfs -o ro $mnt $tmp.ro
fi
log_mustnot_expect "Read-only file system" zfs rewrite -N $tmp.ro/perm/robind/f
check_cookies absent perm/robind/f
if is_linux; then
	log_mustnot_expect "Read-only file system" \
	    zfs rewrite -N $tmp.ro/perm/robind
	check_cookies absent perm/robind
fi
log_must zfs rewrite -N $mnt/perm/robind $mnt/perm/robind/f
check_cookies valid perm/robind perm/robind/f
log_must umount $tmp.ro

if is_linux; then
	# Write permission as the mount maps the owner: uid1 owns mapped,
	# which the idmapped mount shows as owned by uid2.
	if idmap_util -c $mnt; then
		typeset as2="setpriv --reuid $uid2 --regid $gid2 --clear-groups"
		log_must chown $uid1:$gid1 $mnt/perm/idmap/mapped
		log_must mkdir $tmp.idmap
		log_must idmap_util -m "u:$uid1:$uid2:1" -m "g:$gid1:$gid2:1" \
		    $mnt/perm/idmap $tmp.idmap
		log_must test "$uid2 $gid2" = \
		    "$(stat -c '%u %g' $tmp.idmap/mapped)"
		log_mustnot_expect "Permission denied" \
		    $as2 zfs rewrite -N $mnt/perm/idmap/mapped
		check_cookies absent perm/idmap/mapped
		log_must $as2 zfs rewrite -N $tmp.idmap/mapped
		check_cookies valid perm/idmap/mapped
	else
		log_note "idmapped mounts not supported, not checked"
	fi
fi

# An object without SA has no room for a cookie, which isn't a success.
log_must zfs create -o version=4 -o mountpoint=$mnt/v4 $ds.v4
log_must mkdir $mnt/v4/d
log_mustnot_expect "Operation not supported" zfs rewrite -N $mnt/v4/d
log_must zfs upgrade -V 5 $ds.v4
log_mustnot_expect "Operation not supported" zfs rewrite -N $mnt/v4/d
log_must chmod 0750 $mnt/v4/d
check_cookies absent v4/d
log_must zfs rewrite -N $mnt/v4/d
check_cookies valid v4/d

# A file whose recorded parent is gone: there is nothing to record, whatever
# has the parent's object number now.  After a remount the lowest free object
# numbers are used first.
log_must zfs create -o mountpoint=$mnt/reuse $ds.reuse
log_must mkdir $mnt/reuse/A $mnt/reuse/B
log_must touch $mnt/reuse/A/f
log_must ln $mnt/reuse/A/f $mnt/reuse/B/f
typeset parent=$(get_objnum $mnt/reuse/B)
log_must rm $mnt/reuse/B/f
log_must rmdir $mnt/reuse/B
log_must zfs rewrite -N $mnt/reuse/A/f
check_cookies stale reuse/A/f
typeset reused=""
for try in {1..5}; do
	log_must sync_pool $TESTPOOL
	log_must zfs unmount $ds.reuse
	log_must zfs mount $ds.reuse
	for i in {1..200}; do
		touch $mnt/reuse/n$try.$i || log_fail "touch failed"
		if [[ $(get_objnum $mnt/reuse/n$try.$i) == $parent ]]; then
			reused=n$try.$i
			break 2
		fi
	done
done
[[ -n $reused ]] || log_fail "object number $parent wasn't used again"
log_note "$reused has the object number $parent now"
log_must zfs rewrite -N $mnt/reuse/A/f
log_must zfs rewrite -N -r $mnt/reuse/A
check_cookies stale reuse/A/f
check_cookies valid reuse/A

# The same with the parent's object number inside a larger dnode: neither free
# nor an object.  The parents have 512-byte dnodes and consecutive numbers,
# where 2k dnodes, of four numbers each, are made then.
log_must zfs create -o dnodesize=legacy -o mountpoint=$mnt/inner $ds.inner
log_must mkdir $mnt/inner/A
log_must mkdir $mnt/inner/B{1..16}
typeset -A parents owner
for i in {1..16}; do
	log_must touch $mnt/inner/A/f$i
	log_must ln $mnt/inner/A/f$i $mnt/inner/B$i/f
	parents[$i]=$(get_objnum $mnt/inner/B$i)
done
log_must rm $mnt/inner/B{1..16}/f
log_must rmdir $mnt/inner/B{1..16}
log_must zfs set dnodesize=2k $ds.inner
typeset inside="" obj name
typeset -i p q
for try in {1..5}; do
	log_must sync_pool $TESTPOOL
	log_must zfs unmount $ds.inner
	log_must zfs mount $ds.inner
	log_must touch $mnt/inner/n$try.{1..100}
	log_must sync_pool $TESTPOOL
	ls -i $mnt/inner > $tmp.ls
	while read -r obj name; do
		[[ $name == n* ]] && owner[$obj]=$name
	done < $tmp.ls
	for i in {1..16}; do
		p=${parents[$i]}
		for ((q = p - 3; q < p; q++)); do
			[[ -n ${owner[$q]} ]] || continue
			# zdb has the size of the dnode on disk
			log_must eval "zdb -dddd $ds.inner $q |
			    awk '\$1 == $q { s = \$6 } END { exit s != \"2K\" }'"
			log_note "$p is inside the dnode of ${owner[$q]} ($q)"
			inside="$inside inner/A/f$i"
		done
	done
	[[ -n $inside ]] && break
done
[[ -n $inside ]] || log_fail "no parent's number is inside a larger dnode"
check_cookies stale $inside
for i in {1..16}; do
	log_must zfs rewrite -N $mnt/inner/A/f$i
done
log_must zfs rewrite -N -r $mnt/inner/A
check_cookies stale $inside
check_cookies valid inner/A

log_pass "zfs rewrite -N records directory entry cookies, not data"
