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
#	'zfs send -v', '-nv' and '-Pv' of a filesystem or volume (not a
#	snapshot) estimate the stream size and send it, like a verbose send
#	of a snapshot, instead of failing with "Invalid argument".
#
# STRATEGY:
#	1. Create an unmounted filesystem, a volume and an unmounted
#	   encrypted filesystem, each with data.
#	2. For each, 'zfs send -nv' and '-nvP' must succeed and print the
#	   estimate; the estimate must equal that of a snapshot of the
#	   unchanged dataset.
#	3. 'zfs send -v' and '-Pv' must succeed, print the estimate on
#	   stderr, and write a stream that receives to the same data.
#	   The encrypted filesystem is sent raw (-w), with its key loaded
#	   and unloaded.
#	4. A verbose send of a mounted filesystem, and a verbose non-raw
#	   send of an encrypted filesystem with its key unloaded, fail with
#	   the same error as the non-verbose send, not "Invalid argument",
#	   and succeed once the dataset is unmounted or the key is loaded.
#

verify_runnable "global"

typeset fs=$TESTPOOL/sendv_fs
typeset vol=$TESTPOOL/sendv_vol
typeset enc=$TESTPOOL/sendv_enc
typeset recv=$TESTPOOL/sendv_recv
typeset passphrase="password"
typeset stream=$TEST_BASE_DIR/sendv.$$.stream
typeset out=$TEST_BASE_DIR/sendv.$$.out
typeset err=$TEST_BASE_DIR/sendv.$$.err

function cleanup
{
	for ds in $fs $vol $enc $recv; do
		datasetexists $ds && destroy_dataset $ds -r
	done
	rm -f $stream $out $err
}

log_onexit cleanup

log_assert "'zfs send -v' of a filesystem or volume estimates and sends it"

#
# Run 'zfs send ARGS', saving stdout to the file OUTPUT ($out for a dry run,
# $stream for a real send) and stderr to $err.  Fail unless it succeeds
# without printing an error.
#
# The output file is an argument, not a variable assigned in front of the
# call ("OUTSTREAM=1 send_ok ..."): that form makes ksh 93u+m/1.0.0-beta.2
# (Ubuntu 22.04) misread $rc and then abort with a double free.
#
function send_ok
{
	typeset output=$1
	shift
	zfs send "$@" >$output 2>$err
	typeset -i rc=$?
	log_note "zfs send $*: rc=$rc stderr: $(cat $err)"
	(( rc == 0 )) || log_fail "zfs send $* failed: $(cat $err)"
	grep -qi -e "cannot send" -e "invalid argument" $err &&
	    log_fail "zfs send $* printed an error: $(cat $err)"
	return 0
}

#
# Check the -nv, -nvP, -v and -Pv sends of dataset $1 (extra send options
# in $2, e.g. -w) against a snapshot of the unchanged dataset, and that
# the -v stream receives as $recv with the same data.
#
function check_verbose_sends
{
	typeset ds=$1
	typeset opts=$2
	typeset -i size snapsize

	# Dry runs: the estimate goes to stdout.
	send_ok $out $opts -nv $ds
	grep -q "^full send of $ds estimated size is " $out ||
	    log_fail "-nv $ds: no estimate: $(cat $out)"
	grep -q "^total estimated size is " $out ||
	    log_fail "-nv $ds: no total: $(cat $out)"

	send_ok $out $opts -nvP $ds
	grep -qE "^full	$ds	[0-9]+\$" $out ||
	    log_fail "-nvP $ds: no parsable estimate: $(cat $out)"
	size=$(awk '$1 == "size" { print $2 }' $out)
	(( size > 0 )) || log_fail "-nvP $ds: size '$size' not positive"

	# The estimate of a dataset is that of a snapshot of it, unchanged.
	log_must zfs snapshot $ds@sendv
	send_ok $out $opts -nvP $ds@sendv
	snapsize=$(awk '$1 == "size" { print $2 }' $out)
	log_must zfs destroy $ds@sendv
	(( size == snapsize )) ||
	    log_fail "$ds estimate $size != snapshot estimate $snapsize"

	# Real sends: the estimate goes to stderr, the stream to stdout.
	send_ok $stream $opts -Pv $ds
	grep -qE "^full	$ds	$size\$" $err ||
	    log_fail "-Pv $ds: no parsable estimate on stderr: $(cat $err)"
	[[ -s $stream ]] || log_fail "-Pv $ds: empty stream"

	send_ok $stream $opts -v $ds
	grep -q "^full send of $ds estimated size is " $err ||
	    log_fail "-v $ds: no estimate on stderr: $(cat $err)"
	log_must eval "zfs receive $recv < $stream"
}

#
# Fail unless 'zfs send ARGS' fails, and the error it prints names the
# dataset and matches the regex $1, not "Invalid argument".
#
function send_fails
{
	typeset expect=$1
	shift
	zfs send "$@" >/dev/null 2>$err && log_fail "zfs send $* succeeded"
	log_note "zfs send $*: $(cat $err)"
	grep -qi "invalid argument" $err &&
	    log_fail "zfs send $* failed with EINVAL: $(cat $err)"
	grep -qiE "$expect" $err ||
	    log_fail "zfs send $*: expected '$expect': $(cat $err)"
}

# zfs receive mounts a filesystem it can, so mount $recv only if it isn't.
function mount_recv
{
	ismounted $recv || log_must zfs mount $recv
}

# 1. The datasets.
log_must zfs create $fs
log_must dd if=/dev/urandom of=/$fs/data bs=1M count=4
typeset fsck=$(xxh128digest /$fs/data)
log_must zfs create -V 32M $vol
block_device_wait $ZVOL_DEVDIR/$vol
log_must dd if=/dev/urandom of=$ZVOL_DEVDIR/$vol bs=1M count=4 conv=notrunc
log_must eval "echo $passphrase | zfs create -o encryption=on" \
	"-o keyformat=passphrase $enc"
log_must dd if=/dev/urandom of=/$enc/data bs=1M count=4
typeset encck=$(xxh128digest /$enc/data)
sync_pool $TESTPOOL

log_must zfs unmount $fs
log_must zfs unmount $enc

# 2, 3. The filesystem.
check_verbose_sends $fs ""
mount_recv
[[ "$(xxh128digest /$recv/data)" == "$fsck" ]] ||
    log_fail "$recv/data differs from $fs/data"
log_must destroy_dataset $recv -r

# 2, 3. The volume.
check_verbose_sends $vol ""
block_device_wait $ZVOL_DEVDIR/$recv
typeset volck=$(dd if=$ZVOL_DEVDIR/$vol bs=1M count=4 2>/dev/null | \
    xxh128digest)
typeset recvck=$(dd if=$ZVOL_DEVDIR/$recv bs=1M count=4 2>/dev/null | \
    xxh128digest)
[[ "$volck" == "$recvck" ]] || log_fail "$recv differs from $vol"
log_must destroy_dataset $recv -r

# 2, 3. The encrypted filesystem, raw, with its key loaded.
check_verbose_sends $enc "-w"
log_must eval "echo $passphrase | zfs load-key $recv"
mount_recv
[[ "$(xxh128digest /$recv/data)" == "$encck" ]] ||
    log_fail "$recv/data differs from $enc/data"
log_must destroy_dataset $recv -r

# 2, 3. Raw, with its key unloaded.
log_must zfs unload-key $enc
check_verbose_sends $enc "-w"
log_must destroy_dataset $recv -r

# 4. Not raw, with the key unloaded: the key must be loaded first.
send_fails "key must be loaded|permission denied" $enc
send_fails "key must be loaded|permission denied" -nv $enc
send_fails "key must be loaded|permission denied" -v $enc
log_must eval "echo $passphrase | zfs load-key $enc"
check_verbose_sends $enc ""
mount_recv
[[ "$(xxh128digest /$recv/data)" == "$encck" ]] ||
    log_fail "$recv/data differs from $enc/data"
log_must destroy_dataset $recv -r

# 4. A mounted filesystem can't be sent, verbose or not; once unmounted
# it can.
log_must zfs mount $fs
send_fails "busy" $fs
send_fails "busy" -nv $fs
send_fails "busy" -v $fs
send_fails "busy" -Pv $fs
log_must zfs unmount $fs
send_ok $stream -Pv $fs

log_pass "'zfs send -v' of a filesystem or volume estimates and sends it"
