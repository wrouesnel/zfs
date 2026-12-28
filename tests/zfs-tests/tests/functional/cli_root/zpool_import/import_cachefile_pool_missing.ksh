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

. $STF_SUITE/tests/functional/cli_root/zpool_import/zpool_import.kshlib

#
# DESCRIPTION:
#	When the devices of one pool in the cachefile are gone, the other
#	pools in it are still imported, also one whose device has another
#	name now.  The missing pool is reported.
#
# STRATEGY:
#	1. Create three pools with one cachefile, each in its own directory,
#	   and export them.
#	2. Rename the device of the second pool, and remove the device of no
#	   pool, of the first, of the last or of all pools.
#	3. Verify that the import of just a missing pool fails and names it.
#	4. Import all pools with the cachefile.
#	5. Verify that all pools with a device are imported, and that every
#	   missing pool is named and makes the command fail.
#

verify_runnable "global"

typeset POOLS="$TESTPOOL1 $TESTPOOL2 $TESTPOOL3"
typeset OUT=$TEST_BASE_DIR/import_out.$$

function cleanup_pools
{
	typeset pool

	for pool in $POOLS; do
		poolexists $pool && destroy_pool $pool
	done
	rm -f $OUT
	cleanup
}

function test_missing # pool...
{
	typeset gone="$*"
	typeset pool
	typeset -i ret

	log_note "$0: renamed: $TESTPOOL2, missing: ${gone:-none}"

	for pool in $POOLS; do
		log_must mkdir -p $DEVICE_DIR/$pool
		log_must truncate -s $FILE_SIZE $DEVICE_DIR/$pool/disk
		log_must zpool create -o cachefile=$CPATH $pool \
		    $DEVICE_DIR/$pool/disk
	done
	log_must cp $CPATH $CPATHBKP
	for pool in $POOLS; do
		log_must zpool export $pool
	done

	log_must mv $DEVICE_DIR/$TESTPOOL2/disk $DEVICE_DIR/$TESTPOOL2/renamed
	for pool in $gone; do
		log_must rm $DEVICE_DIR/$pool/*
		zpool import -c $CPATHBKP $pool > $OUT 2>&1
		ret=$?
		log_note "$(cat $OUT)"
		log_must test $ret -eq 1
		log_must grep -q "cannot import '$pool'" $OUT
		log_mustnot grep "(null)" $OUT
	done

	zpool import -c $CPATHBKP -aN > $OUT 2>&1
	ret=$?
	log_note "$(cat $OUT)"
	for pool in $POOLS; do
		if [[ " $gone " == *" $pool "* ]]; then
			log_mustnot poolexists $pool
			log_must grep -q \
			    "cannot import '$pool': no such pool available" $OUT
			continue
		fi
		log_must poolexists $pool
		log_must test "$(get_pool_prop health $pool)" = "ONLINE"
	done
	log_mustnot grep "(null)" $OUT
	if [[ -n $gone ]]; then
		log_must test $ret -eq 1
	else
		log_must test $ret -eq 0
	fi

	for pool in $POOLS; do
		poolexists $pool && log_must zpool destroy $pool
		log_must rm -rf $DEVICE_DIR/$pool
	done
	log_must rm -f $CPATH $CPATHBKP
}

log_assert "A missing pool doesn't keep the others from being imported"
log_onexit cleanup_pools

test_missing ""
test_missing $TESTPOOL1
test_missing $TESTPOOL3
test_missing $POOLS

log_pass "A missing pool doesn't keep the others from being imported"
