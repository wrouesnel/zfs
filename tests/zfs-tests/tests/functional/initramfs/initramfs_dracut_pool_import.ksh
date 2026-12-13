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
# dracut's zfs module imports, after the pools in the cache file, the pools
# named by rd.zfs.import= (if they are there: a missing one is a warning)
# and rd.zfs.import.required= (waited for up to rd.timeout= seconds, then
# the boot goes to the emergency shell), whether or not they are in
# /etc/zfs/zpool.cache, and they go back into the cache file.
#
# STRATEGY:
# 1. Skip unless dracut and its zfs module are installed.
# 2. Create a root pool and a second pool (see initramfs.kshlib) and export
#    both.  Build a dracut image with the base, systemd and zfs modules and
#    unpack it.
# 3. The image has zfs-import-extra.service, wanted by zfs-import.target,
#    which starts emergency.target if it fails.
# 4. Run the image's own zfs_import_extra_pools (the service's command) in
#    a chroot of the image, with /dev, /proc and /sys bound in, the
#    arguments in /etc/cmdline.d, and an initramfs zpool.cache that lists
#    only the root pool:
#    a. rd.zfs.import= names the second pool: it is imported with the
#       default cache file and is in zpool.cache afterwards, nothing on it
#       is mounted, and the function succeeds.
#    b. rd.zfs.import= names a pool that is not there: a warning, and the
#       function succeeds.
#    c. rd.zfs.import.required= names the second pool: as in a.
#    d. rd.zfs.import.required= names a pool that is not there, with
#       rd.timeout=3: it is waited for at least 3 seconds, then the
#       function fails with a message.
#    e. rd.zfs.import=MISSING,POOL2: a warning for the first, the second
#       is imported.
#

verify_runnable "global"

. $STF_SUITE/tests/functional/initramfs/initramfs.kshlib

typeset base=$TEST_BASE_DIR/initramfs_dracut_pool_import
typeset rpool=$TESTPOOL
typeset dpool=$TESTPOOL1
typeset missing=${TESTPOOL}-missing
typeset cmdline=""

# dracut and the zfs tools it copies need a system PATH, as the boot does
# (dracut searches DRACUT_PATH, not PATH).
function dracut_tools
{
	PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
	    DRACUT_PATH="/usr/local/sbin /usr/local/bin /usr/sbin /usr/bin /sbin /bin" \
	    "$@"
}

function cleanup
{
	initramfs_cleanup
}
log_onexit cleanup

# Run zfs_import_extra_pools from the image with kernel command line
# arguments $@; its output is in $base.out and its status is returned.
function dracut_import
{
	typeset rc line

	log_must mkdir -p $img/etc/cmdline.d
	echo "$*" > $img/etc/cmdline.d/90-zts.conf
	log_must cp $base.rcache $img/etc/zfs/zpool.cache
	log_must mount --bind /dev $img/dev
	log_must mount -t proc proc $img/proc
	log_must mount -t sysfs sysfs $img/sys
	log_must mkdir -p $img$base.vdevs
	log_must mount --bind $base.vdevs $img$base.vdevs
	echo "TEST: started $(date -u +%s)" > $base.out
	dracut_tools env ZPOOL_IMPORT_PATH=$base.vdevs chroot $img /bin/sh -c '
	    export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
	    . /lib/dracut-zfs-lib.sh
	    zfs_import_extra_pools
	    echo "TEST: returned $?"' >> $base.out 2>&1
	rc=$?
	echo "TEST: ended $(date -u +%s)" >> $base.out
	while read -r line; do
		log_note "dracut: $line"
	done < $base.out
	return $rc
}

# Pool $1 was imported in the image with the default cache file, is in its
# zpool.cache, and none of its datasets is mounted.
function imported_cached
{
	log_must poolexists $1
	log_must [ "$(get_pool_prop cachefile $1)" = "-" ]
	log_must in_initramfs_cache $1
	log_mustnot eval "awk '\$3 == \"zfs\" { print \$1 }' /proc/mounts | \
	    grep -q '^$1/'"
}

log_assert "dracut's zfs module imports the pools named by rd.zfs.import"

if ! is_linux || ! dracut_tools command -v dracut > /dev/null ||
    ! dracut_tools dracut --list-modules 2>/dev/null | grep -qx zfs; then
	log_unsupported "dracut or its zfs module is not installed"
fi

initramfs_create_pools
log_mustnot poolexists $missing

log_must dracut_tools dracut --force --no-hostonly --no-early-microcode \
    --no-compress --no-kernel --modules "base systemd zfs" $base.img
log_must mkdir $base.unpacked
log_must dracut_tools sh -c "cd $base.unpacked && cpio -idm --quiet < $base.img"
img=$base.unpacked
log_must test -f $img/lib/dracut-zfs-lib.sh
log_must mkdir -p $img/root $img/dev $img/proc $img/sys $img/run \
    $img/tmp $img/etc/zfs

log_note "The service is in the image and pulled in by zfs-import.target"
typeset unit=$(ls $img/usr/lib/systemd/system/zfs-import-extra.service \
    $img/lib/systemd/system/zfs-import-extra.service 2>/dev/null | head -1)
log_must [ -n "$unit" ]
log_must grep -qx 'OnFailure=emergency.target' $unit
log_must grep -qx 'Before=zfs-import.target' $unit
log_must eval "ls $img/etc/systemd/system/zfs-import.target.wants \
    $img/usr/lib/systemd/system/zfs-import.target.wants 2>/dev/null | \
    grep -qx zfs-import-extra.service"

log_note "Case a: rd.zfs.import= names a pool not in zpool.cache"
log_mustnot in_initramfs_cache $dpool
log_must dracut_import "rd.zfs.import=$dpool"
log_must grep -q 'TEST: returned 0' $base.out
imported_cached $dpool
exported

log_note "Case b: rd.zfs.import= names a pool that is not there"
log_must dracut_import "rd.zfs.import=$missing"
log_must grep -q 'TEST: returned 0' $base.out
log_must grep -q "Pool $missing was not imported" $base.out
log_mustnot poolexists $dpool
exported

log_note "Case c: rd.zfs.import.required= names a pool that is there"
log_must dracut_import "rd.zfs.import.required=$dpool"
log_must grep -q 'TEST: returned 0' $base.out
imported_cached $dpool
exported

log_note "Case d: rd.zfs.import.required= names a pool that is not there"
log_must dracut_import "rd.timeout=3 rd.zfs.import.required=$missing"
log_must grep -q 'TEST: returned 1' $base.out
log_must grep -q "Waiting up to 3 seconds for pool $missing" $base.out
log_must grep -q "Required pool $missing (rd.zfs.import.required)" $base.out
typeset start=$(awk '/^TEST: started/ { print $3 }' $base.out)
typeset end=$(awk '/^TEST: ended/ { print $3 }' $base.out)
log_note "failed after $((end - start)) seconds"
log_must [ $((end - start)) -ge 3 ]
exported

log_note "Case e: a list with a missing pool and the second pool"
log_must dracut_import "rd.zfs.import=$missing,$dpool"
log_must grep -q 'TEST: returned 0' $base.out
log_must grep -q "Pool $missing was not imported" $base.out
imported_cached $dpool
exported

log_pass "dracut's zfs module imports the pools named by rd.zfs.import"
