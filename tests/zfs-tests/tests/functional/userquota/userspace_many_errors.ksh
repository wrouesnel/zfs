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
# If many blocks of an accounting object can't be read, each sync only tries a
# few of them.  Users whose entries are in good blocks must still get the right
# usage after a few syncs, also while other changes keep coming in.
#
# STRATEGY:
# 1. Create files of 3000 users, so that the user used object is a fat ZAP
#    with more than 20 leaves.
# 2. Export and import the pool, and make every other leaf unreadable.
# 3. Remove all files, and sync 12 times, each time with files of new users.
#    No sync may try to read many bad blocks.
# 4. Users whose usage can be read must have none.
# 5. Clear the errors, write and sync once.  No user may have any usage left,
#    also after export and import.
#

verify_runnable "global"

TESTPOOL2=testpool_usme
VDEV=$TEST_BASE_DIR/vdev_usme
OUT=$TEST_BASE_DIR/out_usme
FS=$TESTPOOL2/fs
NIDS=3000

function cleanup
{
	zinject -c all >/dev/null 2>&1
	destroy_pool $TESTPOOL2
	rm -f $VDEV $OUT
}

function reimport
{
	log_must zpool export $TESTPOOL2
	log_must zpool import -d $TEST_BASE_DIR $TESTPOOL2
}

# create_files DIR FIRST LAST: one small file for each of these users
function create_files
{
	log_must python3 -c "
import os
for uid in range($2, $3 + 1):
    path = '$1/f%d' % uid
    open(path, 'w').close()
    os.chown(path, uid, 0)"
}

# How many reads the zinject handlers have failed so far
function injected
{
	zinject | awk -v p=$TESTPOOL2 '$2 == p { n += $NF } END { print n + 0 }'
}

log_onexit cleanup

log_assert "Usage is updated while many accounting blocks can't be read"

log_must truncate -s $MINVDEVSIZE $VDEV
log_must zpool create -O compression=off -O atime=off $TESTPOOL2 $VDEV
log_must zfs create $FS
mntpnt=$(get_prop mountpoint $FS)
objset=$(printf "%x" $(get_prop objsetid $FS))
log_must mkdir $mntpnt/ids $mntpnt/new
create_files $mntpnt/ids 10001 $((10000 + NIDS))
sync_pool $TESTPOOL2

stats=$(zdb -ddddd $FS -- -1 2>&1)
[[ "$stats" == *"zt_numblks: 0"* ]] ||
    log_fail "not a fat ZAP with an embedded pointer table: $stats"
nblocks=$(echo "$stats" | awk '/Total blocks:/ { print $NF; exit }')
log_note "the user used object has $nblocks blocks"
log_must test $nblocks -gt 21

reimport
for ((i = 1; i < nblocks; i += 2)); do
	log_must zinject -b $objset:ffffffffffffffff:0:$(printf "%x" $i) \
	    -e io $TESTPOOL2
done

log_must rm -r $mntpnt/ids
typeset -i before=0 after=0 i
for ((i = 0; i < 12; i++)); do
	create_files $mntpnt/new $((20000 + 20 * i)) $((20019 + 20 * i))
	sync_pool $TESTPOOL2
	after=$(injected)
	log_note "sync $i: $((after - before)) failed reads"
	# A sync may be split into several txgs, each with up to 10 bad blocks.
	log_must test $((after - before)) -le 400
	before=$after
done
log_must test $after -gt 0

typeset -i good=0 unreadable=0 wrong=0
for ((i = 1; i <= NIDS; i += 300)); do
	props=
	for ((j = i; j < i + 300; j += 3)); do
		props="$props,userobjused@$((10000 + j))"
	done
	zfs get -Hpo value ${props#,} $FS >$OUT 2>/dev/null
	((good += $(grep -cx 0 $OUT)))
	((unreadable += $(grep -cx -- - $OUT)))
	((wrong += $(grep -cvx -e 0 -e - $OUT)))
done
log_note "users: $good right, $wrong wrong, $unreadable can't be read"
log_must test $good -gt 0
log_must test $unreadable -gt 0
log_must test $wrong -eq 0

log_must zinject -c all
log_must dd if=/dev/urandom of=$mntpnt/touch bs=4k count=1 status=none
sync_pool $TESTPOOL2
reimport
log_must eval "zfs userspace -Hpn -o name,used,objused $FS >$OUT"
bad=$(awk -v last=$((10000 + NIDS)) '$1 > 10000 && $1 <= last &&
    ($2 != 0 || $3 != 0)' $OUT)
[[ -z "$bad" ]] || log_fail "users without files have usage: $bad"
log_must test $(awk '$1 >= 20000 && $3 == 1' $OUT | wc -l) -eq 240

log_pass "Usage is updated while many accounting blocks can't be read"
