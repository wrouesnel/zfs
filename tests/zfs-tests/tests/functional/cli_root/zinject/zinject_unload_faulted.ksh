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
# DESCRIPTION:
#	A pool that 'zinject -u' unloaded, and that then fails to load, is
#	reported as FAULTED by 'zpool status', 'zpool list' and 'zpool get',
#	and loads again once its device is back.
#
# STRATEGY:
#	1. Create a pool on one file, with device_rebuild disabled, write
#	   a file to it, and unmount it.
#	2. Unload the pool with 'zinject -u', clear the handler, and move
#	   the file away, so the next load fails.
#	3. Check that 'zpool status', 'zpool list' and 'zpool get' report
#	   the pool as FAULTED, and that 'zpool get' still gives the
#	   properties held in its config.
#	4. Move the file back, check that the pool is ONLINE, and that the
#	   file written in step 1 reads back the same.
#	5. Check that the pool exports and imports, with the file intact.
#	6. Do it all again on a pool with the default features, which
#	   include device_rebuild.
#

. $STF_SUITE/include/libtest.shlib

verify_runnable "global"

typeset DIR=$TEST_BASE_DIR/zinject_unload_faulted
typeset POOL=zinject_unload_faulted

function cleanup
{
	zinject -c all
	[[ -f $DIR/dev.moved ]] && mv $DIR/dev.moved $DIR/dev
	poolexists $POOL || zpool import -d $DIR $POOL
	destroy_pool $POOL
	rm -rf $DIR
}

log_onexit cleanup

log_assert "A pool unloaded by 'zinject -u' that fails to load is FAULTED"

# Run the case on a new pool created with the given options.
function unload_faulted # create options
{
	typeset sum guid out

	log_must mkdir -p $DIR
	log_must truncate -s 256M $DIR/dev
	log_must zpool create "$@" $POOL $DIR/dev
	log_must file_write -o create -f /$POOL/file -b 1048576 -c 4 -d R
	sum=$(xxh128digest /$POOL/file)
	guid=$(zpool get -H -o value guid $POOL)
	log_must zfs unmount $POOL

	# Unload the pool, and make its next load fail.
	log_must zinject -d $DIR/dev -D 1:1 -u $POOL
	log_must zinject -c all
	log_must mv $DIR/dev $DIR/dev.moved

	# Each command tries to load the pool, and reports it as faulted.
	out=$(zpool status $POOL)
	log_note "$out"
	echo "$out" | grep -q "state: FAULTED" || \
	    log_fail "zpool status does not show the pool as FAULTED"
	log_must test "$(zpool list -H -o health $POOL)" = "FAULTED"
	log_must test "$(zpool get -H -o value health $POOL)" = "FAULTED"
	log_must test "$(zpool get -H -o value guid $POOL)" = "$guid"

	# With its device back, the pool loads again, with its data.
	log_must mv $DIR/dev.moved $DIR/dev
	log_must test "$(zpool list -H -o health $POOL)" = "ONLINE"
	log_must zfs mount $POOL
	log_must test "$(xxh128digest /$POOL/file)" = "$sum"

	log_must zpool export $POOL
	log_must zpool import -d $DIR $POOL
	log_must test "$(xxh128digest /$POOL/file)" = "$sum"

	destroy_pool $POOL
	log_must rm -rf $DIR
}

# device_rebuild disabled: 'zpool get' must give a pool with no DSL pool
# the properties held in its config.
unload_faulted -o feature@device_rebuild=disabled

# Default features: device_rebuild is enabled, so the config of each
# top-level vdev asks for its rebuild stats, which are in the MOS.  The
# pool must not say a feature is enabled while it has no MOS.
unload_faulted

log_pass "A pool unloaded by 'zinject -u' that fails to load is FAULTED"
