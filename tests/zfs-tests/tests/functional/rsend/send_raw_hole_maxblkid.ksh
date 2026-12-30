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

. $STF_SUITE/tests/functional/rsend/rsend.kshlib

#
# DESCRIPTION:
# A file whose last block was written with zeros and compressed away keeps
# its maxblkid, although it is one hole.  A raw send stream carries that
# maxblkid in the OBJECT record.  If the hole's block pointer covers more
# than a file offset can address, the FREE record that follows is one for
# the whole object (offset 0, length DMU_OBJECT_END).  The receiver must
# still keep the maxblkid of the OBJECT record: the MAC of the dnode block
# covers it, and with another value the received filesystem can't be
# mounted.
#
# With 128K records and indirect blocks, a file needs a block at 128P
# (blkid 2^40, 6 levels) for that.
#
# STRATEGY:
# 1. In an encrypted filesystem, write a block of zeros at 128P to one
#    file, a block of data at 128P to a second one, and data to a third.
# 2. Take a snapshot, overwrite the second file's block with zeros and
#    take another snapshot, so both a full and an incremental stream free
#    a whole object that has a maxblkid.
# 3. Raw send both snapshots, and check that the streams have such a FREE
#    record.  After each receive, load the key and mount the received
#    filesystem.
# 4. Verify that each file has the same size, maxblkid and last block as
#    its source, then unmount and unload the key for the next receive.
#

verify_runnable "both"

typeset src=$TESTPOOL/$TESTFS2
typeset dst=$TESTPOOL/recv
typeset keyfile=/$TESTPOOL/pkey
typeset stream=/$TESTPOOL/sendfile
typeset -li far=$((1 << 40))	# blkid of the block at 128P

function cleanup
{
	datasetexists $src && destroy_dataset $src -r
	datasetexists $dst && destroy_dataset $dst -r
	rm -f $keyfile $stream $stream.src $stream.dst
}

function maxblkid # dataset object
{
	zdb -dddd $1 $2 | awk '/dnode maxblkid:/ { print $3 }'
}

#
# Check that $stream frees all of a file, then receive it, mount $dst and
# compare its files with the source.
#
function receive_and_check # snapshot file
{
	typeset obj=$(get_objnum /$src/$2)

	# 2^64 - 1, DMU_OBJECT_END, is printed as -1
	log_must eval "zstream dump -v < $stream | grep -q \
	    '^FREE object = $obj offset = 0 length = -1\$'"

	# -F: mounting the previous snapshot may have modified $dst
	log_must eval "zfs recv -uF $dst < $stream"
	log_must eval "zfs load-key $dst < $keyfile"
	log_must zfs mount $dst

	for f in hole late data; do
		obj=$(get_objnum /$src/$f)
		typeset want=$(maxblkid $src $obj)
		typeset got=$(maxblkid $dst $obj)
		log_note "$1: $f: maxblkid $want, received $got"
		[[ -n "$want" && "$want" == "$got" ]] || log_fail \
		    "$1: $f: maxblkid '$got' received, expected '$want'"
		log_must test $(stat_size /$src/$f) -eq $(stat_size /$dst/$f)
		log_must dd if=/$src/$f of=$stream.src bs=128k count=1 \
		    skip=$want
		log_must dd if=/$dst/$f of=$stream.dst bs=128k count=1 \
		    skip=$want
		log_must cmp $stream.src $stream.dst
	done

	log_must zfs unmount $dst
	log_must zfs unload-key $dst
}

log_assert "A raw receive keeps the maxblkid of a file that is one hole"
log_onexit cleanup

log_must eval "echo 'password' > $keyfile"
log_must zfs create -o encryption=on -o keyformat=passphrase \
    -o keylocation=file://$keyfile -o recordsize=128k -o compression=on $src

log_must dd if=/dev/zero of=/$src/hole bs=128k count=1 seek=$far
log_must dd if=/dev/urandom of=/$src/late bs=128k count=1 seek=$far
log_must dd if=/dev/urandom of=/$src/data bs=128k count=4
log_must sync_pool $TESTPOOL

log_must zfs snapshot $src@snap1
log_must eval "zfs send -w $src@snap1 > $stream"
receive_and_check snap1 hole

log_must dd if=/dev/zero of=/$src/late bs=128k count=1 seek=$far \
    conv=notrunc
log_must sync_pool $TESTPOOL

log_must zfs snapshot $src@snap2
log_must eval "zfs send -w -i @snap1 $src@snap2 > $stream"
receive_and_check snap2 late

log_pass "A raw receive keeps the maxblkid of a file that is one hole"
