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

#
# DESCRIPTION:
#	'zpool iostat -v' in interval mode prints sane numbers in the
#	interval where the vdev tree changes.  The counters of a vdev with
#	children are the sums of its children's, so they go down when a
#	child leaves, and a vdev can change position in the tree.  Neither
#	may show up as a huge (wrapped) number of operations, bandwidth or
#	latency.
#
# STRATEGY:
#	1. Create a pool of two mirrors, write some data and read it
#	   back from disk.
#	2. Run 'zpool iostat -Hpyvl' in interval mode in the background.
#	3. Replace a mirror side, detach a side of the other mirror,
#	   then attach a new device to the remaining one.
#	4. Verify that no number in the output is implausibly large, and
#	   that the new devices are listed.
#

verify_runnable "global"

typeset pool=iostatpool
typeset dir=$TEST_BASE_DIR/iostat_vdev_change
typeset out=$TEST_BASE_DIR/iostat_vdev_change.out
typeset pid=""

function cleanup
{
	[[ -n $pid ]] && kill -KILL $pid 2>/dev/null
	poolexists $pool && destroy_pool $pool
	rm -f $dir/* $out
	[[ -d $dir ]] && rmdir $dir
}

log_assert "'zpool iostat -v' stays sane when the vdev tree changes"
log_onexit cleanup

log_must mkdir -p $dir
for f in a b c d e f; do
	log_must truncate -s $MINVDEVSIZE $dir/$f
done
log_must zpool create -f $pool mirror $dir/a $dir/b mirror $dir/c $dir/d
log_must dd if=/dev/urandom of=/$pool/file bs=1M count=32
log_must zpool sync $pool
#
# Read the data back from disk a few times, so that every device has
# counted reads.  The device that leaves takes its reads out of its
# mirror's and the pool's counters, and the resilver writes to the new
# device don't make up for them.
#
for i in 1 2 3; do
	log_must zpool export $pool
	log_must zpool import -d $dir $pool
	log_must eval "cat /$pool/file > /dev/null"
done

#
# A one-second interval, so that a wrapped counter, scaled to a rate per
# second, still fits in the 64-bit number that is printed.
#
zpool iostat -Hpyvl $pool 1 > $out 2>&1 &
pid=$!
log_must sleep 2

log_must zpool replace $pool $dir/b $dir/e
log_must zpool wait -t replace $pool
log_must sleep 2
log_must zpool detach $pool $dir/d
log_must sleep 2
log_must zpool attach -w $pool $dir/c $dir/f
log_must sleep 2

log_must kill -TERM $pid
wait $pid
pid=""

log_note "zpool iostat output:"
cat $out

#
# The pool is a few hundred megabytes on files, so even 2^50 operations,
# bytes per second or nanoseconds is far out of range.  A counter that
# went backwards and wrapped around is near 2^64.
#
typeset bad=$(awk '{ for (i = 2; i <= NF; i++)
    if ($i ~ /^[0-9]+$/ && $i + 0 >= 2 ^ 50) { print; break } }' $out)
[[ -z "$bad" ]] || log_fail "implausible values in 'zpool iostat':\n$bad"

for f in e f; do
	grep -q "^$dir/$f[[:space:]]" $out ||
	    log_fail "$dir/$f is not listed in 'zpool iostat -v'"
done
grep -q "^$dir/b[[:space:]]" $out ||
    log_fail "$dir/b is not listed before the replace"

log_pass "'zpool iostat -v' stays sane when the vdev tree changes"
