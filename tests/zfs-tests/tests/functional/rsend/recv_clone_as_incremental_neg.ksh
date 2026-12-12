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
# zfs receive -C refuses a replication stream, and receives a clone stream
# only into an existing, unmodified file system that holds the origin.
#
# STRATEGY:
# 1. Create a file system with a child, snapshot "r1", a clone of the
#    child's "r1", and snapshot "r2" of the whole tree.
# 2. Check that "zfs send -R" of the tree received with -C fails before it
#    creates anything.
# 3. Check that "zfs send -i" from the child's "r1" to the clone fails with
#    -C into a file system that doesn't exist, into one that was modified
#    after its copy of "r1", and into one without "r1".
#

verify_runnable "both"

typeset tree=$POOL/cain_tree
typeset dst=$POOL2/cain_dst
typeset modified=$POOL2/cain_modified
typeset other=$POOL2/cain_other

function cleanup
{
	datasetexists $tree && destroy_dataset $tree -R
	for ds in $dst $modified $other; do
		datasetexists $ds && destroy_dataset $ds -r
	done
}

log_assert "zfs receive -C refuses replication streams and needs an" \
    "existing file system that holds the origin"
log_onexit cleanup

log_must zfs create $tree
log_must zfs create $tree/child
log_must mk_files 5 131072 0 $tree/child
log_must zfs snapshot -r $tree@r1
log_must zfs clone $tree/child@r1 $tree/clone
log_must mk_files 5 131072 1 $tree/clone
log_must zfs snapshot -r $tree@r2

log_mustnot eval "zfs send -R $tree@r2 | zfs recv -u -C $dst"
log_mustnot datasetexists $dst

log_mustnot eval "zfs send -i $tree/child@r1 $tree/clone@r2 |" \
    "zfs recv -u -C $dst"
log_mustnot datasetexists $dst

log_must eval "zfs send $tree/child@r1 | zfs recv $modified"
log_must eval "echo changed > $(get_prop mountpoint $modified)/changed"
log_mustnot eval "zfs send -i $tree/child@r1 $tree/clone@r2 |" \
    "zfs recv -u -C $modified"
log_mustnot snapexists $modified@r2

log_must zfs create $other
log_must zfs snapshot $other@r1
log_mustnot eval "zfs send -i $tree/child@r1 $tree/clone@r2 |" \
    "zfs recv -u -C $other"
log_mustnot snapexists $other@r2

log_pass "zfs receive -C refuses replication streams and needs an" \
    "existing file system that holds the origin"
