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
# Copyright (c) 2026 by Will Rouesnel. All rights reserved.
#

. $STF_SUITE/include/libtest.shlib

#
# DESCRIPTION:
# 'zfs diff' doesn't report a rename for a file with several links in one
# directory whose names are the same in both snapshots, whichever link was
# made last and in whatever order.
#
# STRATEGY:
# 1. In a small directory (a microzap) and a large one (a fat ZAP), create
#    files with two links each, and take a snapshot.
# 2. Rename one link of each file away and back, and take another snapshot.
# 3. Check that 'zfs diff' reports each file as modified, and no renames.
#

verify_runnable "both"

typeset ds=$TESTPOOL/$TESTFS/hardlinks
typeset out=$TEST_BASE_DIR/zfs_diff_hardlinks.txt

function cleanup
{
	datasetexists $ds && destroy_dataset $ds -r
	rm -f $out
}

log_assert "'zfs diff' doesn't invent renames of hard links"
log_onexit cleanup

log_must zfs create $ds
typeset mnt=$(get_prop mountpoint $ds)
typeset d i
for d in small large; do
	log_must mkdir $mnt/$d
	[[ $d == large ]] && log_must eval "touch $mnt/$d/pad{1..4000}"
	for i in {1..20}; do
		log_must touch $mnt/$d/a$i
		log_must ln $mnt/$d/a$i $mnt/$d/b$i
	done
done
log_must zfs snapshot $ds@1

for d in small large; do
	for i in {1..20}; do
		log_must mv $mnt/$d/a$i $mnt/$d/tmp
		log_must mv $mnt/$d/tmp $mnt/$d/a$i
	done
done
log_must zfs snapshot $ds@2

log_must eval "zfs diff -H $ds@1 $ds@2 >$out"
log_must cat $out
log_mustnot grep "^R" $out
typeset -i n=$(grep -cE "^M	$mnt/(small|large)/[ab][0-9]+$" $out)
((n == 40)) || log_fail "$n files reported as modified, expected 40"

log_pass "'zfs diff' doesn't invent renames of hard links"
