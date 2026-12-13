#!/bin/ksh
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
# Description:
#
# zhack scrub finishes, pauses, resumes and stops scrubs that the kernel
# started, as zpool scrub does.
#
# Strategy:
#
# 1. Start a scrub in the kernel, held with zfs_scan_suspend_progress, and
#    export the pool.  zhack scrub succeeds and the pool is scrubbed.
# 2. Leave another held scrub in an exported pool.  zhack scrub -p, with
#    the tunable set through zhack -o, leaves it paused.
# 3. zhack scrub resumes the paused scrub and finishes it.
# 4. Leave another held scrub.  zhack scrub -s stops it.
#

. "$STF_SUITE"/tests/functional/cli_root/zhack/zhack_scrub.kshlib

verify_runnable "global"

log_onexit zs_cleanup

log_assert "zhack scrub finishes, pauses, resumes and stops scrubs"

# Start a scrub in the kernel that makes no progress, and export the pool.
function held_scrub
{
	log_must set_tunable32 SCAN_SUSPEND_PROGRESS 1
	log_must zpool scrub "$TESTPOOL"
	log_must is_pool_scrubbing "$TESTPOOL" true
	zs_export
	log_must set_tunable32 SCAN_SUSPEND_PROGRESS 0
}

zs_create mirror

# On a pool this small the held scrub may finish during the import, before
# zhack asks for one; either way the pool must end up scrubbed.
held_scrub
log_must zs_zhack_scrub
[[ $ZS_OUT == *"scrub finished:"* ]] || log_fail "no summary: $ZS_OUT"
zs_import
log_must is_pool_scrubbed "$TESTPOOL" true

held_scrub
ZHACK_GLOBAL="-o zfs_scan_suspend_progress=1"
ZS_OUT=$(zhack $ZHACK_GLOBAL -d "$ZS_DIR" scrub -p "$TESTPOOL" 2>&1) || \
    log_fail "zhack scrub -p failed: $ZS_OUT"
zs_import
log_must is_pool_scrub_paused "$TESTPOOL" true
zs_export

log_must zs_zhack_scrub
[[ $ZS_OUT == *"scrub finished:"* ]] || log_fail "no summary: $ZS_OUT"
zs_import
log_must is_pool_scrubbed "$TESTPOOL" true

held_scrub
ZS_OUT=$(zhack $ZHACK_GLOBAL -d "$ZS_DIR" scrub -s "$TESTPOOL" 2>&1) || \
    log_fail "zhack scrub -s failed: $ZS_OUT"
zs_import
log_must is_pool_scrub_stopped "$TESTPOOL" true

log_pass "zhack scrub finishes, pauses, resumes and stops scrubs"
