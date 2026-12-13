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
#	The kernel's XDR encoder zero-pads the 1-byte integer types: the
#	uint8 arrays of key material in a raw send's DRR_BEGIN payload hold
#	every value above 0x7f as 000000xx.
#
# STRATEGY:
#	1. Create an encrypted dataset with a raw key, write to it and
#	   snapshot it.
#	2. Raw-send the snapshot to a file.
#	3. Walk the XDR payload of its DRR_BEGIN record and check the padding
#	   of every char-encoded value (nvlist_xdr_kernel payload).
#	4. Check the stream still receives.
#

verify_runnable "global"

function cleanup
{
	poolexists $TESTPOOL && destroy_pool $TESTPOOL
	rm -f $TEST_BASE_DIR/xdr_encode_vdev $TEST_BASE_DIR/xdr_encode_key \
	    $TEST_BASE_DIR/xdr_encode_stream
}

log_onexit cleanup

log_assert "The kernel zero-pads narrow XDR integers in send payloads"

typeset vdev=$TEST_BASE_DIR/xdr_encode_vdev
typeset key=$TEST_BASE_DIR/xdr_encode_key
typeset stream=$TEST_BASE_DIR/xdr_encode_stream

log_must truncate -s $MINVDEVSIZE $vdev
log_must zpool create -f $TESTPOOL $vdev
log_must dd if=/dev/urandom of=$key bs=32 count=1
log_must zfs create -o encryption=on -o keyformat=raw \
    -o keylocation=file://$key $TESTPOOL/enc
log_must dd if=/dev/urandom of=/$TESTPOOL/enc/file bs=128k count=4
log_must zfs snapshot $TESTPOOL/enc@snap
log_must eval "zfs send -w $TESTPOOL/enc@snap > $stream"
log_must nvlist_xdr_kernel payload $stream
log_must eval "zfs recv $TESTPOOL/copy < $stream"

log_pass "The kernel zero-pads narrow XDR integers in send payloads"
