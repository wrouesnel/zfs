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
# The initramfs-tools boot script mounts the datasets listed in
# ZFS_INITRD_ADDITIONAL_DATASETS (/etc/default/zfs) after the root
# filesystem.  A dataset on a pool other than the root pool must have its
# pool imported first, or it is silently not mounted.  A pool that can't
# be imported must stop the boot at the prompt, as the root pool does.
#
# STRATEGY:
# 1. Skip unless initramfs-tools and the zfs boot script and hook are
#    installed.
# 2. Create a root pool (ROOT/os, with /extra and /srv directories) and a
#    second pool with a dataset for /srv, all canmount=noauto so nothing
#    is mounted on this system, write a marker file to each, and export
#    both pools.
# 3. Build an initramfs with mkinitramfs and unpack it.
# 4. Run the initramfs's own mountroot() in a chroot of the unpacked image
#    (its busybox, zpool, zfs and mount.zfs), root=ZFS=ROOTPOOL/ROOT/os,
#    with /dev, /proc and /sys bound in.  Only shell(), panic(), the
#    local-top scripts and module loading are replaced.
# 5. ZFS_INITRD_ADDITIONAL_DATASETS="ROOTPOOL/extra POOL2/srv": both
#    pools are imported, the root, /extra and /srv are mounted under
#    rootmnt with their markers, and mountroot() returns without a prompt.
# 6. ZFS_INITRD_ADDITIONAL_DATASETS names a dataset on a pool that is not
#    there: the boot stops at the prompt with "Failed to import pool".
#

verify_runnable "global"

. $STF_SUITE/tests/functional/initramfs/initramfs.kshlib

typeset base=$TEST_BASE_DIR/initramfs_additional_datasets
typeset rpool=$TESTPOOL
typeset dpool=$TESTPOOL1
typeset missing=${TESTPOOL}-missing
typeset cmdline=""

function cleanup
{
	initramfs_cleanup
}
log_onexit cleanup

log_assert "The initramfs imports the pools of additional datasets"

initramfs_require
initramfs_create_pools
initramfs_setup

log_note "Case 1: additional datasets on the root pool and on another pool"
boot_config "ZFS_INITRD_ADDITIONAL_DATASETS=\"$rpool/extra $dpool/srv\""
log_must boot
log_mustnot grep -q 'TEST: shell()' $base.out
log_must grep -q 'TEST: mountroot returned 0' $base.out
log_must poolexists $rpool
log_must poolexists $dpool
marker ROOTMARK root
marker extra/MARK $rpool/extra
marker srv/MARK $dpool/srv
exported

log_note "Case 2: an additional dataset on a pool that is not there"
log_mustnot poolexists $missing
boot_config "ZFS_INITRD_ADDITIONAL_DATASETS=\"$rpool/extra $missing/srv\""
log_mustnot boot
log_must grep -q "Failed to import pool '$missing'" $base.out
log_must grep -q 'TEST: shell() called' $base.out
log_mustnot grep -q 'TEST: mountroot returned' $base.out
exported

log_pass "The initramfs imports the pools of additional datasets"
