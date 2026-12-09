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
# Description:
# Verify that zfs send -R -X warns on stderr about every exclude that
# matches no dataset being sent (a relative name, a nonexistent name, or a
# dataset outside the send root), still excludes the excludes that match,
# and still sends everything else and exits 0.
#
# Strategy:
# 1. Create a hierarchy under $sendfs and snapshot it recursively.
# 2. For each case, send with -R -X, capturing stdout and stderr apart.
# 3. Check the exit status, the exact stderr text and the received
#    datasets.
#

verify_runnable "both"

sendfs=$POOL/sendfs
recvfs=$POOL2/recvfs
stream=$BACKDIR/stream-x3
errfile=$BACKDIR/stderr-x3
expfile=$BACKDIR/expected-x3

function cleanup
{
	rm -f $stream $errfile $expfile
	datasetexists $sendfs && destroy_dataset $sendfs -rf
	datasetexists $recvfs && destroy_dataset $recvfs -rf
}

function warning
{
	echo "WARNING: -X $1: matches no dataset being sent; nothing excluded"
}

#
# send_check <expected warnings, one per line, or ""> <-X arguments...>
# Sends $sendfs@A with the given excludes, checks exit status 0 and the
# exact stderr, then receives the stream into a fresh $recvfs.
#
function send_check
{
	typeset expected="$1"
	shift

	if [[ -n "$expected" ]]; then
		print -r -- "$expected" > $expfile
	else
		: > $expfile
	fi

	zfs send -R "$@" $sendfs@A > $stream 2> $errfile
	typeset rv=$?
	log_note "zfs send -R $* $sendfs@A: exit $rv"
	cat $errfile
	(( rv == 0 )) || log_fail "zfs send -R $* exited $rv, expected 0"
	log_must diff -u $expfile $errfile

	datasetexists $recvfs && destroy_dataset $recvfs -rf
	log_must zfs create $recvfs
	log_must eval "zfs recv -dFu $recvfs < $stream"
}

#
# check_sent <dataset suffixes that must be present> -- <must be absent>
#
function check_sent
{
	typeset ds
	typeset present=true

	for ds in "$@"; do
		if [[ "$ds" == "--" ]]; then
			present=false
			continue
		fi
		if $present; then
			log_must datasetexists $recvfs/sendfs/$ds
		else
			log_mustnot datasetexists $recvfs/sendfs/$ds
		fi
	done
}

log_assert "zfs send -R -X warns about excludes that match nothing"
log_onexit cleanup

log_must zfs create $sendfs
log_must zfs create $sendfs/ds1
log_must zfs create $sendfs/ds1/sub1
log_must zfs create $sendfs/ds1/sub1/sub2
log_must zfs create $sendfs/ds2
log_must zfs create $sendfs/ds2/sub1
log_must zfs create $sendfs/ds2/sub1/sub3
log_must zfs create $recvfs
log_must zfs snapshot -r $sendfs@A

all="ds1 ds1/sub1 ds1/sub1/sub2 ds2 ds2/sub1 ds2/sub1/sub3"

# A relative name matches nothing: warn and send everything.
send_check "$(warning ds1/sub1)" -X ds1/sub1
check_sent $all

# A nonexistent name matches nothing: warn and send everything.
send_check "$(warning $sendfs/nonexistent)" --exclude $sendfs/nonexistent
check_sent $all

# Matched and unmatched excludes mixed: one warning for each unmatched
# name, in command-line order; the matched ones are still excluded.
# $recvfs exists but lies outside the send root.
send_check "$(warning ds2/sub1)
$(warning $recvfs)
$(warning $sendfs/ds3)" \
    -X $sendfs/ds1/sub1,ds2/sub1 -X $recvfs \
    --exclude $sendfs/ds2/sub1/sub3,$sendfs/ds3
check_sent ds1 ds2 ds2/sub1 -- ds1/sub1 ds1/sub1/sub2 ds2/sub1/sub3

# Only matching excludes, including one nested under another exclude and
# a duplicate: no warning at all.
send_check "" -X $sendfs/ds1 -X $sendfs/ds1/sub1 -X $sendfs/ds2/sub1 \
    -X $sendfs/ds2/sub1
check_sent ds2 -- ds1 ds1/sub1 ds1/sub1/sub2 ds2/sub1 ds2/sub1/sub3

log_pass "zfs send -R -X warns about excludes that match nothing"
