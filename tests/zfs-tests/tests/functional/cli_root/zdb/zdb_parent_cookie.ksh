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
#	zdb -dddd and -ddddd find an object's directory entry by its cookie,
#	without searching the directory, which would make a dump of a large
#	directory's files quadratic.  Only -dddddd searches, to check the
#	cookie.
#
# STRATEGY:
#	1. On a pool on a file, create a directory large enough for a fat ZAP
#	   with many leaves.  Export the pool.
#	2. Overwrite every copy of the directory's first leaf, block 1 (a leaf
#	   that is split keeps the lower half of its hashes, so block 1 stays
#	   the first one that a search reads).  Now any search fails.
#	3. Check that zdb -dddd still finds the cookies of the files in other
#	   leaves valid, and that -ddddd still prints their paths.
#	4. Check that zdb -dddddd can't confirm them, which shows that the
#	   damage would have been noticed.
#

verify_runnable "global"

typeset dir=$TEST_BASE_DIR/zdb_parent_cookie
typeset vdev=$dir/vdev
typeset pool=${TESTPOOL}_cookie
typeset -i nfiles=100

function cleanup
{
	poolexists $pool && destroy_pool $pool
	rm -rf $dir
}

# Count the lines matching an awk condition in zdb's output for the files.
function zdb_count # -d... condition
{
	zdb -e -p $dir $1 $pool/fs ${objs[@]} 2>/dev/null | awk "$2 { n++ }
	    END { print n + 0 }"
}

log_assert "zdb finds directory entries by cookie, without a search"
log_onexit cleanup

log_must mkdir -p $dir
log_must truncate -s $MINVDEVSIZE $vdev
log_must zpool create -O mountpoint=none $pool $vdev
log_must zfs create -o mountpoint=$dir/mnt $pool/fs
log_must mkdir $dir/mnt/d
log_must eval "touch $dir/mnt/d/f{1..5000}"
typeset dobj=$(get_objnum $dir/mnt/d)
set -A objs
typeset -i i
for ((i = 1; i <= nfiles; i++)); do
	objs[i - 1]=$(get_objnum $dir/mnt/d/f$((i * 50)))
done
log_must sync_pool $pool
log_must zpool export $pool

typeset -i n=$(zdb_count -dddddd '/^\tcookie\t.* valid$/')
((n == nfiles)) || log_fail "$n of $nfiles cookies valid before the damage"

# The offset (in units of the block size) and the DVAs of block 1
set -A blk $(zdb -e -p $dir -dddddd $pool/fs $dobj | awk '
    /Indirect blocks:/ { inblocks = 1 }
    inblocks && $2 == "L0" && ++n == 2 {
	for (i = 3; i <= NF; i++)
		if ($i ~ /^0:[0-9a-f]+:[0-9a-f]+$/)
			print $i
    }')
((${#blk[@]} > 0)) || log_fail "no block 1 of the directory with DVAs"
log_note "the directory's first leaf: ${blk[*]}"
for dva in "${blk[@]}"; do
	set -A d $(echo $dva | tr ':' ' ')
	typeset -i offset=$((16#${d[1]}))
	typeset -i asize=$((16#${d[2]}))
	# DVA offsets start after the 4M of front labels and boot block.
	log_must dd if=/dev/urandom of=$vdev bs=512 conv=notrunc \
	    seek=$(((4194304 + offset) / 512)) count=$((asize / 512))
done

# The directory has dozens of leaves; few of the files are in the first.
typeset -i min=$((nfiles * 8 / 10))
n=$(zdb_count -dddddd '/^\tcookie\t.* valid$/')
((n == 0)) || log_fail "-dddddd confirmed $n cookies: no search failed"
n=$(zdb_count -dddd '/^\tcookie\t.* valid$/')
((n >= min)) || log_fail "-dddd: only $n of $nfiles cookies valid"
log_note "-dddd: $n of $nfiles cookies valid"
n=$(zdb_count -ddddd '/^\tpath\t\/d\/f[0-9]+$/')
((n >= min)) || log_fail "-ddddd: only $n of $nfiles paths found"
log_note "-ddddd: $n of $nfiles paths found"

log_pass "zdb finds directory entries by cookie, without a search"
