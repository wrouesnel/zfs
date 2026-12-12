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

typeset scripts=/usr/share/initramfs-tools/scripts/zfs
typeset hook=/usr/share/initramfs-tools/hooks/zfs
typeset base=$TEST_BASE_DIR/initramfs_additional_datasets
typeset vdevs=$base.vdevs
typeset initrd=$base.img
typeset unpacked=$base.unpacked
typeset img=""
typeset rpool=$TESTPOOL
typeset dpool=$TESTPOOL1
typeset missing=${TESTPOOL}-missing

# initramfs-tools and chroot need a system PATH, as the boot does.
function initramfs_tools
{
	PATH=/usr/sbin:/usr/bin:/sbin:/bin "$@"
}

function unmount_chroot
{
	typeset mnt

	[[ -n $img && -d $img ]] || return 0
	for mnt in root/srv root/extra root sys proc dev $vdevs; do
		if initramfs_tools mountpoint -q $img/${mnt#/}; then
			log_must initramfs_tools umount $img/${mnt#/}
		fi
	done
}

function cleanup
{
	unmount_chroot
	poolexists $dpool && destroy_pool $dpool
	poolexists $rpool && destroy_pool $rpool
	if [[ -d $unpacked ]]; then
		# Never remove the tree while anything is still bound in.
		if [[ -n $img ]] && awk -v d="$img/" \
		    'index($2, d) == 1 { f = 1 } END { exit !f }' /proc/mounts
		then
			log_fail "$img still has mounts, not removing it"
		fi
		rm -rf --one-file-system $unpacked
	fi
	rm -f $initrd $base.default $base.out $vdevs/root $vdevs/data
	[[ -d $vdevs ]] && rmdir $vdevs
}
log_onexit cleanup

# Write the boot configuration for one case, as an administrator would set
# it in /etc/default/zfs before update-initramfs.
function boot_config
{
	typeset conf=$img/etc/default/zfs

	log_must eval "grep -v '^ZFS_INITRD_ADDITIONAL_DATASETS=\|^ZPOOL_IMPORT_PATH=' \
	    $base.default > $conf"
	echo "ZFS_INITRD_ADDITIONAL_DATASETS=\"$1\"" >> $conf
	echo "ZPOOL_IMPORT_PATH=\"$vdevs\"" >> $conf
}

# Run mountroot() from the initramfs; its output is in $base.out and its
# exit status is returned.
function boot
{
	typeset rc

	log_must mount --bind /dev $img/dev
	log_must mount -t proc proc $img/proc
	log_must mount -t sysfs sysfs $img/sys
	log_must mkdir -p $img$vdevs
	log_must mount --bind $vdevs $img$vdevs
	initramfs_tools chroot $img /iad-boot.sh > $base.out 2>&1
	rc=$?
	while read -r line; do
		log_note "initramfs: $line"
	done < $base.out
	return $rc
}

function exported
{
	unmount_chroot
	for pool in $rpool $dpool; do
		poolexists $pool && log_must zpool export $pool
	done
	log_mustnot poolexists $missing
}

function marker
{
	log_must [ "$(<$img/root/$1)" = "$2" ]
}

log_assert "The initramfs imports the pools of additional datasets"

if ! is_linux || [[ ! -f $scripts || ! -f $hook ]] ||
    ! initramfs_tools command -v mkinitramfs > /dev/null ||
    ! initramfs_tools command -v unmkinitramfs > /dev/null; then
	log_unsupported "initramfs-tools or its zfs scripts are not installed"
fi

# The pools, on files that the initramfs imports with ZPOOL_IMPORT_PATH.
log_must mkdir -p $vdevs
log_must truncate -s $MINVDEVSIZE $vdevs/root $vdevs/data
log_must zpool create -o cachefile=none -O mountpoint=none \
    -O canmount=off $rpool $vdevs/root
log_must zfs create -o mountpoint=/ -o canmount=noauto $rpool/ROOT
log_must zfs create -o mountpoint=/ -o canmount=noauto $rpool/ROOT/os
log_must zfs create -o mountpoint=/extra -o canmount=noauto $rpool/extra
log_must zpool create -o cachefile=none -O mountpoint=none $dpool $vdevs/data
log_must zfs create -o mountpoint=/srv -o canmount=noauto $dpool/srv

log_must mkdir $base.mnt
log_must mount -t zfs -o zfsutil $rpool/ROOT/os $base.mnt
log_must mkdir $base.mnt/extra $base.mnt/srv
echo root > $base.mnt/ROOTMARK
log_must umount $base.mnt
for ds in $rpool/extra $dpool/srv; do
	log_must mount -t zfs -o zfsutil $ds $base.mnt
	echo $ds > $base.mnt/MARK
	log_must umount $base.mnt
done
log_must rmdir $base.mnt
log_must zpool export $rpool
log_must zpool export $dpool

log_must initramfs_tools mkinitramfs -o $initrd
log_must initramfs_tools unmkinitramfs $initrd $unpacked
# With early (microcode) archives, the main one is in main/.
img=$unpacked
[[ -d $unpacked/main ]] && img=$unpacked/main
log_must test -f $img/scripts/zfs
log_must mkdir -p $img/root $img/dev $img/proc $img/sys $img/run $img/tmp
touch $img/etc/default/zfs
log_must cp $img/etc/default/zfs $base.default

cat > $img/iad-boot.sh <<EOF
#!/bin/sh
export PATH=/sbin:/usr/sbin:/bin:/usr/bin
. /scripts/functions
. /scripts/zfs
shell() { echo "TEST: shell() called"; exit 8; }
panic() { echo "TEST: panic: \$*"; exit 9; }
pre_mountroot() { :; }
load_module_initrd() { return 0; }
ROOT="ZFS=$rpool/ROOT/os"
rootmnt=/root
quiet=n
mountroot
echo "TEST: mountroot returned \$?"
EOF
log_must chmod +x $img/iad-boot.sh

log_note "Case 1: additional datasets on the root pool and on another pool"
boot_config "$rpool/extra $dpool/srv"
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
boot_config "$rpool/extra $missing/srv"
log_mustnot boot
log_must grep -q "Failed to import pool '$missing'" $base.out
log_must grep -q 'TEST: shell() called' $base.out
log_mustnot grep -q 'TEST: mountroot returned' $base.out
exported

log_pass "The initramfs imports the pools of additional datasets"
