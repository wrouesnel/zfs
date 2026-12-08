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
#	A local value that is stored under a key of its own, which older
#	software ignores (redundant_metadata=some|none, snapdir=disabled),
#	is not a received value.  'zfs get' must not show it in the
#	RECEIVED column, and 'zfs send -b' must not send it.
#
# STRATEGY:
#	1. Receive a file system with redundant_metadata=most.
#	2. Set snapdir=disabled and redundant_metadata=none on it.
#	3. Verify the received values 'zfs get' shows, before and after
#	   an export and import of the pool.
#	4. Send a snapshot of it with -b and verify the copy gets only
#	   the received value, and that snapdir=disabled isn't in force
#	   on the copy.
#

verify_runnable "both"

typeset src=$TESTPOOL/iuv_src
typeset recv=$TESTPOOL/iuv_recv
typeset copy=$TESTPOOL/iuv_copy

function cleanup
{
	for ds in $copy $recv $src; do
		datasetexists $ds && destroy_dataset $ds -r
	done
}

function verify_prop # <dataset> <property> <value> <source> <received>
{
	typeset got=$(zfs get -H -o value,source,received $2 $1 | tr '\t' ' ')

	[[ "$got" == "$3 $4 $5" ]] ||
	    log_fail "$1: $2 is '$got', expected '$3 $4 $5'"
}

function verify_recv
{
	verify_prop $recv snapdir disabled local -
	verify_prop $recv redundant_metadata none local most
}

log_assert "local values stored under a key of their own aren't received"
log_onexit cleanup

log_must zfs create -o redundant_metadata=most $src
log_must zfs snapshot $src@a
log_must eval "zfs send -p $src@a | zfs receive $recv"
verify_prop $recv redundant_metadata most received most
verify_prop $recv snapdir hidden default -

log_must zfs set snapdir=disabled $recv
log_must zfs set redundant_metadata=none $recv
verify_recv

log_must zpool export $TESTPOOL
log_must zpool import $TESTPOOL
verify_recv

log_must zfs snapshot $recv@b
log_must eval "zfs send -b $recv@b | zfs receive $copy"
verify_prop $copy snapdir hidden default -
verify_prop $copy redundant_metadata most received most
log_must ls -d $(get_prop mountpoint $copy)/.zfs/snapshot/b

log_pass "local values stored under a key of their own aren't received"
