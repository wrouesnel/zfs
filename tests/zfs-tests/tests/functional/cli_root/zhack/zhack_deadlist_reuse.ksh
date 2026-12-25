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
# DESCRIPTION:
#	When a deadlist entry lost its bpobj and the pool used the object
#	number again, the entry names a bpobj of another dataset.  No block
#	of that dataset is freed when the damaged deadlist is used up.
#
# STRATEGY:
#	Once with one such entry, so that the entries don't add up to the
#	deadlist's space, and once with another entry lost next to it, so
#	that the sum alone looks plausible:
#	1. Create "keep", whose head's deadlist lists the blocks of a file
#	   that keep@k1 still has.
#	2. Make entries of x@s3's and of y's deadlist name keep's bpobj.
#	3. Roll back y, and destroy x and y with all of their snapshots.
#	4. Overwrite what was freed, and check keep@k1's file and the pool
#	   with a scrub and with zdb, which must find as much leaked as the
#	   pool counts.  With the lost entry, the pool can't know how the
#	   space is divided between the entries, and may count more.
#	5. Destroy keep's snapshots.  Nothing more may leak.
#

. $STF_SUITE/include/libtest.shlib

verify_runnable "global"

POOL=dlreuse_$$
DIR=$(mktemp -d $TEST_BASE_DIR/dlreuse.XXXXXX) || log_fail "mktemp -d failed"
# Not the system cache file: a system without the repair would import the
# damaged pool at boot.
CACHE=$DIR/cache

function cleanup
{
	poolexists $POOL && destroy_pool $POOL
	rm -f $DIR/vdev $DIR/zdb.out $CACHE
	[[ -d $DIR ]] && rmdir $DIR
}

function writefile # path megabytes
{
	log_must dd if=/dev/urandom of=/$POOL/$1 bs=1M count=$2
}

function damage # zhack arguments
{
	log_must zhack -d $DIR deadlist damage "$@"
}

#
# The pool must count as leaked what zdb finds, and zdb must find no block that
# is in use but not allocated.  Leaves the pool imported.
#
function check_pool # reused|reused-and-lost
{
	typeset freeing leaked found max
	log_must zpool wait -t free $POOL
	log_must sync_pool $POOL
	freeing=$(get_pool_prop freeing $POOL)
	leaked=$(get_pool_prop leaked $POOL)
	[[ $freeing == 0 ]] || log_fail "freeing is stuck at $freeing"
	((leaked > 0)) || log_fail "nothing counts as leaked"
	log_must zpool export $POOL
	zdb -e -p $DIR -bcc $POOL > $DIR/zdb.out 2>&1
	found=$(sed -n 's/.*(leaked \(-*[0-9]*\)).*/\1/p' $DIR/zdb.out)
	[[ $found == +([0-9]) ]] || found=-1
	max=$found
	[[ $1 == reused-and-lost ]] && max=$leaked
	if ((found < 0 || leaked < found || leaked > max)) || \
	    grep -qiE "claim error|assert|panic" $DIR/zdb.out; then
		cat $DIR/zdb.out
		log_fail "zdb finds '$found' leaked, the pool counts $leaked"
	fi
	log_must zpool import -o cachefile=$CACHE -d $DIR $POOL
}

function run_case # reused|reused-and-lost
{
	typeset fs s0 s1 k0 obj sum leaked
	log_note "case: $1"

	log_must truncate -s 1G $DIR/vdev
	log_must zpool create -o cachefile=$CACHE -o ashift=12 \
	    -O compression=off -O atime=off $POOL $DIR/vdev

	log_must zfs create $POOL/keep
	log_must zfs snapshot $POOL/keep@k0
	writefile keep/file 4
	log_must zfs snapshot $POOL/keep@k1
	sum=$(xxh128digest /$POOL/keep/file)
	log_must rm /$POOL/keep/file

	for fs in x y; do
		log_must zfs create $POOL/$fs
		log_must zfs snapshot $POOL/$fs@s0
		writefile $fs/file1 8
		log_must zfs snapshot $POOL/$fs@s1
		writefile $fs/file2 8
		log_must zfs snapshot $POOL/$fs@s2
		log_must rm /$POOL/$fs/file1 /$POOL/$fs/file2
		log_must sync_pool $POOL
	done
	log_must zfs snapshot $POOL/x@s3
	log_must sync_pool $POOL

	k0=$(get_prop createtxg $POOL/keep@k0)
	log_must zpool export $POOL
	obj=$(zdb -e -p $DIR -dddd $POOL/keep | awk -v t=$k0 '
	    /Deadlist:/ { d = 1 }
	    d && $1 == "mintxg" && $2 == t { print $NF; exit }')
	[[ $obj == +([0-9]) ]] || log_fail "keep's bpobj is '$obj'"

	log_must zpool import -o cachefile=$CACHE -d $DIR $POOL
	set -A s0 $(get_prop createtxg $POOL/x@s0) \
	    $(get_prop createtxg $POOL/y@s0)
	set -A s1 $(get_prop createtxg $POOL/x@s1) \
	    $(get_prop createtxg $POOL/y@s1)
	log_must zpool export $POOL

	damage -t ${s1[0]} -o $obj $POOL/x@s3
	damage -t ${s1[1]} -o $obj $POOL/y
	if [[ $1 == reused-and-lost ]]; then
		damage -t ${s0[0]} -o 4294967296 $POOL/x@s3
		damage -t ${s0[1]} -o 4294967296 $POOL/y
	fi

	log_must zpool import -o cachefile=$CACHE -d $DIR $POOL
	log_must zfs rollback $POOL/y@s2
	log_must zfs destroy $POOL/x@s2
	log_must zfs destroy $POOL/x@s1
	log_must zfs destroy -r $POOL/x
	log_must zfs destroy -r $POOL/y
	check_pool $1

	# Reuse whatever was freed.
	log_must zfs create $POOL/new
	writefile new/file 700
	log_must sync_pool $POOL
	log_must zpool export $POOL
	log_must zpool import -o cachefile=$CACHE -d $DIR $POOL
	[[ $(xxh128digest /$POOL/keep/.zfs/snapshot/k1/file) == $sum ]] || \
	    log_fail "keep@k1's file has changed"
	log_must zpool scrub -w $POOL
	log_must check_pool_status $POOL "errors" "No known data errors"

	leaked=$(get_pool_prop leaked $POOL)
	log_must zfs destroy -r $POOL/keep
	check_pool $1
	[[ $(get_pool_prop leaked $POOL) == $leaked ]] || \
	    log_fail "leaked was $leaked before keep was destroyed"
	log_must zpool destroy $POOL
	log_must rm -f $DIR/vdev
}

log_onexit cleanup

log_assert "A damaged deadlist frees no block that another dataset uses"

run_case reused
run_case reused-and-lost

log_pass "A damaged deadlist frees no block that another dataset uses"
