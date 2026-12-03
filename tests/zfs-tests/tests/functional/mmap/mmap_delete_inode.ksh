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
# With zfs_delete_inode=1, data written to a file through a shared
# mapping must survive the reclaim of the file's dentry and inode while
# its pages are still dirty.
#
# STRATEGY:
# 1. Set zfs_delete_inode=1 and stop periodic page writeback, so the
#    pages stay dirty until we reclaim.
# 2. Write files through MAP_SHARED mappings, then munmap and close
#    them. Also write one file with write(2), as a control.
# 3. Reclaim dentries (drop_caches=2); this drops the last inode
#    reference while the mapped files' pages are still dirty.
# 4. Verify size and content right away, after a sync, and after an
#    export/import of the pool.
# 5. Verify that, once the pages are clean, reclaiming the inodes
#    again keeps the data.
#

verify_runnable "global"

if ! is_linux; then
	log_unsupported "zfs_delete_inode and drop_caches are Linux-only"
fi

typeset -i NFILES=4
typeset -i FSIZE=1048576
typeset REF=$TEST_BASE_DIR/mmap_delete_inode.ref

function cleanup
{
	restore_tunable DELETE_INODE
	log_must eval "echo $saved_wb > /proc/sys/vm/dirty_writeback_centisecs"
	log_must eval "echo $saved_exp > /proc/sys/vm/dirty_expire_centisecs"
	rm -f $REF $TESTDIR/mmap.* $TESTDIR/write.0
}

function verify_files # label
{
	typeset f
	for f in $TESTDIR/mmap.* $TESTDIR/write.0; do
		typeset -i sz=$(stat_size $f)
		(( sz == FSIZE )) || \
		    log_fail "$1: $f has size $sz, expected $FSIZE"
		cmp -s $REF $f || \
		    log_fail "$1: $f lost data: $(cmp -l $REF $f | wc -l)" \
		    "of $FSIZE bytes differ"
	done
	log_note "$1: all files intact"
}

log_assert "mmap writes survive inode reclaim with zfs_delete_inode=1"
log_onexit cleanup

read -r saved_wb < /proc/sys/vm/dirty_writeback_centisecs
read -r saved_exp < /proc/sys/vm/dirty_expire_centisecs
log_must save_tunable DELETE_INODE
log_must set_tunable32 DELETE_INODE 1
log_must eval "echo 0 > /proc/sys/vm/dirty_writeback_centisecs"
log_must eval "echo 360000 > /proc/sys/vm/dirty_expire_centisecs"

log_must python3 - $REF $TESTDIR $NFILES $FSIZE <<'EOF'
import mmap, os, sys
ref, d = sys.argv[1], sys.argv[2]
n, sz = int(sys.argv[3]), int(sys.argv[4])
data = (bytes(range(1, 252)) * (sz // 251 + 1))[:sz]
with open(ref, "wb") as f:
    f.write(data)
for i in range(n):
    fd = os.open("%s/mmap.%d" % (d, i), os.O_RDWR | os.O_CREAT, 0o644)
    os.ftruncate(fd, len(data))
    m = mmap.mmap(fd, len(data), mmap.MAP_SHARED,
        mmap.PROT_READ | mmap.PROT_WRITE)
    m[:] = data
    m.close()
    os.close(fd)
fd = os.open("%s/write.0" % d, os.O_WRONLY | os.O_CREAT, 0o644)
os.write(fd, data)
os.close(fd)
EOF

# Drop the dentries, and with them the last inode references.
log_must eval "echo 2 > /proc/sys/vm/drop_caches"
verify_files "after dentry reclaim"

log_must sync_pool $TESTPOOL
verify_files "after sync"

log_must zpool export $TESTPOOL
log_must zpool import $TESTPOOL
verify_files "after export/import"

# Pages are clean now; reclaiming again must keep the data.
log_must eval "echo 2 > /proc/sys/vm/drop_caches"
verify_files "after second reclaim"

log_pass "mmap writes survive inode reclaim with zfs_delete_inode=1"
