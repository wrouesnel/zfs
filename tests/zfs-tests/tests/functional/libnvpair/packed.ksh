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
# Copyright 2022 SRI International
#
# This software was developed by SRI International, the University of
# Cambridge Computer Laboratory (Department of Computer Science and
# Technology), and Capabilities Limited under Defense Advanced Research
# Projects Agency (DARPA) Contract No. HR001122C0110 ("ETC").
#

. $STF_SUITE/include/libtest.shlib

#
# DESCRIPTION:
#       Ensure that nvlists can be packed and unpacked correctly.
#
# STRATEGY:
#       Run all test cases and check against reference outputs, byte
#       for byte (-x): the packed XDR stream is on-disk format.
#

verify_runnable "both"

log_assert "Ensure nvlist pack/unpack work"

log_must nvlist_packed -a -x -r ${STF_SUITE}/tests/functional/libnvpair/refs

log_pass "Packed nvlists round trip and compare to references"
