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

. $STF_SUITE/tests/functional/mmap/mmap_resume.kshlib

#
# DESCRIPTION:
#	A forced incremental receive of a mounted filesystem must finish while
#	a process writes back pages dirtied through a shared mapping with
#	msync(), with the filesystem suspended, and leave the file contents of
#	the snapshot it went to.
#
# STRATEGY:
#	See mmap_resume.kshlib: resume_case recv dirty.
#

verify_runnable "global"

log_assert "zfs receive -F completes with a page dirty while suspended"
resume_case recv dirty
