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
#	When damage loses the bpobj of a deadlist entry, the pool stays
#	usable: datasets can be snapshotted, freed into, cloned, promoted,
#	rolled back and destroyed, and their space figures stay those of a
#	pool without the damage.  No block of a damaged deadlist is freed:
#	once the snapshots that hold them are gone, they count as leaked.
#
# STRATEGY:
#	Once with feature@empty_bpobj enabled and once with it disabled, so
#	that no deadlist entry shares the pool's empty bpobj:
#	1. Create a pool with a file system for each case, and a clone.
#	   Export it and copy it.  The copy is the twin.
#	2. In the pool, lose bpobjs with "zhack deadlist damage":
#	   a      an entry of the head's deadlist
#	   b@s3   the entry at b@s1's txg, where b@s2 was taken in the next
#	          txg, so that no key is free between them
#	   c@s1   c is a clone of b@s2; an entry that is older than its origin,
#	          whose blocks count for b, not for c
#	   r      an entry of the head's deadlist, before a rollback
#	3. Do the same to the twin and to the pool: snapshot a and free into
#	   it, destroy b@s3 and c@s1, snapshot b and c, roll back r, clone and
#	   promote, export and import, destroy all snapshots, and then all
#	   datasets.  After each step, record the space figures.
#	4. The figures of both must agree to within a tolerance that is far
#	   below the size of any loss (metadata may compress differently).
#	5. The twin must have nothing leaked.  The pool must have leaked the
#	   blocks on the deadlists of a and b@s3, which are those lost and
#	   some metadata, and zdb must find exactly that much.  c's are freed
#	   by b, and r's are in use again after the rollback.
#	6. Check that zdb showed the lost entry of a as missing before the
#	   repair and as an object after it, and that the pool's history
#	   records the repairs.
#

. $STF_SUITE/include/libtest.shlib

verify_runnable "global"

POOL=dlloss_$$
DIR=$(mktemp -d $TEST_BASE_DIR/dlloss.XXXXXX) || log_fail "mktemp -d failed"
# Not the system cache file: a system without the repair would import the
# damaged pool at boot.
CACHE=$DIR/cache
TOLERANCE=$((512 * 1024))
MB=$((1024 * 1024))

function cleanup
{
	poolexists $POOL && destroy_pool $POOL
	rm -f $DIR/*/vdev $DIR/fig.* $DIR/zdb.out $CACHE
	for d in $DIR/pool $DIR/twin $DIR/lost; do
		[[ -d $d ]] && rmdir $d
	done
	[[ -d $DIR ]] && rmdir $DIR
}

function import # pool|twin
{
	log_must zpool import -o cachefile=$CACHE -d $DIR/$1 $POOL
}

function writefile # path megabytes
{
	log_must dd if=/dev/urandom of=/$POOL/$1 bs=1M count=$2
}

#
# Record the space figures of all datasets after step $2 in $DIR/fig.$1.
#
function figures # pool|twin step
{
	log_must sync_pool $POOL
	zfs list -Hp -r -t filesystem,snapshot \
	    -o name,used,referenced,usedbysnapshots $POOL | \
	    awk -v p=$POOL/ -v s="$2" 'index($1, p) == 1 {
		sub(p, "", $1)
		print s, $1, "used", $2
		print s, $1, "referenced", $3
		if ($4 != "-")
			print s, $1, "usedbysnapshots", $4
	    }' >> $DIR/fig.$1
}

#
# Print the object that zdb lists for dataset $2's deadlist entry $3, or
# "missing".
#
function zdb_entry # pool|lost dataset mintxg
{
	zdb -e -p $DIR/$1 -dddd $2 | awk -v t=$3 '
	    /Deadlist:/ { d = 1 }
	    d && $1 == "mintxg" && $2 == t { print $NF; exit }'
}

function steps # pool|twin
{
	import $1

	# The path in the issue: a snapshot clones the head's deadlist.
	log_must zfs snapshot $POOL/a@s3
	figures $1 a-snapshot
	log_must rm /$POOL/a/file2
	figures $1 a-free

	# b@s3's deadlist is merged into the head's; then the next snapshot
	# adds the key at b@s2's txg.
	log_must zfs destroy $POOL/b@s3
	figures $1 b-destroy
	log_must zfs snapshot $POOL/b@s4
	figures $1 b-snapshot

	log_must zfs destroy $POOL/c@s1
	figures $1 c-destroy
	log_must zfs snapshot $POOL/c@s2
	figures $1 c-snapshot

	log_must zfs rollback -r $POOL/r@s2
	figures $1 r-rollback

	log_must zfs clone $POOL/a@s2 $POOL/d
	writefile d/new 4
	log_must zfs promote $POOL/d
	figures $1 d-promote
	log_must zfs promote $POOL/a
	figures $1 a-promote

	log_must zpool export $POOL
	import $1
	figures $1 import
	log_must eval "zpool status -x $POOL | grep -q 'is healthy'"

	log_must zfs destroy -r $POOL/d
	log_must zfs destroy -r $POOL/c
	for fs in a b r; do
		log_must zfs destroy $POOL/$fs@%
		figures $1 $fs-nosnap
	done
	for fs in a b r; do
		log_must zfs destroy -r $POOL/$fs
	done
	log_must zpool wait -t free $POOL
	log_must sync_pool $POOL
}

function run_case # enabled|disabled
{
	typeset feature=$1 out fs i
	log_note "feature@empty_bpobj=$feature"

	log_must mkdir -p $DIR/pool $DIR/twin $DIR/lost
	log_must rm -f $DIR/fig.pool $DIR/fig.twin
	log_must truncate -s 1G $DIR/pool/vdev
	log_must zpool create -o cachefile=$CACHE -o ashift=12 \
	    -o feature@empty_bpobj=$feature -O compression=off -O atime=off \
	    $POOL $DIR/pool/vdev

	for fs in a r; do
		log_must zfs create $POOL/$fs
		writefile $fs/file1 4
		writefile $fs/file2 4
		log_must zfs snapshot $POOL/$fs@s1
		writefile $fs/file3 8
		log_must zfs snapshot $POOL/$fs@s2
		log_must rm /$POOL/$fs/file3
		log_must sync_pool $POOL
	done

	# b@s1 and b@s2 in consecutive txgs, with blocks born between them.
	log_must zfs create $POOL/b
	writefile b/file1 4
	for i in 1 2 3 4 5 6 7 8; do
		log_must zfs snapshot $POOL/b@s1
		writefile b/file2 8
		log_must zfs snapshot $POOL/b@s2
		s1=$(get_prop createtxg $POOL/b@s1)
		s2=$(get_prop createtxg $POOL/b@s2)
		((s2 == s1 + 1)) && break
		log_must zfs destroy $POOL/b@s1,s2
		log_must rm /$POOL/b/file2
	done
	((s2 == s1 + 1)) || log_note "b@s1 and b@s2 are at txgs $s1 and $s2"
	log_must zfs clone $POOL/b@s2 $POOL/c
	log_must rm /$POOL/b/file2 /$POOL/c/file2
	log_must sync_pool $POOL
	log_must zfs snapshot $POOL/b@s3
	log_must zfs snapshot $POOL/c@s1

	log_must zpool export $POOL
	log_must cp $DIR/pool/vdev $DIR/twin/vdev

	# The entries name an object number that is never allocated, rather than
	# the freed one, which the pool could use again before it loads them.
	for i in "$POOL/a" "$POOL/r" "-t $s1 $POOL/b@s3" "-t $s1 $POOL/c@s1"
	do
		out=$(zhack -d $DIR/pool deadlist damage -o 4294967296 $i)
		(($? == 0)) || log_fail "zhack deadlist damage $i failed"
		log_note "$i: $out"
		[[ $i == $POOL/a ]] && set -A w $out
	done
	# "freed bpobj N of deadlist N entry N"
	typeset key=${w[7]}
	log_must cp $DIR/pool/vdev $DIR/lost/vdev

	steps twin
	typeset leaked=$(get_pool_prop leaked $POOL)
	[[ $leaked == 0 ]] || log_fail "the twin has $leaked bytes leaked"
	log_must zpool destroy $POOL

	# Take the first step alone, to look at a's entry.
	import pool
	log_must zfs snapshot $POOL/a@s3
	log_must zpool export $POOL
	entry=$(zdb_entry pool $POOL/a@s3 $key)
	[[ $entry == +([0-9]) ]] || \
	    log_fail "zdb: a@s3's entry $key is '$entry', expected an object"
	import pool
	log_must zfs destroy $POOL/a@s3
	log_must zpool export $POOL

	steps pool

	# Compare the figures.
	awk -v t=$TOLERANCE '
	    { k = $1 " " $2 " " $3 }
	    FNR == NR { twin[k] = $4; left++; next }
	    !(k in twin) { print "only in the pool: " k; bad = 1; next }
	    {
		d = $4 - twin[k]; n++; left--
		if (d > t || d < -t) {
			print k ": twin " twin[k] ", pool " $4; bad = 1
		}
	    }
	    END {
		print n " figures compared, " left " only in the twin"
		exit(bad || left != 0 || n < 50)
	    }' $DIR/fig.twin $DIR/fig.pool || \
	    log_fail "the space figures differ from the twin's"

	n=$(zpool history -i $POOL | grep -c "deadlist repaired")
	((n >= 4)) || log_fail "$n repairs in the pool's history, expected 4"

	# 8 MB were lost from a (file3) and 8 MB from b@s3 (file2).  The rest
	# of the damaged deadlists is metadata.
	typeset freeing=$(get_pool_prop freeing $POOL)
	leaked=$(get_pool_prop leaked $POOL)
	log_note "freeing $freeing leaked $leaked"
	[[ $freeing == 0 ]] || log_fail "freeing is stuck at $freeing"
	((leaked >= 16 * MB && leaked < 16 * MB + TOLERANCE)) || \
	    log_fail "leaked is $leaked, expected about $((16 * MB))"
	log_must zpool export $POOL
	zdb -e -p $DIR/pool -bcc $POOL > $DIR/zdb.out 2>&1
	typeset found=$(sed -n 's/.*(leaked \(-*[0-9]*\)).*/\1/p' $DIR/zdb.out)
	if [[ $found != $leaked ]] || \
	    grep -qiE "claim error|assert|panic|mismatch" $DIR/zdb.out; then
		cat $DIR/zdb.out
		log_fail "zdb finds '$found' leaked, the pool counts $leaked"
	fi

	# What zdb shows before the repair.
	entry=$(zdb_entry lost $POOL/a $key)
	[[ $entry == missing ]] || \
	    log_fail "zdb: a's entry $key is '$entry', expected missing"

	import pool
	log_must zpool destroy $POOL
	log_must rm -f $DIR/pool/vdev $DIR/twin/vdev $DIR/lost/vdev
}

log_onexit cleanup

log_assert "A lost deadlist bpobj leaves the pool usable and its figures right"

run_case enabled
run_case disabled

log_pass "A lost deadlist bpobj leaves the pool usable and its figures right"
