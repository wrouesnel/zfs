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

. $STF_SUITE/tests/functional/rsend/rsend.kshlib

#
# DESCRIPTION:
# zfs receive -C receives an incremental stream from a snapshot to a clone
# of its file system into an existing file system that holds that snapshot,
# with the clone's contents, for a single incremental (-i) and for a stream
# of intermediate snapshots (-I).
#
# STRATEGY:
# 1. Create a file system with a snapshot "a", and a clone of "a" with
#    different contents and snapshots "b" and "c".
# 2. Receive "a" into two new file systems.
# 3. Receive "zfs send -i fs@a clone@b" into the first with -C, and
#    "zfs send -I fs@a clone@c" into the second.
# 4. Check that the received snapshots match the clone's and that the file
#    systems are not clones.
#

verify_runnable "both"

typeset src=$POOL/cai_fs
typeset clone=$POOL/cai_clone
typeset dst1=$POOL2/cai_dst1
typeset dst2=$POOL2/cai_dst2

function cleanup
{
	datasetexists $clone && destroy_dataset $clone -r
	datasetexists $src && destroy_dataset $src -r
	datasetexists $dst1 && destroy_dataset $dst1 -r
	datasetexists $dst2 && destroy_dataset $dst2 -r
}

log_assert "zfs receive -C receives a clone stream into an existing" \
    "file system"
log_onexit cleanup

log_must zfs create $src
log_must mk_files 20 131072 0 $src
log_must zfs snapshot $src@a
log_must zfs clone $src@a $clone
log_must rm_files 5 131072 0 $clone
log_must mk_files 10 262144 1 $clone
log_must zfs snapshot $clone@b
log_must mk_files 10 65536 2 $clone
log_must zfs snapshot $clone@c

log_must eval "zfs send $src@a | zfs recv -u $dst1"
log_must eval "zfs send $src@a | zfs recv -u $dst2"

log_must eval "zfs send -i $src@a $clone@b | zfs recv -u -C $dst1"
log_must eval "zfs send -I $src@a $clone@c | zfs recv -u -C $dst2"

for dst in $dst1 $dst2; do
	log_must snapexists $dst@a
	log_must snapexists $dst@b
	[[ $(get_prop origin $dst) == "-" ]] || \
	    log_fail "$dst is a clone of $(get_prop origin $dst)"
	file_check $clone $dst
done
log_must snapexists $dst2@c
log_mustnot snapexists $dst1@c

log_pass "zfs receive -C receives a clone stream into an existing" \
    "file system"
