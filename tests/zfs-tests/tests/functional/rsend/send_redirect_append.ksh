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
. $STF_SUITE/tests/functional/rsend/rsend.kshlib

#
# Description:
# A real "zfs send" with stdout redirected to a regular file writes the
# same stream as with stdout a pipe, whether the file is opened for
# appending or not, through every send entry point.
#
# Strategy:
# 1. Create a filesystem of random data (so that the streams are larger
#    than the quota below and a 1 MB prefix is a partial stream) with
#    two snapshots, a redaction bookmark and a partially received copy
#    with a resume token.
# 2. For a full send, an incremental send, a replication (-R) send, a
#    resumed (-t) send and a redacted send: write the stream through a
#    pipe for reference, then append it with ">>" to a file that already
#    holds a header.  Check the exit status, that the header is intact
#    and the stream after it is byte for byte the reference, and that
#    zfs receive accepts it.
# 3. Write a header, a stream and a trailer to one file with ">" and
#    check that all three land in order.
# 4. On Linux, send into a file on a dataset whose quota is smaller
#    than the stream, and check that zfs send exits 1 with an error that
#    names the quota.
#
# On Linux, lzc_send_wrapper() relays the stream to a non-pipe stdout
# through a pipe and splice().  splice() fails with EINVAL on an
# O_APPEND file, and on any write error the relay closed the pipe, so
# the send died of SIGPIPE without writing or printing anything.
#

verify_runnable "both"

typeset fs=$POOL/redirect
typeset outfs=$POOL/redirect_out
typeset smallfs=$POOL/redirect_small
typeset recvfs=$POOL2/redirect_recv
typeset partfs=$POOL2/redirect_part
typeset dir out ref err

function cleanup
{
	destroy_dataset $recvfs -r
	destroy_dataset $partfs -r
	destroy_dataset $fs -R
	destroy_dataset $outfs
	destroy_dataset $smallfs
}

#
# check_append NAME RECVARGS SENDARGS...: "zfs send SENDARGS >>file"
# must append exactly the stream "zfs send SENDARGS | cat" writes, and
# exit 0.  RECVARGS is how to receive it ("-" for no receive).
#
function check_append
{
	typeset name=$1 recvargs=$2
	shift 2
	typeset -i rc hdr want got

	log_must eval "zfs send $* | cat >$ref"
	echo "header for $name" >$out
	hdr=$(stat_size $out)

	zfs send "$@" >>$out 2>$err
	rc=$?
	got=$(stat_size $out)
	want=$((hdr + $(stat_size $ref)))
	if (( rc != 0 )); then
		log_note "stderr: $(cat $err)"
		log_fail "$name: zfs send $* >>file exited $rc ($got bytes)"
	fi
	(( got == want )) || \
	    log_fail "$name: appended file is $got bytes, expected $want"
	log_must eval "head -n 1 $out | grep -qx 'header for $name'"
	log_must eval "tail -c +$((hdr + 1)) $out | cmp -s - $ref"
	if [[ $recvargs != "-" ]]; then
		log_must eval "tail -c +$((hdr + 1)) $out | zfs receive $recvargs"
	fi
}

log_assert "zfs send to a regular file writes the stream a pipe gets"
log_onexit cleanup

log_must zfs create $outfs
dir=$(get_prop mountpoint $outfs)
out=$dir/out
ref=$dir/ref
err=$dir/err

log_must zfs create $fs
log_must dd if=/dev/urandom of=/$fs/file1 bs=1024k count=4
log_must dd if=/dev/urandom of=/$fs/file2 bs=1024k count=1
log_must zfs snapshot $fs@a
log_must dd if=/dev/urandom of=/$fs/file3 bs=1024k count=2
log_must zfs snapshot $fs@b
log_must zfs clone $fs@b $fs-clone
log_must rm $(get_prop mountpoint $fs-clone)/file2
log_must zfs snapshot $fs-clone@r
log_must zfs redact $fs@b book $fs-clone@r

# zfs_send_one(): a full and an incremental stream.
check_append full "-F $recvfs" $fs@a
check_append incremental "$recvfs" -i @a $fs@b
log_must directory_diff /$fs $(get_prop mountpoint $recvfs)
log_must destroy_dataset $recvfs -r

# zfs_send(): a replication stream.
check_append replication "-F $recvfs" -R $fs@b
log_must directory_diff /$fs $(get_prop mountpoint $recvfs)
log_must destroy_dataset $recvfs -r

# zfs_send_one() through lzc_send_redacted(): a redacted stream.
check_append redacted "$recvfs" --redact book $fs@b
log_must destroy_dataset $recvfs -r

# zfs_send_resume(): a resumed stream.
log_must eval "zfs send $fs@a | cat >$out"
log_must eval "head -c 1000000 $out >$ref"
log_mustnot eval "zfs receive -s $partfs <$ref"
typeset token=$(get_prop receive_resume_token $partfs)
[[ -n $token && $token != "-" ]] || log_fail "no resume token on $partfs"
check_append resume "-s $partfs" -t $token
[[ $(get_prop receive_resume_token $partfs) == "-" ]] || \
    log_fail "$partfs still has a resume token"
log_must directory_diff /$fs/.zfs/snapshot/a $(get_prop mountpoint $partfs)

# Header, stream and trailer through one ">" redirection.
log_must eval "zfs send $fs@a | cat >$ref"
log_must eval "{ echo header; zfs send $fs@a; echo trailer; } >$out"
typeset -i want=$((7 + $(stat_size $ref) + 8))
typeset -i got=$(stat_size $out)
(( got == want )) || log_fail "header+stream+trailer is $got bytes, not $want"
log_must eval "head -c 7 $out | grep -qx header"
log_must eval "tail -c +8 $out | head -c $(stat_size $ref) | cmp -s - $ref"
log_must eval "tail -c 8 $out | grep -qx trailer"

# A destination that fills up: exit 1 with a message, not a signal.
# Linux only: this checks the relay's error path.  Where the kernel
# writes to the file itself (FreeBSD), the quota error is the kernel's,
# which rsend/send_write_error covers.
if is_linux; then
	log_must zfs create -o quota=1m $smallfs
	zfs send $fs@a >$(get_prop mountpoint $smallfs)/out 2>$err
	typeset -i rc=$?
	log_note "stderr: $(cat $err)"
	(( rc == 1 )) || \
	    log_fail "zfs send to a full file system exited $rc, not 1"
	grep -qi quota $err || \
	    log_fail "zfs send to a full file system did not report the quota"
fi

log_pass "zfs send to a regular file writes the stream a pipe gets"
