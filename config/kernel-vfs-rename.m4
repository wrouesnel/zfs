dnl # SPDX-License-Identifier: CDDL-1.0
dnl #
dnl # Checks for the VFS calls spl_vfs_rename() and spl_vfs_unlink() use
dnl # (module/os/linux/spl/spl-vnode.c).
dnl #
AC_DEFUN([ZFS_AC_KERNEL_SRC_VFS_RENAME], [
	dnl #
	dnl # 5.12 API change
	dnl # vfs_rename() takes a struct renamedata instead of six args.
	dnl #
	ZFS_LINUX_TEST_SRC([vfs_rename_renamedata], [
		#include <linux/fs.h>
	], [
		struct renamedata rd = { };
		int error __attribute__ ((unused)) = vfs_rename(&rd);
	])

	dnl #
	dnl # 5.12 API change
	dnl # struct renamedata carries the mounts' user namespaces.  Some
	dnl # stable kernels (5.10.y) have struct renamedata without them.
	dnl #
	ZFS_LINUX_TEST_SRC([renamedata_old_mnt_userns], [
		#include <linux/fs.h>
	], [
		struct renamedata rd = { };
		rd.old_mnt_userns = NULL;
		rd.new_mnt_userns = NULL;
	])

	dnl #
	dnl # 6.3 API change
	dnl # struct renamedata user namespaces became mount idmaps.
	dnl #
	ZFS_LINUX_TEST_SRC([renamedata_old_mnt_idmap], [
		#include <linux/fs.h>
	], [
		struct renamedata rd = { };
		rd.old_mnt_idmap = NULL;
		rd.new_mnt_idmap = NULL;
	])

	dnl #
	dnl # 6.17 API change
	dnl # struct renamedata takes the parent dentries, not their inodes.
	dnl #
	ZFS_LINUX_TEST_SRC([renamedata_old_parent], [
		#include <linux/fs.h>
	], [
		struct renamedata rd = { };
		struct dentry *d = NULL;
		rd.old_parent = d;
		rd.new_parent = d;
	])

	dnl #
	dnl # 6.18 API change
	dnl # struct renamedata has a single mount idmap.
	dnl #
	ZFS_LINUX_TEST_SRC([renamedata_mnt_idmap], [
		#include <linux/fs.h>
	], [
		struct renamedata rd = { };
		rd.mnt_idmap = NULL;
	])

	dnl #
	dnl # 6.16 API change
	dnl # lookup_one_len() was replaced by lookup_noperm().
	dnl #
	ZFS_LINUX_TEST_SRC([lookup_noperm], [
		#include <linux/namei.h>
	], [
		struct qstr q = QSTR_INIT("x", 1);
		struct dentry *d __attribute__ ((unused)) =
		    lookup_noperm(&q, NULL);
	])

	dnl #
	dnl # 6.19 API change
	dnl # start_renaming()/end_renaming() look up and lock both names.
	dnl # From 7.1 lock_rename() is no longer exported, so this is the
	dnl # only way to lock for vfs_rename().
	dnl #
	ZFS_LINUX_TEST_SRC([start_renaming], [
		#include <linux/fs.h>
		#include <linux/namei.h>
	], [
		struct renamedata rd = { };
		struct qstr q = QSTR_INIT("x", 1);
		int error __attribute__ ((unused)) =
		    start_renaming(&rd, 0, &q, &q);
		end_renaming(&rd);
	])

	dnl #
	dnl # 6.19 API change
	dnl # start_removing()/end_removing() look up and lock a name for
	dnl # vfs_unlink().
	dnl #
	ZFS_LINUX_TEST_SRC([start_removing], [
		#include <linux/fs.h>
		#include <linux/namei.h>
	], [
		struct qstr q = QSTR_INIT("x", 1);
		struct dentry *d = start_removing(NULL, NULL, &q);
		end_removing(d);
	])
])

AC_DEFUN([ZFS_AC_KERNEL_VFS_RENAME], [
	AC_MSG_CHECKING([whether vfs_rename() takes struct renamedata])
	ZFS_LINUX_TEST_RESULT([vfs_rename_renamedata], [
		AC_MSG_RESULT(yes)
		AC_DEFINE(HAVE_VFS_RENAMEDATA, 1,
		    [vfs_rename() takes struct renamedata])

		AC_MSG_CHECKING([whether struct renamedata has mnt_idmap])
		ZFS_LINUX_TEST_RESULT([renamedata_mnt_idmap], [
			AC_MSG_RESULT(yes)
			AC_DEFINE(HAVE_RENAMEDATA_MNT_IDMAP, 1,
			    [struct renamedata has mnt_idmap])
		], [
			AC_MSG_RESULT(no)
			AC_MSG_CHECKING(
			    [whether struct renamedata has old_mnt_idmap])
			ZFS_LINUX_TEST_RESULT([renamedata_old_mnt_idmap], [
				AC_MSG_RESULT(yes)
				AC_DEFINE(HAVE_RENAMEDATA_OLD_MNT_IDMAP, 1,
				    [struct renamedata has old_mnt_idmap])
			], [
				AC_MSG_RESULT(no)
				AC_MSG_CHECKING(
				    [whether struct renamedata has old_mnt_userns])
				ZFS_LINUX_TEST_RESULT(
				    [renamedata_old_mnt_userns], [
					AC_MSG_RESULT(yes)
					AC_DEFINE(HAVE_RENAMEDATA_OLD_MNT_USERNS, 1,
					    [struct renamedata has old_mnt_userns])
				], [
					AC_MSG_RESULT(no)
				])
			])
		])

		AC_MSG_CHECKING([whether struct renamedata has old_parent])
		ZFS_LINUX_TEST_RESULT([renamedata_old_parent], [
			AC_MSG_RESULT(yes)
			AC_DEFINE(HAVE_RENAMEDATA_OLD_PARENT, 1,
			    [struct renamedata has old_parent])
		], [
			AC_MSG_RESULT(no)
		])
	], [
		AC_MSG_RESULT(no)
	])

	AC_MSG_CHECKING([whether lookup_noperm() exists])
	ZFS_LINUX_TEST_RESULT([lookup_noperm], [
		AC_MSG_RESULT(yes)
		AC_DEFINE(HAVE_LOOKUP_NOPERM, 1, [lookup_noperm() exists])
	], [
		AC_MSG_RESULT(no)
	])

	AC_MSG_CHECKING([whether start_renaming() exists])
	ZFS_LINUX_TEST_RESULT([start_renaming], [
		AC_MSG_RESULT(yes)
		AC_DEFINE(HAVE_START_RENAMING, 1, [start_renaming() exists])
	], [
		AC_MSG_RESULT(no)
	])

	AC_MSG_CHECKING([whether start_removing() exists])
	ZFS_LINUX_TEST_RESULT([start_removing], [
		AC_MSG_RESULT(yes)
		AC_DEFINE(HAVE_START_REMOVING, 1, [start_removing() exists])
	], [
		AC_MSG_RESULT(no)
	])
])
