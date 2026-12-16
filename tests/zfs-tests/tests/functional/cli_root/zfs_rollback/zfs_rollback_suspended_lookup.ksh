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
. $STF_SUITE/tests/functional/cli_root/zfs_rollback/zfs_rollback_suspended.kshlib

#
# DESCRIPTION:
#	A lookup must not read zfsvfs->z_os before it takes the teardown
#	lock, because a rollback or receive of the mounted filesystem
#	replaces z_os.  zpl_lookup() read the objset's dataset on entry; for
#	a name of 256 bytes or more with longname=off it then read the
#	dataset's longname feature.
#
# STRATEGY:
#	1. Create a filesystem with longname=on, a file with a short name
#	   and one with a name longer than 255 bytes, snapshot it, and set
#	   longname=off (existing long names stay reachable).
#	2. Pause a rollback of the mounted filesystem at rollback:suspended.
#	3. Look up names that are not in the dentry cache: a missing name,
#	   the short name and the long name, and try to create a new long
#	   name.  (While the filesystem is suspended, a lookup may fail with
#	   EIO or wait for the rollback.)
#	4. Let the rollback go on.  Check that it succeeds, that every lookup
#	   finishes, that the create fails with ENAMETOOLONG, that the kernel
#	   reported no error, and that the names then resolve as before.
#

verify_runnable "global"

is_linux || log_unsupported "Linux-only test"
verify_inject_points

typeset fs=$TESTPOOL/$TESTFS/suspended_lookup
typeset mnt=$TESTDIR/suspended_lookup
typeset snap=$fs@s
typeset out=$TEST_BASE_DIR/suspended_lookup.$$
typeset long=$(printf 'l%.0s' {1..300})

function cleanup
{
	suspended_rollback_cleanup
	# A lookup that faulted stays blocked, so don't wait for it.
	datasetexists $fs && destroy_dataset $fs -r
	rm -f $out.*
}

# Run a command in the background, recording its exit status in $out.$1.
function bg_status # tag cmd...
{
	typeset tag=$1
	shift
	("$@" >/dev/null 2>$out.$tag.err; echo $? > $out.$tag) &
}

log_assert "A lookup does not read the objset of a suspended filesystem"
log_onexit cleanup

log_must zfs create -o longname=on -o mountpoint=$mnt $fs
log_must eval "echo short > $mnt/short"
log_must eval "echo long > $mnt/$long"
log_must zfs snapshot $snap
log_must zfs set longname=off $fs
log_must zpool sync $TESTPOOL

# Drop the unused dentries, so that the lookups below reach ZFS.
log_must eval "echo 2 > /proc/sys/vm/drop_caches"

suspended_mark_kmsg
suspended_rollback_start $TESTPOOL $snap

bg_status missing stat $mnt/missing
bg_status short stat $mnt/short
bg_status long stat $mnt/$long
bg_status create touch $mnt/${long}x

suspended_rollback_finish

for tag in missing short long create; do
	suspended_wait_file $out.$tag
	log_note "$tag: status $(cat $out.$tag 2>/dev/null) $(<$out.$tag.err)"
done
suspended_check_kmsg
for tag in missing short long create; do
	[[ -s $out.$tag ]] || log_fail "'$tag' did not finish after the rollback"
done
log_must test "$(<$out.create)" != 0
# glibc says "File name too long", musl "Filename too long".
log_must grep -Eqi 'file ?name too long' $out.create.err

# Once the rollback is done, every name resolves as it should.
log_mustnot stat $mnt/missing
log_must test "$(<$mnt/short)" = "short"
log_must test "$(<$mnt/$long)" = "long"
log_mustnot touch $mnt/${long}x

log_pass "A lookup does not read the objset of a suspended filesystem"
