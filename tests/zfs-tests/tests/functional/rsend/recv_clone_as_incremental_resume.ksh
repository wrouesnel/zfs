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
# An interrupted zfs receive -s -C of a clone stream into an existing file
# system can be resumed with -C, and the received snapshot has the clone's
# contents.
#
# STRATEGY:
# 1. Create a file system with a snapshot "a", and a clone of "a" with a
#    snapshot "b", and receive "a" into a new file system.
# 2. Receive half of "zfs send -i fs@a clone@b" with -s -C.
# 3. Check that resuming without -C fails and leaves the partial receive.
# 4. Resume with -C and compare "b" with the clone's.
#

verify_runnable "both"

typeset src=$POOL/cair_fs
typeset clone=$POOL/cair_clone
typeset dst=$POOL2/cair_dst
typeset stream=$BACKDIR/cair.zsend

function cleanup
{
	datasetexists $clone && destroy_dataset $clone -r
	datasetexists $src && destroy_dataset $src -r
	datasetexists $dst && destroy_dataset $dst -r
	[[ -f $stream ]] && log_must rm -f $stream
}

log_assert "an interrupted zfs receive -C resumes with -C"
log_onexit cleanup

log_must zfs create $src
log_must mk_files 10 131072 0 $src
log_must zfs snapshot $src@a
log_must zfs clone $src@a $clone
log_must mk_files 20 1048576 1 $clone
log_must zfs snapshot $clone@b

log_must eval "zfs send $src@a | zfs recv -u $dst"
log_must eval "zfs send -i $src@a $clone@b > $stream"
typeset -i half=$(($(stat_size $stream) / 2))
log_mustnot eval "head -c $half $stream | zfs recv -u -s -C $dst"
typeset token=$(get_prop receive_resume_token $dst)
[[ -n $token && $token != "-" ]] || log_fail "no resume token on $dst"

log_mustnot eval "zfs send -t $token | zfs recv -u -s $dst"
[[ $(get_prop receive_resume_token $dst) == "$token" ]] || \
    log_fail "the resume token changed after a failed resume"
log_mustnot snapexists $dst@b

log_must eval "zfs send -t $token | zfs recv -u -s -C $dst"
log_must snapexists $dst@b
file_check $clone $dst

log_pass "an interrupted zfs receive -C resumes with -C"
