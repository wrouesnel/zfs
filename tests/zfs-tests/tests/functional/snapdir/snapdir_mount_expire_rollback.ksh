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

. $STF_SUITE/tests/functional/snapdir/snapdir.kshlib
. $STF_SUITE/tests/functional/snapdir/snapdir.cfg

#
# DESCRIPTION:
# The snapshot expiry task must not read the objset of a filesystem that
# is suspended for an online rollback, and must still see data access in
# busy snapshots.
#
# Each automounted snapshot's expiry task walks every ZFS superblock to
# find the snapshot's data access time.  'zfs rollback' of a mounted
# filesystem frees the filesystem's objset while it is suspended, and only
# installs the new one when it resumes.  A walk in between reads freed
# memory.  This read is only reported by a kernel with KASAN or KFENCE, so
# on other kernels this test exercises the path and checks that expiry
# still works around it.
#
# STRATEGY:
# 1. Set zfs_expire_snapshot to 1 s.
# 2. Automount $NSNAPS snapshots and keep them busy, so that their expiry
#    tasks walk the superblocks every second.  Keep the first one busy
#    only through data access from inside it (no lookups that cross the
#    snapshot directory), so that only the superblock walk keeps it.
# 3. Roll back a second, mounted filesystem with a writer in it, in a loop.
# 4. Verify that every rollback succeeded, that the kernel reported no
#    use-after-free or other memory error, and that the first snapshot
#    stayed mounted.
# 5. Stop the access, and verify that every snapshot expires.
#

verify_runnable "both"

log_assert "Snapshot expiry does not read a filesystem's objset while" \
	"a rollback has it suspended."

if ! is_linux ; then
	log_unsupported "EXPIRE_SNAPSHOT tunable only available on Linux"
fi

typeset NSNAPS=16
typeset DURATION=30
typeset MARKER="ZTS snapdir_mount_expire_rollback $$"
typeset PAT='BUG: KASAN|BUG: KFENCE|use-after-free|general protection fault|BUG: unable to handle'
typeset busy_pid="" data_pid="" write_pid=""

save_tunable EXPIRE_SNAPSHOT

function stop_loops
{
	[[ -n "$busy_pid$data_pid$write_pid" ]] || return 0
	kill $busy_pid $data_pid $write_pid 2>/dev/null
	wait $busy_pid $data_pid $write_pid 2>/dev/null
	busy_pid="" data_pid="" write_pid=""
	# Let the loops' last commands (with their cwd in s1) exit.
	sleep 1
}

function cleanup
{
	stop_loops
	destroy_pool $TESTPOOL
	restore_tunable EXPIRE_SNAPSHOT
}

log_onexit cleanup

# Kernel messages since the start of this test.
function kmsg_since_marker
{
	dmesg | awk -v m="$MARKER" 'f { print } index($0, m) { f = 1 }'
}

log_must set_tunable64 EXPIRE_SNAPSHOT 1

create_pool $TESTPOOL $DISKS
log_must zfs create -o snapdir=visible -o mountpoint=$TESTDIR/fs \
	$TESTPOOL/$TESTFS
log_must zfs create -o mountpoint=$TESTDIR/rb $TESTPOOL/rb

typeset snapdir=$TESTDIR/fs/$SNAPROOT
for i in $(seq 1 $NSNAPS) ; do
	log_must eval "echo $i > $TESTDIR/fs/file"
	log_must zfs snapshot $TESTPOOL/$TESTFS@s$i
done
log_must dd if=/dev/urandom of=$TESTDIR/rb/base bs=1M count=4
log_must zfs snapshot $TESTPOOL/rb@r

for i in $(seq 1 $NSNAPS) ; do
	log_must test "$(cat $snapdir/s$i/file)" == "$i"
	log_must test "$(get_mount_paths $TESTPOOL/$TESTFS@s$i)" == \
	    "$snapdir/s$i"
done

echo "$MARKER" > /dev/kmsg

# s1 is kept busy only by data access from inside it.
(cd $snapdir/s1 && while true ; do cat file >/dev/null ; sleep 0.2 ; done) &
data_pid=$!
# The others are kept busy by lookups through the snapshot directory.
(while true ; do
	for i in $(seq 2 $NSNAPS) ; do
		cat $snapdir/s$i/file >/dev/null
	done
	sleep 0.2
done) &
busy_pid=$!
# The writer keeps its file open and reopens it through /dev/fd, so that
# it does no lookups in the filesystem being rolled back.
(exec 3<>$TESTDIR/rb/base
while true ; do
	dd if=/dev/zero of=/dev/fd/3 bs=128k count=16 conv=notrunc \
	    2>/dev/null
done) &
write_pid=$!

typeset -i rb=0 rbfail=0
typeset -i start=$SECONDS
while (( SECONDS - start < DURATION )) ; do
	if zfs rollback $TESTPOOL/rb@r ; then
		rb=$((rb + 1))
	else
		rbfail=$((rbfail + 1))
	fi
	# Stop at the first report.
	kmsg_since_marker | grep -qE "$PAT" && break
done
log_note "$rb rollbacks, $rbfail failed, in $((SECONDS - start)) s"

typeset report=$(kmsg_since_marker | grep -E "$PAT")
if [[ -n "$report" ]] ; then
	kmsg_since_marker | head -n 60
	log_fail "kernel reported a memory error during rollback:" \
	    "$(echo "$report" | head -n 1)"
fi
log_must test $rbfail -eq 0
log_must test $rb -gt 0

# s1 was in use all along, and only the superblock walk can see that, so it
# must not have expired.  (The others may expire between two lookups on a
# slow system; the next lookup mounts them again.)
log_must test "$(get_mount_paths $TESTPOOL/$TESTFS@s1)" == "$snapdir/s1"

# Once idle, every snapshot expires.
stop_loops
log_note "sleeping until snapshot expiry time has passed"
sleep 4
for i in $(seq 1 $NSNAPS) ; do
	log_must test -z "$(get_mount_paths $TESTPOOL/$TESTFS@s$i)"
done

log_pass "Snapshot expiry does not read a filesystem's objset while" \
	"a rollback has it suspended."
