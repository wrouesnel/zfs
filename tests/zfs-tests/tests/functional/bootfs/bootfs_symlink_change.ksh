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
#	Changing or reading a symlink doesn't move its target.
#
#	Boot loaders read the target from the bonus buffer of the dnode, and
#	can't find it in the spill block.  When an operation stores another
#	attribute, the target of a symlink with an xattr, such as an SELinux
#	label, can move there.  The kernel reads both, so only the dnode
#	shows it.
#
# STRATEGY:
#	1. Create symlinks, and rename, touch, chown, hard link and follow
#	   one each.  The size of the bonus buffer doesn't change.
#	2. Import a pool made by 2.4.4 with SELinux enforcing, and do the same
#	   with its symlinks.  They have a 45-byte target and a label, which
#	   leaves less than 8 bytes in the bonus buffer.
#	3. Import both pools again.  No symlink has a spill block, and each
#	   still has its target.
#
# The pool was made with
#	zpool create -d -o feature@lz4_compress=enabled -o ashift=9 \
#	    -O compression=lz4 -O xattr=sa symlabel symlink_label.dat
#

verify_runnable "global"

DIR=$TEST_BASE_DIR/dir.bootfs_symlink_change.$$
IMG=$STF_SUITE/tests/functional/bootfs/symlink_label.dat.bz2
NEW=$TESTPOOL.symnew
OLD=symlabel
LINKS="renamed touched owned linked followed"
TARGET=$(printf "./%.0s" {1..19})vmlinuz

function cleanup
{
	typeset pool
	for pool in $NEW $OLD; do
		poolexists $pool && destroy_pool $pool
	done
	rm -rf $DIR
}

function dump_link # pool link
{
	zdb -ddddd $1/ $(get_objnum /$1/$2)
}

function bonus_size # pool link
{
	dump_link $1 $2 | awk '$2 == "bonus" { print $1; exit }'
}

function change_links # mountpoint
{
	log_must mv $1/renamed $1/renamed.tmp
	log_must mv $1/renamed.tmp $1/renamed
	log_must touch -h $1/touched
	log_must chown -h 1000 $1/owned
	log_must ln -P $1/linked $1/linked.2
	log_must cmp $1/vmlinuz $1/followed
}

function check_links # pool target
{
	typeset link
	for link in $LINKS; do
		[[ $(readlink /$1/$link) == "$2" ]] ||
		    log_fail "$1/$link has another target"
		dump_link $1 $link > $DIR/dump
		log_must grep -q "dnode flags" $DIR/dump
		log_mustnot grep "SPILL_BLKPTR" $DIR/dump
	done
}

log_assert "Changing or reading a symlink doesn't move its target"
log_onexit cleanup

log_must mkdir -p $DIR/new $DIR/old
log_must truncate -s $MINVDEVSIZE $DIR/new/vdev
log_must zpool create -f -O atime=on -O mountpoint=/$NEW $NEW $DIR/new/vdev
log_must eval "echo data > /$NEW/vmlinuz"
for link in $LINKS; do
	log_must ln -s vmlinuz /$NEW/$link
done
sync_pool $NEW
typeset -A before
for link in $LINKS; do
	before[$link]=$(bonus_size $NEW $link)
	[[ -n ${before[$link]} ]] || log_fail "no bonus size for $link"
done

log_must eval "bzcat $IMG > $DIR/old/vdev"
log_must zpool import -f -d $DIR/old $OLD
log_must zfs set atime=on $OLD
check_links $OLD $TARGET

change_links /$NEW
change_links /$OLD

log_must zpool export $NEW
log_must zpool import -d $DIR/new $NEW
log_must zpool export $OLD
log_must zpool import -d $DIR/old $OLD

for link in $LINKS; do
	after=$(bonus_size $NEW $link)
	log_note "$link: bonus buffer ${before[$link]} -> $after bytes"
	[[ $after == ${before[$link]} ]] ||
	    log_fail "the bonus buffer of $link changed its size"
done
check_links $NEW vmlinuz
check_links $OLD $TARGET

log_pass "Changing or reading a symlink doesn't move its target"
