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
# 'zfs diff SNAP' of a live filesystem diffs against a temporary snapshot,
# which it holds until it is done.  Its output must not end before that
# snapshot is released, or a reader that acts on end-of-file (a process
# substitution, a pipeline whose other side is not waited for) can find
# the filesystem still held and fail to destroy it.
#
# STRATEGY:
# 1. Create a pool on a file vdev and a filesystem with a change after
#    its snapshot.
# 2. Delay every I/O to the vdev and keep every transaction group dirty,
#    so a slow sync is always running and the transaction group that
#    releases and destroys the temporary snapshot starts seconds later.
# 3. Read 'zfs diff' output to end-of-file through a pipe, and at
#    end-of-file, before the shell has waited for 'zfs diff', record
#    any temporary snapshot that is still there.
# 4. Verify the output and that no temporary snapshot was left.
# 5. Let a program call zfs_show_diffs() with a pipe that only libzfs
#    closes.  Verify that the pipe ends, also when the diff fails.
# 6. Destroy the filesystem at once.
#

verify_runnable "global"

typeset pool=$TESTPOOL1
typeset vdev=$TEST_BASE_DIR/zfs_diff_tmpsnap_release.vdev
typeset out=$TEST_BASE_DIR/zfs_diff_tmpsnap_release.out
typeset left=$TEST_BASE_DIR/zfs_diff_tmpsnap_release.left
typeset busypid=""

function tmpsnaps
{
	zfs list -H -o name -t snapshot -r $pool 2>/dev/null | grep '@zfs-diff-'
}

function cleanup
{
	[[ -n "$busypid" ]] && kill $busypid 2>/dev/null && wait $busypid
	zinject -c all >/dev/null 2>&1
	# A 'zfs diff' that ended its output early may still be finishing.
	typeset -i i=0
	while [[ -n "$(tmpsnaps)" ]] && ((i++ < 60)); do
		sleep 1
	done
	poolexists $pool && destroy_pool $pool
	rm -f $vdev $out $left
}

log_assert "'zfs diff' releases its temporary snapshot before its" \
    "output ends"
log_onexit cleanup

log_must truncate -s $MINVDEVSIZE $vdev
log_must zpool create -f $pool $vdev
log_must zfs create $pool/fs
typeset mntpnt=$(get_prop mountpoint $pool/fs)
log_must zfs snapshot $pool/fs@snap
log_must touch $mntpnt/file
sync_pool $pool

log_must zfs create $pool/busy
typeset busy=$(get_prop mountpoint $pool/busy)
log_must zinject -d $vdev -D 100:1 $pool
while true; do
	touch $busy/file
	sleep 0.1
done &
busypid=$!

for i in 1 2 3; do
	# The reader runs as soon as the pipe reaches end-of-file; the
	# shell only waits for 'zfs diff' when the whole pipeline ends.
	zfs diff -H $pool/fs@snap | {
		cat > $out
		zfs list -H -o name -t snapshot -r $pool > $left 2>&1
		echo "zfs list: $?" >> $left
	}
	log_must grep -q "^zfs list: 0\$" $left
	if grep -q '@zfs-diff-' $left; then
		log_note "$(cat $left)"
		log_fail "'zfs diff' output ended before it released its" \
		    "temporary snapshot"
	fi
	log_must grep -q "^+	$mntpnt/file\$" $out
done

log_must eval "zfs_diff_pipe $pool/fs@snap > $out"
log_must grep -q "^+	$mntpnt/file\$" $out
zfs_diff_pipe $pool/fs@snap $pool/fs@nosuch
typeset -i ret=$?
((ret == 1)) || log_fail "zfs_diff_pipe exited $ret for a missing snapshot"

kill $busypid && wait $busypid
busypid=""
log_must zinject -c all
log_must zfs destroy -r $pool/fs

log_pass "'zfs diff' releases its temporary snapshot before its" \
    "output ends"
