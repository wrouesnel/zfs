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
. $STF_SUITE/include/blkdev.shlib

#
# DESCRIPTION:
# With feature@head_errlog an error log entry is named after the object,
# level, blkid and birth txg of its block, in a log per head dataset.  Files
# written in the same txg in two datasets get the same names.  Removing one
# dataset's entries, because its block was rewritten ('zpool status -v') or
# healed (corrective receive), must not remove the entries of the other
# dataset, whose blocks are still damaged.  A clone that shares the healed
# block loses its entries too.
#
# STRATEGY:
# 1. Create a pool on one file vdev and two pairs of datasets, sa and sb,
#    ra and rb, and write a file of the same size into each dataset of a
#    pair in one txg (checked by zdb: the same object number and block
#    births).
# 2. Snapshot ra and rb, save a send stream of ra@s, and clone ra@s as rac.
# 3. Damage every block of the four files on disk; a scrub logs them all.
#    Read rac's file, which logs its blocks in rac's log too.
# 4. 'zpool status -v': rewrite sa's file and run 'zpool status -v' twice.
#    sa's entries go, sb's must stay, and sb's file still fails to read.
# 5. Corrective receive: heal ra@s from the stream.  ra's and rac's entries
#    go, rb's must stay, and rb's file still fails to read while ra's reads.
# 6. A scrub finds exactly sb's and rb's damaged blocks.
#

verify_runnable "global"

TESTPOOL2=testpool_errname
VDEV=$TEST_BASE_DIR/vdev_errname
STREAM=$TEST_BASE_DIR/stream_errname
typeset -r NB=8		# blocks per file
typeset -r BS=65536
typeset failures=""

function cleanup
{
	destroy_pool $TESTPOOL2
	rm -f $VDEV $STREAM
	restore_tunable TXG_TIMEOUT || true
}

log_assert "Removing one dataset's error log entries keeps the same-named" \
    "entries of other datasets"
log_onexit cleanup

function data_errors
{
	typeset n=$(zpool status $TESTPOOL2 | \
	    sed -n 's/^errors: \([0-9][0-9]*\) data errors.*/\1/p')
	if [[ -z "$n" ]]; then
		zpool status $TESTPOOL2 | \
		    grep -q '^errors: No known data errors' && n=0
	fi
	echo ${n:--1}
}

function failed # message
{
	log_note "FAILED: $1"
	failures="$failures${failures:+; }$1"
}

# "object births" of a file: its object number and the physical births of
# its level 0 blocks.
function obj_births # dataset file
{
	typeset obj=$(ls -i $2 | awk '{print $1}')
	echo $obj $(zdb -ddddd $1 $obj | \
	    sed -n 's/.* L0 .* B=[0-9]*\/\([0-9]*\) .*/\1/p')
}

# Read every block of a file once; errors are logged for the dataset read.
function read_blocks # file
{
	typeset -i b
	for ((b = 0; b < NB; b++)); do
		dd if=$1 of=/dev/null bs=$BS skip=$b count=1 >/dev/null 2>&1
	done
}

log_must save_tunable TXG_TIMEOUT
log_must rm -f $VDEV $STREAM
log_must truncate -s $MINVDEVSIZE $VDEV
log_must zpool create -O compression=off -O recordsize=$BS $TESTPOOL2 $VDEV
log_must test "$(get_pool_prop feature@head_errlog $TESTPOOL2)" = "active"

#
# A file in each of two datasets, written in one txg, for each pair.  With a
# long txg timeout and no frees pending they share the open txg; check that
# they did (the same object number and block births), and try again if a
# sync came between.
#
function write_pair # dataset1 dataset2
{
	typeset try d b ref
	typeset -i same
	for try in 1 2 3; do
		log_must zfs create $TESTPOOL2/$1
		log_must zfs create $TESTPOOL2/$2
		log_must zpool wait -t free $TESTPOOL2
		for d in $1 $2; do
			log_must dd if=/dev/urandom of=/$TESTPOOL2/$d/f bs=$BS \
			    count=$NB
		done
		log_must zpool sync $TESTPOOL2
		ref=$(obj_births $TESTPOOL2/$1 /$TESTPOOL2/$1/f)
		b=$(obj_births $TESTPOOL2/$2 /$TESTPOOL2/$2/f)
		log_note "$1/f: object and block births: $ref; $2/f: $b"
		same=1
		[[ "$b" == "$ref" && $(echo $ref | wc -w) -eq $((NB + 1)) && \
		    $(echo ${ref#* } | tr ' ' '\n' | sort -u | wc -l) -eq 1 ]] || \
		    same=0
		((same == 1)) && return 0
		log_must zfs destroy $TESTPOOL2/$1
		log_must zfs destroy $TESTPOOL2/$2
	done
	log_fail "setup: the files of $1 and $2 were not written in one txg"
}

log_must set_tunable64 TXG_TIMEOUT 600
write_pair sa sb
write_pair ra rb
log_must restore_tunable TXG_TIMEOUT

log_must zfs snapshot $TESTPOOL2/ra@s
log_must zfs snapshot $TESTPOOL2/rb@s
log_must eval "zfs send $TESTPOOL2/ra@s > $STREAM"
log_must zfs clone $TESTPOOL2/ra@s $TESTPOOL2/rac

for d in sa sb ra rb; do
	corrupt_blocks_at_level /$TESTPOOL2/$d/f 0
done
log_must zpool export $TESTPOOL2
log_must zpool import -d $TEST_BASE_DIR $TESTPOOL2
log_must zpool scrub -w $TESTPOOL2
typeset -i n=$(data_errors)
log_note "a scrub logged $n errors"
((n == 4 * NB)) || log_fail "setup: $n errors logged, expected $((4 * NB))"
read_blocks /$TESTPOOL2/rac/f
log_must zpool sync $TESTPOOL2
log_must zpool sync $TESTPOOL2
typeset -i nrac=$(($(data_errors) - n))
log_note "reading rac's file logged $nrac errors in rac's log"
((nrac > 0)) || log_fail "setup: reading rac's file logged no errors"
n=$((n + nrac))

#
# 'zpool status -v' drops sa's entries once its file is rewritten; sb's
# entries name its damaged blocks and must stay.
#
log_must dd if=/dev/urandom of=/$TESTPOOL2/sa/f bs=$BS count=$NB conv=notrunc
log_must zpool sync $TESTPOOL2
for i in 1 2; do
	log_must eval "zpool status -v $TESTPOOL2 > /dev/null"
	log_must zpool sync $TESTPOOL2
	log_must zpool sync $TESTPOOL2
done
typeset -i got=$(data_errors)
log_note "zpool status -v after sa's rewrite: $got errors," \
    "expected $((n - NB))"
((got == n - NB)) || \
    failed "zpool status -v: $got errors left, expected $((n - NB)) (sb's kept)"
zpool status -v $TESTPOOL2 | grep -q "/$TESTPOOL2/sb/f" || \
    failed "zpool status -v: sb's damaged file is no longer listed"
log_mustnot eval "cat /$TESTPOOL2/sb/f > /dev/null"
n=$got

#
# A corrective receive heals ra@s (and with it ra's and rac's file); rb's
# entries name its damaged blocks and must stay.
#
log_must zinject -a
log_must eval "zfs recv -c $TESTPOOL2/ra@s < $STREAM"
log_must zpool sync $TESTPOOL2
log_must zpool sync $TESTPOOL2
got=$(data_errors)
typeset -i want=$((n - NB - nrac))
log_note "corrective receive of ra@s: $got errors (expected $want)"
((got == want)) || \
    failed "corrective receive: $got errors left, expected $want (rb's kept)"
zpool status -v $TESTPOOL2 | grep -q "/$TESTPOOL2/rb/f" || \
    failed "corrective receive: rb's damaged file is no longer listed"
zpool status -v $TESTPOOL2 | grep -q "/$TESTPOOL2/rac/f" && \
    failed "corrective receive: rac's healed file is still listed"
log_must eval "cat /$TESTPOOL2/ra/f > /dev/null"
log_mustnot eval "cat /$TESTPOOL2/rb/f > /dev/null"

#
# The blocks still damaged are exactly sb's and rb's.
#
log_must zpool scrub -w $TESTPOOL2
got=$(data_errors)
log_note "a scrub found $got errors"
((got == 2 * NB)) || failed "scrub: $got errors, expected $((2 * NB))"

[[ -z "$failures" ]] || log_fail "$failures"
log_pass "Removing one dataset's error log entries keeps the same-named" \
    "entries of other datasets"
