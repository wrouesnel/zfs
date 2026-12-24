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
#	A symlink's target is stored where boot loaders read it.
#
#	GRUB and other boot loaders don't look up the layout of a symlink's
#	attributes.  They read the target at a fixed offset, 160 bytes after
#	the SA header.  The kernel reads a target that is stored elsewhere
#	correctly, so only the raw dnode shows the difference.
#
# STRATEGY:
#	For a pool without and with project_quota:
#	1. Create a symlink, one with an xattr, one with a long target and
#	   one replaced with "ln -sfn".
#	2. With project_quota, create one in a directory that has a project
#	   ID and the inherit flag.
#	3. Create a symlink that only the intent log has, and replay it.
#	4. Receive a send stream of the file system.
#	5. Check that every target is at the offset in the raw dnode.
#	6. If grub-fstest is installed, check that GRUB reads a file through
#	   each symlink.
#

verify_runnable "global"

VDIR=$TEST_BASE_DIR/dir.bootfs_symlink_offset.$$
VDEV=$VDIR/vdev
POOL=$TESTPOOL.symlink
FS=$POOL/fs
RAW=$VDIR/raw

function cleanup
{
	poolexists $POOL && destroy_pool $POOL
	rm -rf $VDIR
}

# Print the unsigned integer of $2 bytes at offset $1 of $RAW.
function raw_uint # offset size
{
	od -An -v -tu$2 -j $1 -N $2 $RAW | tr -d '[:space:]'
}

#
# Fail unless the target of symlink $2 in file system $1 is 160 bytes after
# the SA header in the bonus buffer of its dnode on disk.
#
function check_target # fs path
{
	typeset fs=$1 path=$2
	typeset target=$(readlink $path)
	typeset -i obj=$(get_objnum $path)
	typeset -i dn=$((obj % 32 * 512)) bonus hdrsize
	typeset blkoff dva size vdev offset found

	# The block of the meta-dnode that holds the object: its DVA and
	# its logical and physical size.
	blkoff=$(printf "%x" $((obj / 32 * 16384)))
	zdb -ddddd $fs 0 | awk -v o=$blkoff '$1 == o && $2 == "L0" {
	    for (i = 4; i <= NF; i++)
		if ($i ~ /^[0-9a-f]+L\/[0-9a-f]+P$/) {
			gsub(/[LP]/, "", $i); print $3, $i; exit
		}
	    }' | read dva size
	[[ -n $dva && -n $size ]] || log_fail "no block for object $obj"
	IFS=: read -r vdev offset _ <<< "$dva"
	zdb -R $POOL $vdev:$offset:$size:dr > $RAW 2> /dev/null ||
	    log_fail "zdb can't read $vdev:$offset:$size"

	# dn_nblkptr is byte 3 of the dnode, and the bonus buffer follows the
	# block pointers.  The upper 6 bits of sa_layout_info hold the size of
	# the SA header in units of 8 bytes.
	bonus=$((dn + 64 + 128 * $(raw_uint $((dn + 3)) 1)))
	[[ $(raw_uint $bonus 4) -eq $((16#2f505a)) ]] ||
	    log_fail "no SA header in the bonus buffer of $path"
	hdrsize=$((($(raw_uint $((bonus + 4)) 2) >> 10) * 8))

	found=$(dd if=$RAW bs=1 skip=$((bonus + hdrsize + 160)) \
	    count=${#target} 2> /dev/null | tr -c '[:print:]' '?')
	log_note "$path: \"$found\" at offset 160"
	[[ $found == "$target" ]] ||
	    log_fail "$path: target $target is not at offset 160"
}

function test_pool # feature-options...
{
	typeset mnt=/$FS grub link links
	typeset long=$(printf "./%.0s" {1..40})file

	log_must truncate -s $MINVDEVSIZE $VDEV
	log_must zpool create -f -d -o feature@lz4_compress=enabled "$@" \
	    $POOL $VDEV
	log_must zfs create -o xattr=sa $FS
	log_must dd if=/dev/urandom of=$mnt/file bs=1k count=300

	log_must ln -s file $mnt/plain
	log_must ln -s file $mnt/xattr
	if is_linux; then
		log_must xattrutil set $mnt/xattr trusted.test=value
	fi
	log_must ln -s $long $mnt/long
	log_must ln -s nowhere $mnt/replaced
	log_must ln -sfn file $mnt/replaced
	links="plain xattr long replaced"
	if [[ $# -gt 0 ]]; then
		log_must mkdir $mnt/proj
		log_must zfs project -p 5 -s $mnt/proj
		log_must ln -s ../file $mnt/proj/link
		links="$links proj/link"
	fi

	# Leave one more to be replayed from the intent log, as in
	# slog_replay_fs_001.
	log_must dd if=/dev/zero of=$mnt/sync conv=fsync bs=1 count=1
	sync_pool $POOL
	log_must zpool freeze $POOL
	log_must ln -s file $mnt/replayed
	links="$links replayed"
	log_must zfs unmount $FS
	log_must zpool export $POOL
	log_must zpool import -f -d $VDIR $POOL
	log_must test -L $mnt/replayed

	log_must zfs snapshot $FS@snap
	log_must eval "zfs send $FS@snap | zfs receive $POOL/recv"
	sync_pool $POOL true

	for link in $links; do
		log_must cmp $mnt/file $mnt/$link
		check_target $FS $mnt/$link
		check_target $POOL/recv /$POOL/recv/$link
	done

	grub=$(which grub-fstest 2> /dev/null || which grub2-fstest 2> /dev/null)
	if [[ -n $grub ]]; then
		log_must cp $mnt/file $VDIR/file
		log_must zpool export $POOL
		for link in file $links; do
			log_must $grub $VDEV cmp "(loop0)/fs@/$link" \
			    $VDIR/file
		done
		log_must zpool import -d $VDIR $POOL
	else
		log_note "grub-fstest is not installed"
	fi

	log_must destroy_pool $POOL
	log_must rm -f $VDEV
}

log_assert "A symlink's target is stored where boot loaders read it"
log_onexit cleanup

log_must mkdir -p $VDIR
test_pool
test_pool -o feature@project_quota=enabled

log_pass "A symlink's target is stored where boot loaders read it"
