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

. $STF_SUITE/include/libtest.shlib
. $STF_SUITE/tests/functional/userquota/userquota_common.kshlib

#
# DESCRIPTION:
# A failed read of a user, group or project used object (the accounting
# ZAPs) while the space deltas of a txg are applied in syncing context
# must not panic.  The pool stays usable, the error is reported, and the
# deltas are applied once the object can be read again.
#
# STRATEGY:
# 1. Create a filesystem with files owned by many distinct users, groups
#    and projects, so that each accounting ZAP is stored in a real block
#    (a ZAP with a few entries is an embedded block pointer, whose read
#    can't fail).  Do it twice: first with micro ZAPs, then with enough
#    IDs to turn them into fat ZAPs.
# 2. For each accounting object:
#    a. Export and import the pool, so the object isn't cached.
#    b. Inject read errors into its block 0.
#    c. Create a file owned by a new user, group and project, and sync.
#       The sync must complete.
#    d. Check that the pool is ONLINE, 'zpool status -v' reports a
#       permanent error in the object, and an ereport names it.
#    e. Write and sync again with the errors still injected.
#    f. Clear the injection, write and sync once more, and check that the
#       new file is accounted to its user, group and project alike.
#    g. Export and import the pool and check the accounting again.
# 3. Make the header block of the user object unreadable and change the owner
#    of all files, so that hundreds of deltas are deferred.  A small write
#    after that must not try to read the block again for each of them.  Once
#    the object can be read, the accounting must be right.
# 4. In a new filesystem, make the last leaf of each fat ZAP unreadable.  It
#    was made by the last split, so the leaf it was split from is its
#    sibling.  Remove all files, which empties that sibling, so that shrinking
#    the ZAP reads the bad leaf.  Meanwhile, the IDs in all other leaves must
#    be updated.  Once the leaf can be read, no ID may be left with any usage,
#    also after export and import.
# 5. Inject errors once more, create a file with new IDs, and unmount the
#    filesystem while the delta is still deferred.  The unmount must
#    complete; the deferred delta is dropped, and the pool exports and
#    imports cleanly.
#

verify_runnable "global"

TESTPOOL2=testpool_uqrd
VDEV=$TEST_BASE_DIR/vdev_uqrd
FS=$TESTPOOL2/fs
FS2=$TESTPOOL2/fs2
NIDS=400
OUT=$TEST_BASE_DIR/out_uqrd
SYNC_PID=

function cleanup
{
	log_must restore_tunable ZAP_MICRO_MAX_SIZE
	if [[ -n "$SYNC_PID" ]] && kill -0 $SYNC_PID 2>/dev/null; then
		# The pool is wedged, don't hang the cleanup as well.
		log_note "zpool sync is still running, pool left as is"
		return
	fi
	zinject -c all >/dev/null 2>&1
	destroy_pool $TESTPOOL2
	rm -f $VDEV $OUT
}

#
# Sync the pool, and fail rather than hang if the sync doesn't complete
# (the accounting update panicked the sync thread).
#
function sync_or_fail
{
	zpool sync $TESTPOOL2 >/dev/null 2>&1 &
	SYNC_PID=$!
	typeset -i i=0
	while ((i < 60)) && kill -0 $SYNC_PID 2>/dev/null; do
		sleep 1
		((i += 1))
	done
	if kill -0 $SYNC_PID 2>/dev/null; then
		log_fail "zpool sync hung applying the accounting deltas ($1)"
	fi
	log_must wait $SYNC_PID
	SYNC_PID=
}

function reimport
{
	log_must zpool export $TESTPOOL2
	log_must zpool import -d $TEST_BASE_DIR $TESTPOOL2
}

# make_file NAME UID GID PROJID: a 256k file owned by the given IDs
function make_file
{
	typeset f=$mntpnt/$1
	log_must dd if=/dev/urandom of=$f bs=128k count=2 status=none
	log_must chown $2:$3 $f
	if $do_project; then
		log_must zfs project -p $4 $f
	fi
}

# add_ids DIR FIRST LAST: one small file each for users/groups/projects
function add_ids
{
	typeset -i i
	for ((i = $2; i <= $3; i++)); do
		echo $i > $1/f$i
		chown $((10000 + i)):$((20000 + i)) $1/f$i ||
		    log_fail "chown $1/f$i"
		if $do_project; then
			zfs project -p $((100 + i)) $1/f$i ||
			    log_fail "zfs project $1/f$i"
		fi
	done
	sync_or_fail "adding IDs"
}

# check_zap OBJ KIND: the accounting object is a KIND ZAP in a real block
function check_zap
{
	typeset out=$(zdb -ddddd $FS -- $1 2>&1)
	if [[ $2 == micro ]]; then
		echo "$out" | grep -q "microzap:" ||
		    log_fail "object $1 is not a micro ZAP: $out"
	else
		echo "$out" | grep -q "Fat ZAP stats" ||
		    log_fail "object $1 is not a fat ZAP: $out"
	fi
	echo "$out" | grep -E " L0 " | head -1 | grep -q EMBEDDED &&
	    log_fail "object $1 block 0 is embedded: $out"
	return 0
}

# check_acct UID GID PROJID: the IDs own the same space and one object each
function check_acct
{
	typeset u=$(zfs get -Hpo value userused@$1 $FS)
	typeset g=$(zfs get -Hpo value groupused@$2 $FS)
	typeset uo=$(zfs get -Hpo value userobjused@$1 $FS)
	typeset go=$(zfs get -Hpo value groupobjused@$2 $FS)

	log_note "uid $1: $u bytes $uo objects, gid $2: $g bytes $go objects"
	[[ $uo == 1 && $go == 1 ]] ||
	    log_fail "uid $1/gid $2 objects: $uo/$go, expected 1/1"
	[[ $u -gt 0 && $u == $g ]] ||
	    log_fail "uid $1/gid $2 used: $u/$g, expected equal and > 0"
	if $do_project; then
		typeset p=$(zfs get -Hpo value projectused@$3 $FS)
		typeset po=$(zfs get -Hpo value projectobjused@$3 $FS)
		log_note "project $3: $p bytes $po objects"
		[[ $po == 1 && $p == $u ]] ||
		    log_fail "project $3: $p bytes $po objects, expected $u/1"
	fi
}

# How many reads the zinject handlers have failed so far
function injected
{
	zinject | awk -v p=$TESTPOOL2 '$2 == p { n += $NF } END { print n + 0 }'
}

# last_leaf FS OBJ: the last block of a fat ZAP, as a hex number.  All blocks
# but the header are leaves while the pointer table fits in the header.
function last_leaf
{
	typeset out=$(zdb -ddddd $1 -- $2 2>&1)
	echo "$out" | grep -q "zt_numblks: 0" ||
	    log_fail "object $2 is not a fat ZAP with an embedded table: $out"
	printf "%x" $(echo "$out" | awk '/Total blocks:/ { print $NF - 1; exit }')
}

# check_unused FS TYPE FIRST LAST: none of these IDs has any usage, in
# 'zfs {user,group,project}space'
function check_unused
{
	typeset opts=-Hpn bad
	[[ $2 == project ]] && opts=-Hp

	log_must eval "zfs ${2}space $opts -o name,used,objused $1 >$OUT"
	bad=$(awk -v first=$3 -v last=$4 '$1 >= first && $1 <= last &&
	    ($2 != 0 || $3 != 0)' $OUT)
	[[ -z "$bad" ]] || log_fail "$2 IDs without files have usage: $bad"
}

log_assert "A read error on an accounting object while syncing does not panic"
log_onexit cleanup

do_project=false
if is_linux; then
	do_project=true
fi

# A micro ZAP for up to 511 entries (255 IDs)
log_must save_tunable ZAP_MICRO_MAX_SIZE
log_must set_tunable32 ZAP_MICRO_MAX_SIZE 32768

log_must rm -f $VDEV
log_must truncate -s $MINVDEVSIZE $VDEV
log_must zpool create -O compression=off -O atime=off $TESTPOOL2 $VDEV
log_must zfs create $FS
mntpnt=$(get_prop mountpoint $FS)
log_must mkdir $mntpnt/ids
objset=$(printf "%x" $(get_prop objsetid $FS))

typeset -i n=0
for kind in micro fat; do
	if [[ $kind == micro ]]; then
		add_ids $mntpnt/ids 1 200
	else
		# Two entries (bytes and objects) per ID: past the micro ZAP limit.
		add_ids $mntpnt/ids 201 $NIDS
	fi

	objs="-1 -2"
	$do_project && objs="$objs -3"
	for obj in $objs; do
		((n += 1))
		uid=$((30000 + n)) gid=$((40000 + n)) prj=$((5000 + n))
		check_zap $obj $kind
		case $obj in
		-1) zobj=ffffffffffffffff ;;
		-2) zobj=fffffffffffffffe ;;
		-3) zobj=fffffffffffffffd ;;
		esac
		log_note "$kind ZAP, object $obj"

		reimport
		log_must zpool events -c
		log_must zinject -b $objset:$zobj:0:0 -e io $TESTPOOL2
		make_file new$n $uid $gid $prj
		sync_or_fail "$kind ZAP $obj"

		log_must test "$(get_pool_prop health $TESTPOOL2)" == "ONLINE"
		log_must eval "zpool status -v $TESTPOOL2 | " \
		    "grep -q '$FS:<0x$zobj>'"
		log_must eval "zpool events -v $TESTPOOL2 | " \
		    "grep -q 'zio_object = 0x$zobj'"

		# Writes keep working while the object can't be read.
		make_file more$n $uid $gid $prj
		sync_or_fail "$kind ZAP $obj, second write"

		log_must zinject -c all
		log_must dd if=/dev/urandom of=$mntpnt/touch bs=4k count=1 \
		    status=none
		sync_or_fail "$kind ZAP $obj, after clearing"
		log_must rm $mntpnt/more$n
		sync_or_fail "$kind ZAP $obj, after removing"
		check_acct $uid $gid $prj
		reimport
		check_acct $uid $gid $prj
		# A scrub clears the error, so the next check can't pass on it.
		log_must zpool scrub -w $TESTPOOL2
		log_must zpool clear $TESTPOOL2
		log_mustnot eval "zpool status -v $TESTPOOL2 | " \
		    "grep -q '$FS:<0x$zobj>'"
	done
done

# Hundreds of deferred deltas: the block is not read again for each of them.
reimport
log_must zinject -b $objset:ffffffffffffffff:0:0 -e io $TESTPOOL2
log_must chown -R 9999 $mntpnt/ids
sync_or_fail "changing all owners"
typeset -i before=$(injected)
log_must test $before -gt 0
log_must dd if=/dev/urandom of=$mntpnt/touch bs=4k count=1 status=none
sync_or_fail "small write with many deferred deltas"
typeset -i after=$(injected)
log_note "failed reads: $before changing the owners," \
    "$((after - before)) for a small write"
log_must test $before -lt 200
log_must test $((after - before)) -lt 200
log_must zinject -c all
log_must dd if=/dev/urandom of=$mntpnt/touch bs=4k count=1 status=none
sync_or_fail "many deferred deltas, after clearing"
reimport
# The directory itself, and one file for each ID
log_must test "$(zfs get -Hpo value userobjused@9999 $FS)" == $((NIDS + 1))
check_unused $FS user 10001 $((10000 + NIDS))

# A leaf that can't be read while its sibling is emptied
log_must zfs create $FS2
mntpnt2=$(get_prop mountpoint $FS2)
log_must mkdir $mntpnt2/ids
objset2=$(printf "%x" $(get_prop objsetid $FS2))
add_ids $mntpnt2/ids 1 $NIDS
leaves="ffffffffffffffff:0:$(last_leaf $FS2 -1)"
leaves="$leaves fffffffffffffffe:0:$(last_leaf $FS2 -2)"
$do_project && leaves="$leaves fffffffffffffffd:0:$(last_leaf $FS2 -3)"
reimport
for leaf in $leaves; do
	log_must zinject -b $objset2:$leaf -e io $TESTPOOL2
done
log_must rm -r $mntpnt2/ids
sync_or_fail "unreadable leaf"
log_must test $(injected) -gt 0
log_must test $(injected) -lt 200

# The leaf that can't be read holds a fraction of the IDs.  The usage of the
# others is updated while it is unreadable.
typeset -i done_ids=0
props=
for ((i = 1; i <= NIDS; i += 10)); do
	props="$props,userused@$((10000 + i))"
done
done_ids=$(zfs get -Hpo value ${props#,} $FS2 2>/dev/null | grep -cx 0)
log_note "$done_ids of $((NIDS / 10)) sampled users have no usage left"
log_must test $done_ids -gt $((NIDS / 20))

log_must zinject -c all
log_must dd if=/dev/urandom of=$mntpnt2/touch bs=4k count=1 status=none
sync_or_fail "unreadable leaf, after clearing"
reimport
check_unused $FS2 user 10001 $((10000 + NIDS))
check_unused $FS2 group 20001 $((20000 + NIDS))
$do_project && check_unused $FS2 project 101 $((100 + NIDS))

# Unmount while a delta is still deferred: it is dropped.
((n += 1))
uid=$((30000 + n)) gid=$((40000 + n)) prj=$((5000 + n))
reimport
log_must zinject -b $objset:ffffffffffffffff:0:0 -e io $TESTPOOL2
make_file new$n $uid $gid $prj
sync_or_fail "deferred at unmount"
# The objset is evicted at unmount, which drops the deferred delta.  (An
# active zinject handler holds the pool, so it can't be exported yet.)
log_must zfs unmount $FS
log_must zinject -c all
reimport
log_must test "$(get_pool_prop health $TESTPOOL2)" == "ONLINE"
log_must test "$(zfs get -Hpo value userobjused@$uid $FS)" == "0"
log_must test "$(zfs get -Hpo value groupobjused@$gid $FS)" == "1"

log_pass "A read error on an accounting object while syncing does not panic"
