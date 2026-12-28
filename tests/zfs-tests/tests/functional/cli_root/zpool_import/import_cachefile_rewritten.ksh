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
#	"zpool import -a" finds a pool whose device has another name now, even
#	if the kernel wrote the cachefile again while the other pools were
#	imported, as at boot with the default cachefile.
#
# STRATEGY:
#	1. Create three pools with one cachefile, each in its own directory,
#	   and export them.
#	2. Rename the device of the second pool.
#	3. Import all pools with the cachefile, and with the same file as their
#	   cachefile property.  Verify that all are imported, that nothing is
#	   said about the first and the third, and that the cachefile has the
#	   new path.
#	4. Export the first pool.  Verify that another import doesn't bring it
#	   back.
#	5. The same as 1 to 3 with the device of the first pool gone.  Verify
#	   that the others are imported, and that the missing pool is named, but
#	   doesn't make the command fail.
#	6. The same as 1 to 3 with another pool that has the second pool's name.
#	   Verify that this is reported once.
#	7. The same as 6, but the second pool has a new name on its device.
#	   Verify that it is imported with that name.
#

verify_runnable "global"

typeset POOLS="$TESTPOOL1 $TESTPOOL2 $TESTPOOL3"
typeset OTHER=$DEVICE_DIR/other
typeset NEWNAME=${TESTPOOL2}_new
typeset OUT=$TEST_BASE_DIR/import_out.$$

function cleanup_pools
{
	typeset pool

	for pool in $POOLS $NEWNAME; do
		poolexists $pool && destroy_pool $pool
	done
	rm -f $OUT
	cleanup
}

function create_pools
{
	typeset pool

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
	log_must cp $CPATHBKP $CPATH
	log_must mv $DEVICE_DIR/$TESTPOOL2/disk $DEVICE_DIR/$TESTPOOL2/renamed
}

function create_other # a pool with the name of the second one
{
	log_must truncate -s $FILE_SIZE $OTHER
	log_must zpool create -o cachefile=none $TESTPOOL2 $OTHER
}

function import_all
{
	log_must eval "zpool import -c $CPATH -o cachefile=$CPATH -aN > $OUT 2>&1"
	log_note "$(cat $OUT)"
	log_mustnot grep "(null)" $OUT
}

function destroy_pools
{
	typeset pool

	for pool in $POOLS $NEWNAME; do
		poolexists $pool && log_must zpool destroy $pool
		log_must rm -rf $DEVICE_DIR/$pool
	done
	log_must rm -f $CPATH $CPATHBKP $OTHER
}

log_assert "A cachefile that was written again doesn't hide a renamed pool"
log_onexit cleanup_pools

create_pools
import_all
for pool in $POOLS; do
	log_must poolexists $pool
	log_must test "$(get_pool_prop health $pool)" = "ONLINE"
done
log_mustnot grep "cannot import '$TESTPOOL1'" $OUT
log_mustnot grep "cannot import '$TESTPOOL3'" $OUT
log_must eval "zdb -C -U $CPATH $TESTPOOL2 | \
    grep -q $DEVICE_DIR/$TESTPOOL2/renamed"

log_must zpool export $TESTPOOL1
import_all
log_mustnot poolexists $TESTPOOL1
destroy_pools

create_pools
log_must rm $DEVICE_DIR/$TESTPOOL1/disk
import_all
log_mustnot poolexists $TESTPOOL1
log_must grep -q "cannot import '$TESTPOOL1': no such pool available" $OUT
for pool in $TESTPOOL2 $TESTPOOL3; do
	log_must poolexists $pool
	log_must test "$(get_pool_prop health $pool)" = "ONLINE"
done
destroy_pools

create_pools
create_other
import_all
log_must test $(grep -c "cannot import '$TESTPOOL2'" $OUT) -eq 1
log_must grep -q "pool already exists" $OUT
log_must poolexists $TESTPOOL1
log_must poolexists $TESTPOOL3
destroy_pools

create_pools
log_must zpool import -N -o cachefile=none -d $DEVICE_DIR/$TESTPOOL2 \
    $TESTPOOL2 $NEWNAME
log_must zpool export $NEWNAME
create_other
import_all
log_must poolexists $NEWNAME
destroy_pools

log_pass "A cachefile that was written again doesn't hide a renamed pool"
