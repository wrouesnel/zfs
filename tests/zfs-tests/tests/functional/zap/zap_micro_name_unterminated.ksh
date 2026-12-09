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
# A micro ZAP entry holds its name in a fixed MZAP_NAME_LEN (50) byte
# field, NUL-terminated, and every user of the name treats it as a C
# string.  A damaged or crafted entry whose name fills the field with no
# NUL would be read past the entry, or past the end of the block for the
# last entry.  Loading such a micro ZAP must fail with EIO, leaving the
# rest of the pool usable, and zdb must not crash on it.
#
# STRATEGY:
# 1. Create directory "bad" holding "first" and a 49-byte name (the
#    longest a micro ZAP entry holds), and directory "good" with two
#    files.  Check "bad" is a micro ZAP.
# 2. Send the file system, overwrite the NUL that ends the 49-byte name
#    in the stream with 'X' (recomputing the stream checksums), and
#    receive the result, so the received "bad" has an entry with no NUL.
#    The next chunk is empty, so a name read past the entry ends after
#    the 50 bytes of the field: the 49-byte name followed by 'X'.
# 3. Export and import the pool, so the directory is loaded from disk.
# 4. Check listing "bad", looking up a name in it and creating a file in
#    it fail with EIO, that no listing returns the 50-byte name, and that
#    zfs_dbgmsg names the directory and the entry.
# 5. Check "good" and the root directory still work, zdb dumps the file
#    system, the pool reports no errors, and the file system can be
#    destroyed.
#

verify_runnable "global"

function cleanup
{
	poolexists $TESTPOOL && destroy_pool $TESTPOOL
	[[ -n $orig_dbgmsg ]] &&
	    set_tunable32 DBGMSG_ENABLE $orig_dbgmsg >/dev/null 2>&1
	rm -f $vdev $stream $crafted $out
	[[ -d $vdir ]] && rmdir $vdir
}

# Check that a system call fails with EIO: list (readdir), stat, or
# create.  The errno is checked, not a tool's message: busybox words EIO
# "I/O error", and the ls of FreeBSD 14.4 and older exits 0 with an
# empty listing when readdir fails (FreeBSD PR 287451).
function must_eio
{
	typeset op=$1 path=$2

	log_must python3 -c '
import errno, os, sys
op, path = sys.argv[1], sys.argv[2]
try:
    if op == "list":
        r = os.listdir(path)
    elif op == "stat":
        r = os.stat(path)
    else:
        r = os.close(os.open(path, os.O_WRONLY | os.O_CREAT, 0o644))
except OSError as e:
    if e.errno == errno.EIO:
        print("%s %s: EIO as expected" % (op, path))
        sys.exit(0)
    sys.exit("%s %s: %s, not EIO" % (op, path, os.strerror(e.errno)))
sys.exit("%s %s succeeded: %r" % (op, path, r))
' $op $path
}

function load_logged
{
	kstat dbgmsg | grep -q "can't load micro ZAP object $obj: entry 1 \
name is not NUL-terminated"
}

log_assert "A micro ZAP entry name without a NUL fails the load with EIO"
log_onexit cleanup

typeset vdir=$TEST_BASE_DIR/zap_micro_name.$$
typeset vdev=$vdir/vdev
typeset stream=$TEST_BASE_DIR/zap_micro_name.$$.zsend
typeset crafted=$TEST_BASE_DIR/zap_micro_name.$$.crafted.zsend
typeset out=$TEST_BASE_DIR/zap_micro_name.$$.out
typeset gen=$STF_SUITE/tests/functional/zap/zap_micro_name_unterminated.py

# 49 bytes, and the 50 the damaged entry's name reads as without a NUL.
typeset name=$(printf "%049d" 0 | tr 0 n)
typeset long="${name}X"

orig_dbgmsg=$(get_tunable DBGMSG_ENABLE) ||
    log_fail "cannot read DBGMSG_ENABLE"
log_must set_tunable32 DBGMSG_ENABLE 1

log_must mkdir $vdir
log_must truncate -s $MINVDEVSIZE $vdev
log_must zpool create -f $TESTPOOL $vdev
log_must zfs create $TESTPOOL/src
typeset src=$(get_prop mountpoint $TESTPOOL/src)
log_must mkdir $src/good $src/bad
log_must touch $src/good/a $src/good/b
# "first" takes chunk 0, so the 49-byte name takes chunk 1, before an
# empty chunk 2.
log_must touch $src/bad/first
log_must touch $src/bad/$name
log_must sync_pool $TESTPOOL
typeset obj=$(ls -di $src/bad | awk '{print $1}')
log_must eval "zdb -dddd $TESTPOOL/src $obj >$out 2>&1"
log_must grep -q "microzap:" $out

log_must zfs snapshot $TESTPOOL/src@snap
log_must eval "zfs send $TESTPOOL/src@snap >$stream"
log_must python3 $gen $stream $crafted $name
log_must eval "zfs receive $TESTPOOL/dst <$crafted"
log_must zfs destroy -r $TESTPOOL/src

log_must zpool export $TESTPOOL
log_must zpool import -d $vdir $TESTPOOL
typeset dst=$(get_prop mountpoint $TESTPOOL/dst)
[[ $(ls -di $dst/bad | awk '{print $1}') == $obj ]] ||
    log_fail "received bad is not object $obj"

typeset list=$(ls -1 $dst/bad 2>&1)
[[ $list == *"$long"* ]] && log_fail "readdir returned the 50-byte name: $list"
must_eio list $dst/bad
must_eio stat $dst/bad/first
must_eio stat $dst/bad/$long
must_eio create $dst/bad/new
log_must load_logged

# The rest of the pool works.
[[ $(ls $dst/good | tr '\n' ' ') == "a b " ]] ||
    log_fail "good lists: $(ls $dst/good)"
[[ $(ls $dst | tr '\n' ' ') == "bad good " ]] ||
    log_fail "root lists: $(ls $dst)"
log_must touch $dst/good/c
log_must rm $dst/good/a

# zdb must dump the file system without crashing or returning the name.
log_must eval "zdb -dddd $TESTPOOL/dst >$out 2>&1"
grep -q "$long" $out && log_fail "zdb returned the 50-byte name"

log_must check_pool_status $TESTPOOL "errors" "No known data errors"
log_must zfs destroy -r $TESTPOOL/dst
log_must zpool export $TESTPOOL
log_must zpool import -d $vdir $TESTPOOL
log_must check_pool_status $TESTPOOL "errors" "No known data errors"

log_pass "A micro ZAP entry name without a NUL fails the load with EIO"
