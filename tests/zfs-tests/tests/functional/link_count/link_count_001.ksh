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
# Copyright 2007 Sun Microsystems, Inc.  All rights reserved.
# Use is subject to license terms.
#

#
# Copyright (c) 2013, 2016 by Delphix. All rights reserved.
#

. $STF_SUITE/include/libtest.shlib

#
# DESCRIPTION:
# Verify that stat(2) never sees a bad link count (0, or more than 2)
# on a file that other threads keep renaming, removing and re-creating.
#
# STRATEGY:
# 1. Make sure this test executes on multi-processes system
# 2. Make zero size files and remove them in the background
# 3. Run rm_lnkcnt_zero_file, which only exits when it sees a bad link
#    count, for $ITERS * $INTERVAL seconds
# 4. Fail if it exited; otherwise stop it and remove its files
#

verify_runnable "both"

log_assert "Verify a file's link count stays valid under rename and remove"

export ITERS=10
export INTERVAL=3
export NUMFILES=10000

# Detect and make sure this test must be executed on a multi-process system
if ! is_mp; then
	log_unsupported "This test requires a multi-processor system."
fi

log_must mkdir -p ${TESTDIR}/tmp

typeset -i i=0
while [ $i -lt $NUMFILES ]; do
        (( i = i + 1 ))
        touch ${TESTDIR}/tmp/x$i > /dev/null 2>&1
done

sleep 3

rm -f ${TESTDIR}/tmp/x* >/dev/null 2>&1

typeset out=${TESTDIR}/rm_lnkcnt_zero_file.out
rm_lnkcnt_zero_file ${TESTDIR}/tmp/test$$ > $out 2>&1 &
PID=$!
log_note "rm_lnkcnt_zero_file ${TESTDIR}/tmp/test$$ pid: $PID"

#
# Watch the PID: the helper's name is longer than the 15 characters that
# Linux keeps for a process name, so pgrep(1) can never find it there.
#
i=0
while [ $i -lt $ITERS ]; do
	log_must sleep $INTERVAL
	if ! kill -0 $PID 2>/dev/null; then
		wait $PID
		typeset rc=$?
		log_note "rm_lnkcnt_zero_file output: $(cat $out)"
		log_fail "rm_lnkcnt_zero_file exited ($rc): bad link count"
	fi
	(( i = i + 1 ))
done

log_must kill -TERM $PID
wait $PID
log_must rm -f ${TESTDIR}/tmp/test$$* $out

log_pass "A file's link count stays valid under rename and remove"
