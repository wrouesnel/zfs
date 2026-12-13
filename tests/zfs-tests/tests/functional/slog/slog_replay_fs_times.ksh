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

. $STF_SUITE/tests/functional/slog/slog.kshlib

#
# DESCRIPTION:
#	Verify that replaying the creation of a file, a directory and a
#	symbolic link restores the modification and change times that the
#	directory holding it had before the crash, as well as those of the
#	new object.
#
# STRATEGY:
#	1. Create a pool with a slog and three directories, and freeze the
#	   pool.
#	2. A second apart, create a file, a directory and a symbolic link,
#	   one in each directory, and note the mtime and ctime of the three
#	   directories and the three new objects.
#	3. Wait two seconds, then export the pool and import it, which
#	   replays the log.
#	4. Every time noted in step 2 must be unchanged.
#

verify_runnable "global"

log_assert "Replay of creates restores the times of the directory and object."
log_onexit cleanup
log_must setup

typeset fs=/$TESTPOOL/$TESTFS

log_must zpool create $TESTPOOL $VDEV log mirror $LDEV
log_must zfs create $TESTPOOL/$TESTFS
log_must mkdir $fs/d_file $fs/d_dir $fs/d_link

# Make sure the dataset has a ZIL header before freezing.
log_must dd if=/dev/zero of=$fs/sync conv=fdatasync,fsync bs=1 count=1
sync_pool $TESTPOOL
log_must zpool freeze $TESTPOOL

# A second apart, so that a time taken at replay can't match.
log_must sleep 1
log_must eval ": > $fs/d_file/file"
log_must sleep 1
log_must mkdir $fs/d_dir/dir
log_must sleep 1
log_must ln -s target $fs/d_link/link

typeset objs="d_file d_file/file d_dir d_dir/dir d_link"
typeset -A before
typeset o
for o in $objs; do
	before[$o]="mtime $(stat_mtime $fs/$o) ctime $(stat_ctime $fs/$o)"
done
log_note "Before replay: $(for o in $objs; do echo "$o ${before[$o]};"; done)"

log_note "Transactions to replay:"
log_must zdb -iv $TESTPOOL/$TESTFS

log_must sleep 2
log_must zfs unmount $TESTPOOL/$TESTFS
log_must zpool export $TESTPOOL
log_must zpool import -f -d $VDIR $TESTPOOL

typeset after bad=""
for o in $objs; do
	after="mtime $(stat_mtime $fs/$o) ctime $(stat_ctime $fs/$o)"
	if [[ "$after" != "${before[$o]}" ]]; then
		bad="$bad $o: ${before[$o]} -> $after;"
	fi
done
log_must test -L $fs/d_link/link
[[ -z "$bad" ]] || log_fail "replay changed times:$bad"

log_pass "Replay of creates restores the times of the directory and object."
