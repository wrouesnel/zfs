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
#	The kernel can unpack the XDR nvlists this userland packs, for the
#	1- and 2-byte integer types, and the zero-padded form the kernel's
#	own encoder writes.
#
# STRATEGY:
#	1. Create a pool to address the ioctl to.
#	2. For byte, int8, uint8 and int16 values above the signed maximum
#	   (scalars and arrays), pass XDR-packed nvlists to the kernel as
#	   ioctl input: as libnvpair packs them, zero-padded, and
#	   sign-extended (nvlist_xdr_kernel decode).
#	3. Fail if the kernel refuses this userland's own packing or the
#	   zero-padded form of any case.  The sign-extended results are
#	   logged, not judged.
#

verify_runnable "global"

function cleanup
{
	poolexists $TESTPOOL && destroy_pool $TESTPOOL
	rm -f $TEST_BASE_DIR/xdr_decode_vdev
}

log_onexit cleanup

log_assert "The kernel unpacks narrow XDR integers as this userland packs them"

log_must truncate -s $MINVDEVSIZE $TEST_BASE_DIR/xdr_decode_vdev
log_must zpool create -f $TESTPOOL $TEST_BASE_DIR/xdr_decode_vdev
log_must nvlist_xdr_kernel decode $TESTPOOL

log_pass "The kernel unpacks narrow XDR integers as this userland packs them"
