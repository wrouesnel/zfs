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

. $STF_SUITE/include/libtest.shlib

#
# DESCRIPTION:
# Boot loaders read system attributes at fixed offsets, without looking up
# the SA layout: GRUB and the FreeBSD and illumos loaders expect a file's
# or directory's mode, size and parent in the first 128 bytes after the SA
# header, and a symlink's target 160 bytes after it.  The directory entry
# cookie (SA_ZPL_PARENT_COOKIE) must not move any of them.  The kernel looks
# up the layout, so readlink(2) and stat(2) can't show that.
#
# STRATEGY:
# 1. Create a pool without project_quota, whose objects have no project ID
#    (which has a fixed offset of its own, in front of the target's).
# 2. Create a file, a directory, a FIFO, a socket, a device node (where
#    mknod works) and symlinks, and rename, link and exchange symlinks.
# 3. Read each object's dnode from the pool with zdb -R, and check the
#    values at the offsets where boot loaders read them.
# 4. Check that the symlinks have no cookie, and the others a valid one.
#

verify_runnable "global"

typeset tmp=$TEST_BASE_DIR/exportfs_cookie_layout
typeset pool=${TESTPOOL}_layout

function cleanup
{
	poolexists $pool && destroy_pool $pool
	rm -rf $tmp
}

log_assert "The cookie doesn't move the attributes that boot loaders read"
log_onexit cleanup

log_must mkdir -p $tmp
log_must truncate -s $MINVDEVSIZE $tmp/vdev
# xattr=dir: a SELinux label takes 8 bytes, so it leaves the targets in place
log_must zpool create -o feature@project_quota=disabled -O xattr=dir \
    -O mountpoint=none $pool $tmp/vdev
log_must zfs create -o mountpoint=$tmp/mnt $pool/fs
log_must cd $tmp/mnt

log_must mkdir dir
log_must eval "echo data >file"
log_must mkfifo fifo
log_must python3 -c 'import socket
socket.socket(socket.AF_UNIX).bind("sock")'
mknod dev c 1 3 2>/dev/null || log_note "no device nodes here, not checked"

log_must ln -s dir/vmlinuz-1 symlink
log_must ln -s "$(printf 'dir/%.0s' {1..20})vmlinuz-1" symlink-long
log_must ln -s dir/renamed tmp1
log_must mv tmp1 symlink-renamed
log_must ln -s dir/moved tmp2
log_must mv tmp2 dir/symlink-moved
log_must ln -s dir/replaced symlink-over
log_must ln -s dir/over tmp3
log_must mv -f tmp3 symlink-over
log_must ln -s dir/linked symlink-linked
log_must ln -P symlink-linked symlink-link2
log_must ln -s dir/x1 symlink-x1
log_must ln -s dir/x2 symlink-x2
typeset -i osrel=0
is_freebsd && osrel=$(uname -K)
# FreeBSD has AT_RENAME_EXCHANGE since 1600019, and stable/15 since 1501501
if is_linux || ((osrel >= 1600019 || (osrel >= 1501501 && osrel < 1600000)))
then
	log_must renameat2 -x symlink-x1 symlink-x2
else
	log_note "no AT_RENAME_EXCHANGE, exchanged symlinks not checked"
fi
log_must cd /
log_must sync_pool $pool

log_must python3 - $pool/fs $tmp/mnt <<'PY'
import os, re, stat, struct, subprocess, sys

ds, mnt = sys.argv[1:3]
pool = ds.split("/")[0]

def zdb(*args):
    return subprocess.run(("zdb",) + args, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL).stdout

# offset in the meta-dnode -> DVA, logical and physical size of its blocks
blocks = {}
for m in re.finditer(r"^\s*([0-9a-f]+)\s+L0\s+(\d+:[0-9a-f]+):[0-9a-f]+\s.*?"
                     r"\b([0-9a-f]+)L/([0-9a-f]+)P",
                     zdb("-ddddd", ds, "0").decode(errors="replace"), re.M):
    blocks.setdefault(int(m.group(1), 16), m.groups()[1:])

def attrs(obj):
    # the object's system attributes: its bonus buffer after the SA header
    size = int(blocks[0][1], 16)
    off = obj * 512
    dva, lsize, psize = blocks[off // size * size]
    raw = zdb("-R", pool, "%s:%s/%s:dr" % (dva, lsize, psize))
    dn = raw[off % size:off % size + 512]
    nblkptr, bonuslen = dn[3], struct.unpack_from("=H", dn, 10)[0]
    bonus = dn[64 + 128 * nblkptr:64 + 128 * nblkptr + bonuslen]
    magic, info = struct.unpack_from("=IH", bonus)
    if magic != 0x2F505A:
        sys.exit("FAIL: object %d: no SA header (%x)" % (obj, magic))
    return bonus[(info >> 10) << 3:]

fails = n = 0
def check(p, what, got, want):
    global fails, n
    n += 1
    print("%s: %s: %s is %r%s" % ("ok" if got == want else "FAIL", p, what,
          got, "" if got == want else ", expected %r" % want))
    fails += got != want

for top, dirs, files in os.walk(mnt):
    for name in dirs + files:
        p = os.path.join(top, name)
        rel = os.path.relpath(p, mnt)
        st = os.lstat(p)
        a = attrs(st.st_ino)
        u64 = lambda off: struct.unpack_from("=Q", a, off)[0]
        check(rel, "mode at 0", u64(0) & 0xffff, st.st_mode)
        check(rel, "size at 8", u64(8), st.st_size)
        check(rel, "links at 120", u64(120), st.st_nlink)
        islink = stat.S_ISLNK(st.st_mode)
        if st.st_nlink == 1 or not islink:
            check(rel, "parent at 40", u64(40), os.lstat(top).st_ino)
        if islink:
            t = os.readlink(p).encode()
            check(rel, "target at 160", a[160:160 + len(t)], t)
        out = zdb("-ddddd", ds, str(st.st_ino)).decode(errors="replace")
        m = re.search(r"^\tcookie\t(?:[0-9a-f]+ )?(\w+)$", out, re.M)
        check(rel, "cookie", m.group(1) if m else None,
              None if islink else "valid")
print("%d checks, %d failures" % (n, fails))
sys.exit(1 if fails or n < 60 else 0)
PY

log_pass "The cookie doesn't move the attributes that boot loaders read"
