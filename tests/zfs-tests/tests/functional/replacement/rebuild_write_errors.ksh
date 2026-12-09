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
. $STF_SUITE/tests/functional/replacement/replacement.cfg

#
# DESCRIPTION:
# When the writes of a rebuild to the new leaf fail, the new leaf must
# not be taken as complete: the rebuild must report the errors and keep
# the leaf's DTL, also across an export and import, so the old leaf
# can't be detached until a healing resilver has copied the data.
#
# It runs twice with every write to the new leaf failing:
# - 'zinject -F': only the first attempt fails, as with a transient
#   device error.  A repair write is never retried (its read succeeded),
#   and its failure was dropped as if a retry would follow.
# - plain 'zinject': the retry fails too.  Each metaslab used to lower
#   the DTL range of the failed repair writes by one txg until it
#   wrapped, which tripped assertions on debug builds.
#
# STRATEGY:
# With 'zinject -F' and with plain 'zinject':
# 1. Create a pool on one leaf and write data spread over several
#    metaslabs.
# 2. With scan progress suspended, attach a second leaf with
#    'zpool attach -s' and make every write to it fail.
# 3. Resume, wait for the rebuild, clear the injection.
# 4. Verify the rebuild reports errors and 'zpool detach' of the old
#    leaf is refused, before and after an export and import.
# 5. Run 'zpool resilver', then verify the old leaf can be detached, a
#    scrub of the new leaf alone finds no errors and the data matches.
#

verify_runnable "global"

DIR=$TEST_BASE_DIR/rebuild_write_errors

function cleanup
{
	zinject -c all >/dev/null 2>&1
	log_must set_tunable32 SCAN_SUSPEND_PROGRESS \
	    $ORIG_SCAN_SUSPEND_PROGRESS
	log_must set_tunable32 REBUILD_SCRUB_ENABLED \
	    $ORIG_REBUILD_SCRUB_ENABLED
	poolexists $TESTPOOL1 && destroy_pool $TESTPOOL1
	rm -rf $DIR
}

function rebuild_with_write_errors # -F|""
{
	typeset ff=$1

	log_note "zinject $ff"
	rm -rf $DIR
	log_must mkdir -p $DIR
	log_must truncate -s 1G $DIR/d0 $DIR/d1
	log_must zpool create -f -O compression=off $TESTPOOL1 $DIR/d0
	log_must zfs create -o recordsize=128k $TESTPOOL1/$TESTFS
	typeset mntpnt=$(get_prop mountpoint $TESTPOOL1/$TESTFS)
	log_must fill_fs $mntpnt 5 10 1048576 4 R
	sync_pool $TESTPOOL1
	typeset -i nms=$(zdb -m $TESTPOOL1 | \
	    awk '$1 == "metaslab" && $5 == "spacemap" && $6 != 0 {n++}
	    END {print n + 0}')
	log_note "metaslabs with data: $nms"
	(( nms >= 6 )) || log_fail "only $nms metaslabs hold data, need 6"
	typeset sum_before=$(cd $mntpnt && cat */* | xxh128digest)

	log_must set_tunable32 SCAN_SUSPEND_PROGRESS 1
	log_must zpool attach -s $TESTPOOL1 $DIR/d0 $DIR/d1
	log_must zinject -d $DIR/d1 -e io -T write $ff -f 100 $TESTPOOL1
	log_must set_tunable32 SCAN_SUSPEND_PROGRESS 0
	log_must zpool wait -t resilver $TESTPOOL1
	log_must zinject -c all
	log_must zpool clear $TESTPOOL1
	zpool status -v $TESTPOOL1

	typeset scan=$(zpool status $TESTPOOL1 | awk '$1 == "scan:"')
	log_note "$scan"
	[[ "$scan" == *"resilvered"* ]] || log_fail "no rebuild: $scan"
	[[ "$scan" == *" with 0 errors"* ]] && \
	    log_fail "rebuild reported no errors although its writes failed"

	# The new leaf still misses data: the old one must stay.
	log_mustnot zpool detach $TESTPOOL1 $DIR/d0
	log_must zpool export $TESTPOOL1
	log_must zpool import -d $DIR $TESTPOOL1
	log_mustnot zpool detach $TESTPOOL1 $DIR/d0

	# A healing resilver copies the data; then the old leaf can go.
	log_must zpool resilver $TESTPOOL1
	sync_pool $TESTPOOL1	# the resilver starts in the next txg
	log_must zpool wait -t resilver $TESTPOOL1
	log_must is_pool_resilvered $TESTPOOL1
	log_must zpool detach $TESTPOOL1 $DIR/d0

	log_must zpool scrub -w $TESTPOOL1
	log_must check_pool_status $TESTPOOL1 "scan" "with 0 errors"
	log_must check_pool_status $TESTPOOL1 "errors" "No known data errors"
	typeset sum_after=$(cd $mntpnt && cat */* | xxh128digest)
	[[ "$sum_before" == "$sum_after" ]] || log_fail "data changed"
	log_must verify_pool $TESTPOOL1
	log_must destroy_pool $TESTPOOL1
}

log_assert "A rebuild whose writes to the new leaf fail keeps its DTL"

ORIG_SCAN_SUSPEND_PROGRESS=$(get_tunable SCAN_SUSPEND_PROGRESS)
ORIG_REBUILD_SCRUB_ENABLED=$(get_tunable REBUILD_SCRUB_ENABLED)

log_onexit cleanup

# The scrub after the rebuild would hide what the rebuild left behind.
log_must set_tunable32 REBUILD_SCRUB_ENABLED 0

rebuild_with_write_errors -F
rebuild_with_write_errors ""

log_pass "A rebuild whose writes to the new leaf fail keeps its DTL"
