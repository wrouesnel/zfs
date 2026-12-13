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
# The initramfs-tools boot script imports, after the root pool, the pools
# listed in ZFS_INITRD_POOL_IMPORT (if they are there: a missing one is a
# warning) and ZFS_INITRD_POOL_IMPORT_REQUIRED (waited for up to rootdelay
# seconds, then the boot stops at the prompt), and the pools of the
# datasets in ZFS_INITRD_ADDITIONAL_DATASETS (required).  It imports them
# whether or not they are in /etc/zfs/zpool.cache, mounts nothing on them
# but the additional datasets, and they go back into the cache file: a
# pool that has dropped out of zpool.cache (a separate boot pool, say) is
# imported again and the cache heals.
#
# STRATEGY:
# 1. Skip unless initramfs-tools and the zfs boot script and hook are
#    installed.
# 2. Create a root pool and a second pool (see initramfs.kshlib), export
#    both, build an initramfs and unpack it.  Before each boot, the
#    initramfs's zpool.cache lists only the root pool.
# 3. Run the initramfs's own mountroot() for each case, root on the root
#    pool:
#    a. ZFS_INITRD_POOL_IMPORT names the second pool: it is imported with
#       the default cache file and written back to zpool.cache, nothing on
#       it is mounted, the root is, and there is no prompt.
#    b. ZFS_INITRD_POOL_IMPORT names a pool that is not there: a warning,
#       and the boot goes on (root mounted, no prompt).
#    c. ZFS_INITRD_POOL_IMPORT_REQUIRED names the second pool: as in a.
#    d. ZFS_INITRD_POOL_IMPORT_REQUIRED names a pool that is not there:
#       the script waits rootdelay seconds for it, then stops at the prompt
#       with "Failed to import pool".
#    e. ZFS_INITRD_ADDITIONAL_DATASETS names a dataset on the second pool:
#       the pool is imported and back in zpool.cache, the dataset mounted.
#    f. ZFS_INITRD_ADDITIONAL_DATASETS names a dataset on a pool that is
#       not there: waited for like d, then the prompt.
#

verify_runnable "global"

. $STF_SUITE/tests/functional/initramfs/initramfs.kshlib

typeset base=$TEST_BASE_DIR/initramfs_pool_import
typeset rpool=$TESTPOOL
typeset dpool=$TESTPOOL1
typeset missing=${TESTPOOL}-missing
typeset cmdline=""

function cleanup
{
	initramfs_cleanup
}
log_onexit cleanup

# The boot got through to the end, with the root mounted.
function booted
{
	log_mustnot grep -q 'TEST: shell()' $base.out
	log_must grep -q 'TEST: mountroot returned 0' $base.out
	marker ROOTMARK root
}

# The boot stopped at the prompt, because pool $1 could not be imported,
# after waiting for it for at least $2 seconds.
function stopped
{
	typeset start end

	log_must grep -q "Failed to import pool '$1'" $base.out
	log_must grep -q 'TEST: shell() called' $base.out
	log_mustnot grep -q 'TEST: mountroot returned' $base.out
	log_must grep -q "Waiting up to $2 seconds for pool '$1'" $base.out
	start=$(awk '/^TEST: mountroot started/ { print $4 }' $base.out)
	end=$(awk '/^TEST: shell\(\) called/ { print $4 }' $base.out)
	log_must [ -n "$start" -a -n "$end" ]
	log_note "stopped after $((end - start)) seconds"
	log_must [ $((end - start)) -ge $2 ]
}

# Pool $1 was imported in the initramfs with the default cache file, is in
# its zpool.cache, and none of its datasets but those in $2 is mounted.
function imported_cached
{
	typeset mounted

	log_must poolexists $1
	log_must [ "$(get_pool_prop cachefile $1)" = "-" ]
	log_must in_initramfs_cache $1
	mounted=$(awk -v p="$1" '$3 == "zfs" && index($1, p "/") == 1 \
	    { print $1 }' /proc/mounts | sort | xargs)
	log_must [ "$mounted" = "$2" ]
}

log_assert "The initramfs imports the pools named in /etc/default/zfs"

initramfs_require
initramfs_create_pools
initramfs_setup
log_mustnot poolexists $missing

# Every boot starts from a zpool.cache without the second pool.
log_must zdb -C -U $base.rcache
log_mustnot eval "zdb -C -U $base.rcache | grep -qx '$dpool:'"

log_note "Case a: import a pool that is there and not in zpool.cache"
cmdline="ROOTDELAY=2"
boot_config "ZFS_INITRD_POOL_IMPORT=\"$dpool\""
log_mustnot in_initramfs_cache $dpool
log_must boot
booted
imported_cached $dpool ""
log_must in_initramfs_cache $rpool
exported

log_note "Case b: import a pool that is not there"
boot_config "ZFS_INITRD_POOL_IMPORT=\"$missing\""
log_must boot
booted
log_must grep -q "Warning: pool '$missing' was not imported" $base.out
log_mustnot poolexists $missing
log_mustnot poolexists $dpool
exported

log_note "Case c: a required pool that is there"
boot_config "ZFS_INITRD_POOL_IMPORT_REQUIRED=\"$dpool\""
log_must boot
booted
imported_cached $dpool ""
exported

log_note "Case d: a required pool that is not there"
cmdline="ROOTDELAY=3"
boot_config "ZFS_INITRD_POOL_IMPORT_REQUIRED=\"$missing\""
log_mustnot boot
stopped $missing 3
log_must grep -q \
    "Required pool '$missing' (ZFS_INITRD_POOL_IMPORT_REQUIRED) not found" \
    $base.out
exported

log_note "Case e: an additional dataset on a pool not in zpool.cache"
cmdline="ROOTDELAY=2"
boot_config "ZFS_INITRD_ADDITIONAL_DATASETS=\"$dpool/srv\""
log_must boot
booted
imported_cached $dpool "$dpool/srv"
marker srv/MARK $dpool/srv
exported

log_note "Case f: an additional dataset on a pool that is not there"
cmdline="ROOTDELAY=3"
boot_config "ZFS_INITRD_ADDITIONAL_DATASETS=\"$missing/srv\""
log_mustnot boot
stopped $missing 3
exported

log_pass "The initramfs imports the pools named in /etc/default/zfs"
