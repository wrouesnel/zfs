// SPDX-License-Identifier: GPL-2.0-or-later
/*
 *  Copyright (C) 2007-2010 Lawrence Livermore National Security, LLC.
 *  Copyright (C) 2007 The Regents of the University of California.
 *  Produced at Lawrence Livermore National Laboratory (cf, DISCLAIMER).
 *  Written by Brian Behlendorf <behlendorf1@llnl.gov>.
 *  UCRL-CODE-235197
 *
 *  This file is part of the SPL, Solaris Porting Layer.
 *
 *  The SPL is free software; you can redistribute it and/or modify it
 *  under the terms of the GNU General Public License as published by the
 *  Free Software Foundation; either version 2 of the License, or (at your
 *  option) any later version.
 *
 *  The SPL is distributed in the hope that it will be useful, but WITHOUT
 *  ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or
 *  FITNESS FOR A PARTICULAR PURPOSE.  See the GNU General Public License
 *  for more details.
 *
 *  You should have received a copy of the GNU General Public License along
 *  with the SPL.  If not, see <http://www.gnu.org/licenses/>.
 */

#ifndef _SPL_CALLB_H
#define	_SPL_CALLB_H

#include <linux/module.h>
#include <linux/freezer.h>
#include <sys/mutex.h>

#define	CALLB_CPR_ASSERT(cp)		ASSERT(MUTEX_HELD((cp)->cc_lockp));

typedef struct callb_cpr {
	kmutex_t	*cc_lockp;
} callb_cpr_t;

/*
 * Checkpoint/resume (CPR) maps onto the Linux freezer.  A thread that calls
 * CALLB_CPR_INIT() becomes freezable, and it parks in the refrigerator at
 * its next CALLB_CPR_SAFE_END() once the freezer asks it to.  The freezer
 * wakes it from the wait between CALLB_CPR_SAFE_BEGIN() and _END() (the
 * wait returns early), and every caller re-checks its condition after the
 * wait, so the early return is harmless.  The thread holds no lock while
 * frozen.
 *
 * This keeps txg_sync, txg_quiesce, mmp and l2arc_feed from writing to the
 * pool once freeze_kernel_threads() has run, so a txg can't reach disk
 * after the hibernation image is taken.  The zio taskqs stay PF_NOFREEZE,
 * so I/O in flight still completes.
 */
#define	CALLB_CPR_INIT(cp, lockp, func, name)   {               \
	(cp)->cc_lockp = lockp;                                 \
	(void) set_freezable();					\
}

#define	CALLB_CPR_SAFE_BEGIN(cp) {                              \
	CALLB_CPR_ASSERT(cp);					\
}

#define	CALLB_CPR_SAFE_END(cp, lockp) {                         \
	CALLB_CPR_ASSERT(cp);					\
	if (unlikely(freezing(current))) {			\
		mutex_exit(lockp);				\
		(void) try_to_freeze();				\
		mutex_enter(lockp);				\
	}							\
}

#define	CALLB_CPR_EXIT(cp) {                                    \
	ASSERT(MUTEX_HELD((cp)->cc_lockp));                     \
	mutex_exit((cp)->cc_lockp);                             \
}

#endif  /* _SPL_CALLB_H */
