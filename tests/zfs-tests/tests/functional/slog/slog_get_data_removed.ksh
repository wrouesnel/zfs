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
# Copyright (c) 2026 by the OpenZFS project.  All rights reserved.
#

. $STF_SUITE/tests/functional/slog/slog.kshlib
. $STF_SUITE/include/kstat.shlib

#
# DESCRIPTION:
#	A commit that meets the pending write of a removed file skips the
#	write; it doesn't wait for a txg to sync.
#
#	Renaming a file moves its pending writes to the log's sync list, so
#	that the data is logged before the rename.  When the file is then
#	replaced by another rename, the replaced file's inode is evicted, and
#	until its object is freed, zfs_zget() can't take a reference to it.
#	zfs_get_data() must report that write as gone (ENOENT), as it does
#	once the object is freed.  Reporting it as an error (EIO) makes
#	zil_lwb_commit() wait for the write's txg to sync, so a commit on any
#	file in the dataset can wait for a full txg.
#
# STRATEGY:
#	1. Create a file system and its ZIL header, and make txgs sync only
#	   when something waits for one (a long txg timeout)
#	2. For RUN_SECS seconds, run REPLACERS loops that each write a
#	   temporary file and rename it over their file (no fsync), and a loop
#	   that writes and fsyncs another file
#	3. No txg may sync during the run: each fallback to a txg sync syncs
#	   one
#	4. The loops did work, and each file has its last content, before
#	   and after an export and import
#	5. With the pool frozen, replace each file again and fsync the other
#	   file; after an export and import (log replay) each file has its
#	   new content
#

verify_runnable "global"

typeset -i RUN_SECS=10
typeset -i REPLACERS=4
# Allows a txg sync that something unrelated to the commits might start.
typeset -i MAX_SYNCED=1
typeset -i MIN_REPLACES=200
typeset -i MIN_FSYNCS=50

typeset dir=/$TESTPOOL/$TESTFS
# The expected contents live outside the pool, whose last writes the log
# replay below may drop.
typeset want=$TEST_BASE_DIR/want

function cleanup_fs
{
	rm -f $want.* $TEST_BASE_DIR/sync.last
	restore_tunable TXG_TIMEOUT
	cleanup
}

function open_txg
{
	kstat_pool $TESTPOOL txgs | awk '$3 == "O" { t = $1 } END { print t }'
}

# Replace $dir/r.N by renaming $dir/r.N.tmp over it until $2 (SECONDS);
# write the number of replacements to $dir/count.N.
function replace_loop # N end
{
	typeset -i n=$1 end=$2 i=0
	while ((SECONDS < end)); do
		print -n "$n.$i" > $dir/r.$n.tmp || return 1
		mv -f $dir/r.$n.tmp $dir/r.$n || return 1
		((i++))
	done
	print $i > $dir/count.$n
}

# fsync $dir/sync until $1 (SECONDS); write the number of fsyncs to
# $dir/count.sync.
function fsync_loop # end
{
	typeset -i end=$1 i=0
	while ((SECONDS < end)); do
		dd if=/dev/urandom of=$dir/sync bs=512 count=1 \
		    conv=notrunc,fsync 2>/dev/null || return 1
		((i++))
	done
	print $i > $dir/count.sync
}

function check_contents
{
	typeset -i n
	for ((n = 0; n < REPLACERS; n++)); do
		typeset exp=$(<$want.$n)
		typeset got=$(<$dir/r.$n)
		[[ "$got" == "$exp" ]] || \
		    log_fail "r.$n has '$got', expected '$exp'"
		[[ -e $dir/r.$n.tmp ]] && log_fail "r.$n.tmp is left over"
	done
	log_must cmp $dir/sync $TEST_BASE_DIR/sync.last
}

log_assert "A commit skips the pending write of a removed file without" \
    "waiting for a txg sync."
log_onexit cleanup_fs
log_must setup
log_must save_tunable TXG_TIMEOUT

log_must zpool create $TESTPOOL $VDEV
log_must zfs create $TESTPOOL/$TESTFS

#
# 1. Create the ZIL header now, so that the commits below don't sync a txg,
#    and sync the rest.  Then only a wait for a txg syncs one.
#
log_must dd if=/dev/zero of=$dir/sync oflag=sync bs=512 count=1
log_must sync_pool $TESTPOOL
log_must set_tunable32 TXG_TIMEOUT 3600
log_must sync_pool $TESTPOOL

#
# 2. Replace files and fsync another one concurrently.
#
typeset -i before=$(open_txg)
typeset -i end=$((SECONDS + RUN_SECS))
typeset pids=""
typeset -i n
for ((n = 0; n < REPLACERS; n++)); do
	replace_loop $n $end &
	pids="$pids $!"
done
fsync_loop $end &
pids="$pids $!"
typeset -i rc=0
for pid in $pids; do
	wait $pid || rc=1
done
typeset -i after=$(open_txg)
log_must [ $rc -eq 0 ]

#
# 3. No txg synced: no commit waited for one.
#
typeset -i synced=$((after - before))
log_note "txgs synced in ${RUN_SECS}s of replaces and fsyncs: $synced" \
    "(open txg $before -> $after)"
((synced <= MAX_SYNCED)) || \
    log_fail "$synced txgs synced: commits waited for txg syncs"

#
# 4. The loops ran, and every file has its last content, also after an
#    export and import.
#
typeset -i replaces=0
for ((n = 0; n < REPLACERS; n++)); do
	typeset -i c=$(<$dir/count.$n)
	log_note "replacer $n: $c replaces"
	((replaces += c))
	print -n "$n.$((c - 1))" > $want.$n
done
typeset -i fsyncs=$(<$dir/count.sync)
log_note "$replaces replaces, $fsyncs fsyncs"
((replaces >= MIN_REPLACES)) || log_fail "only $replaces replaces"
((fsyncs >= MIN_FSYNCS)) || log_fail "only $fsyncs fsyncs"
log_must cp $dir/sync $TEST_BASE_DIR/sync.last
check_contents
log_must zpool export $TESTPOOL
log_must zpool import -d $VDIR $TESTPOOL
check_contents

#
# 5. Log replay: replace each file once more with the pool frozen, then
#    fsync the other file, which commits the renames and the new files'
#    writes.  Replay must give each file its new content.
#
log_must restore_tunable TXG_TIMEOUT
log_must sync_pool $TESTPOOL
log_must zpool freeze $TESTPOOL
for ((n = 0; n < REPLACERS; n++)); do
	log_must eval "print -n 'final.$n.a' > $dir/r.$n.tmp"
	log_must mv -f $dir/r.$n.tmp $dir/r.$n
	log_must eval "print -n 'final.$n' > $dir/r.$n.tmp"
	log_must mv -f $dir/r.$n.tmp $dir/r.$n
	print -n "final.$n" > $want.$n
done
log_must dd if=/dev/urandom of=$dir/sync bs=512 count=1 conv=notrunc,fsync
log_must cp $dir/sync $TEST_BASE_DIR/sync.last
log_must zpool export $TESTPOOL
log_must zpool import -d $VDIR $TESTPOOL
check_contents

log_pass "A commit skips the pending write of a removed file without" \
    "waiting for a txg sync."
