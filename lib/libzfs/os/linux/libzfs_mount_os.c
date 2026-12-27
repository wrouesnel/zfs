// SPDX-License-Identifier: CDDL-1.0
/*
 * This file and its contents are supplied under the terms of the
 * Common Development and Distribution License ("CDDL"), version 1.0.
 * You may only use this file in accordance with the terms of version
 * 1.0 of the CDDL.
 *
 * A full copy of the text of the CDDL should have accompanied this
 * source.  A copy of the CDDL is also available via the Internet at
 * https://opensource.org/license/CDDL-1.0.
 */

/*
 * Copyright 2015 Nexenta Systems, Inc.  All rights reserved.
 * Copyright (c) 2005, 2010, Oracle and/or its affiliates. All rights reserved.
 * Copyright (c) 2014, 2021 by Delphix. All rights reserved.
 * Copyright 2016 Igor Kozhukhov <ikozhukhov@gmail.com>
 * Copyright 2017 RackTop Systems.
 * Copyright (c) 2018 Datto Inc.
 * Copyright 2018 OmniOS Community Edition (OmniOSce) Association.
 */

#include <dirent.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <libgen.h>
#include <libintl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <zone.h>
#include <sys/mntent.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/vfs.h>
#include <sys/dsl_crypt.h>
#include <libzfs.h>
#include <libzutil.h>

#include "../../libzfs_impl.h"

#define	ZS_COMMENT	0x00000000	/* comment */
#define	ZS_ZFSUTIL	0x00000001	/* caller is zfs(8) */

typedef struct option_map {
	const char *name;
	unsigned long mntmask;
	unsigned long zfsmask;
} option_map_t;

static const option_map_t option_map[] = {
	/* Canonicalized filesystem independent options from mount(8) */
	{ MNTOPT_NOAUTO,	MS_COMMENT,	ZS_COMMENT	},
	{ MNTOPT_DEFAULTS,	MS_COMMENT,	ZS_COMMENT	},
	{ MNTOPT_NODEVICES,	MS_NODEV,	ZS_COMMENT	},
	{ MNTOPT_DEVICES,	MS_COMMENT,	ZS_COMMENT	},
	{ MNTOPT_DIRSYNC,	MS_DIRSYNC,	ZS_COMMENT	},
	{ MNTOPT_NOEXEC,	MS_NOEXEC,	ZS_COMMENT	},
	{ MNTOPT_EXEC,		MS_COMMENT,	ZS_COMMENT	},
	{ MNTOPT_GROUP,		MS_GROUP,	ZS_COMMENT	},
	{ MNTOPT_NETDEV,	MS_COMMENT,	ZS_COMMENT	},
	{ MNTOPT_NOFAIL,	MS_COMMENT,	ZS_COMMENT	},
	{ MNTOPT_NOSUID,	MS_NOSUID,	ZS_COMMENT	},
	{ MNTOPT_SUID,		MS_COMMENT,	ZS_COMMENT	},
	{ MNTOPT_OWNER,		MS_OWNER,	ZS_COMMENT	},
	{ MNTOPT_REMOUNT,	MS_REMOUNT,	ZS_COMMENT	},
	{ MNTOPT_RO,		MS_RDONLY,	ZS_COMMENT	},
	{ MNTOPT_RW,		MS_COMMENT,	ZS_COMMENT	},
	{ MNTOPT_SYNC,		MS_SYNCHRONOUS,	ZS_COMMENT	},
	{ MNTOPT_USER,		MS_USERS,	ZS_COMMENT	},
	{ MNTOPT_USERS,		MS_USERS,	ZS_COMMENT	},
	/* acl flags passed with util-linux-2.24 mount command */
	{ MNTOPT_ACL,		MS_POSIXACL,	ZS_COMMENT	},
	{ MNTOPT_NOACL,		MS_COMMENT,	ZS_COMMENT	},
	{ MNTOPT_POSIXACL,	MS_POSIXACL,	ZS_COMMENT	},
	/*
	 * Case sensitive options are just listed here to silently
	 * ignore the error if passed with zfs mount command.
	 */
	{ MNTOPT_CASESENSITIVE,		MS_COMMENT,	ZS_COMMENT	},
	{ MNTOPT_CASEINSENSITIVE,	MS_COMMENT,	ZS_COMMENT	},
	{ MNTOPT_CASEMIXED,		MS_COMMENT,	ZS_COMMENT	},
#ifdef MS_NOATIME
	{ MNTOPT_NOATIME,	MS_NOATIME,	ZS_COMMENT	},
	{ MNTOPT_ATIME,		MS_COMMENT,	ZS_COMMENT	},
#endif
#ifdef MS_NODIRATIME
	{ MNTOPT_NODIRATIME,	MS_NODIRATIME,	ZS_COMMENT	},
	{ MNTOPT_DIRATIME,	MS_COMMENT,	ZS_COMMENT	},
#endif
#ifdef MS_RELATIME
	{ MNTOPT_RELATIME,	MS_RELATIME,	ZS_COMMENT	},
	{ MNTOPT_NORELATIME,	MS_COMMENT,	ZS_COMMENT	},
#endif
#ifdef MS_STRICTATIME
	{ MNTOPT_STRICTATIME,	MS_STRICTATIME,	ZS_COMMENT	},
	{ MNTOPT_NOSTRICTATIME,	MS_COMMENT,	ZS_COMMENT	},
#endif
#ifdef MS_LAZYTIME
	{ MNTOPT_LAZYTIME,	MS_LAZYTIME,	ZS_COMMENT	},
#endif
	{ MNTOPT_CONTEXT,	MS_COMMENT,	ZS_COMMENT	},
	{ MNTOPT_FSCONTEXT,	MS_COMMENT,	ZS_COMMENT	},
	{ MNTOPT_DEFCONTEXT,	MS_COMMENT,	ZS_COMMENT	},
	{ MNTOPT_ROOTCONTEXT,	MS_COMMENT,	ZS_COMMENT	},
#ifdef MS_I_VERSION
	{ MNTOPT_IVERSION,	MS_I_VERSION,	ZS_COMMENT	},
#endif
#ifdef MS_MANDLOCK
	{ MNTOPT_NBMAND,	MS_MANDLOCK,	ZS_COMMENT	},
	{ MNTOPT_NONBMAND,	MS_COMMENT,	ZS_COMMENT	},
#endif
	/* Valid options not found in mount(8) */
	{ MNTOPT_BIND,		MS_BIND,	ZS_COMMENT	},
#ifdef MS_REC
	{ MNTOPT_RBIND,		MS_BIND|MS_REC,	ZS_COMMENT	},
#endif
	{ MNTOPT_COMMENT,	MS_COMMENT,	ZS_COMMENT	},
#ifdef MS_NOSUB
	{ MNTOPT_NOSUB,		MS_NOSUB,	ZS_COMMENT	},
#endif
#ifdef MS_SILENT
	{ MNTOPT_QUIET,		MS_SILENT,	ZS_COMMENT	},
#endif
	/* Custom zfs options */
	{ MNTOPT_XATTR,		MS_COMMENT,	ZS_COMMENT	},
	{ MNTOPT_NOXATTR,	MS_COMMENT,	ZS_COMMENT	},
	{ MNTOPT_ZFSUTIL,	MS_COMMENT,	ZS_ZFSUTIL	},
	{ NULL,			0,		0		} };

/*
 * Break the mount option in to a name/value pair.  The name is
 * validated against the option map and mount flags set accordingly.
 */
static int
parse_option(char *mntopt, unsigned long *mntflags,
    unsigned long *zfsflags, int sloppy)
{
	const option_map_t *opt;
	char *ptr, *name, *value = NULL;
	int error = 0;

	name = strdup(mntopt);
	if (name == NULL)
		return (ENOMEM);

	for (ptr = name; ptr && *ptr; ptr++) {
		if (*ptr == '=') {
			*ptr = '\0';
			value = ptr+1;
			VERIFY3P(value, !=, NULL);
			break;
		}
	}

	for (opt = option_map; opt->name != NULL; opt++) {
		if (strncmp(name, opt->name, strlen(name)) == 0) {
			*mntflags |= opt->mntmask;
			*zfsflags |= opt->zfsmask;
			error = 0;
			goto out;
		}
	}

	if (!sloppy)
		error = ENOENT;
out:
	/* If required further process on the value may be done here */
	free(name);
	return (error);
}

/*
 * Translate the mount option string in to MS_* mount flags for the
 * kernel vfs.  When sloppy is non-zero unknown options will be ignored
 * otherwise they are considered fatal are copied in to badopt.
 */
int
zfs_parse_mount_options(const char *mntopts, unsigned long *mntflags,
    unsigned long *zfsflags, int sloppy, char *badopt, char *mtabopt)
{
	int error = 0, quote = 0, flag = 0, count = 0;
	char *ptr, *opt, *opts;

	opts = strdup(mntopts);
	if (opts == NULL)
		return (ENOMEM);

	*mntflags = 0;
	opt = NULL;

	/*
	 * Scan through all mount options which must be comma delimited.
	 * We must be careful to notice regions which are double quoted
	 * and skip commas in these regions.  Each option is then checked
	 * to determine if it is a known option.
	 */
	for (ptr = opts; ptr && !flag; ptr++) {
		if (opt == NULL)
			opt = ptr;

		if (*ptr == '"')
			quote = !quote;

		if (quote)
			continue;

		if (*ptr == '\0')
			flag = 1;

		if ((*ptr == ',') || (*ptr == '\0')) {
			*ptr = '\0';

			error = parse_option(opt, mntflags, zfsflags, sloppy);
			if (error) {
				strcpy(badopt, opt);
				goto out;

			}

			if (!(*mntflags & MS_REMOUNT) &&
			    !(*zfsflags & ZS_ZFSUTIL) &&
			    mtabopt != NULL) {
				if (count > 0)
					strlcat(mtabopt, ",", MNT_LINE_MAX);

				strlcat(mtabopt, opt, MNT_LINE_MAX);
				count++;
			}

			opt = NULL;
		}
	}

out:
	free(opts);
	return (error);
}

static void
append_mntopt(const char *name, const char *val, char *mntopts,
    char *mtabopt, boolean_t quote)
{
	char tmp[MNT_LINE_MAX];

	snprintf(tmp, MNT_LINE_MAX, quote ? ",%s=\"%s\"" : ",%s=%s", name, val);

	if (mntopts)
		strlcat(mntopts, tmp, MNT_LINE_MAX);

	if (mtabopt)
		strlcat(mtabopt, tmp, MNT_LINE_MAX);
}

static void
zfs_selinux_setcontext(zfs_handle_t *zhp, zfs_prop_t zpt, const char *name,
    char *mntopts, char *mtabopt)
{
	char context[ZFS_MAXPROPLEN];

	if (zfs_prop_get(zhp, zpt, context, sizeof (context),
	    NULL, NULL, 0, B_FALSE) == 0) {
		if (strcmp(context, "none") != 0)
			append_mntopt(name, context, mntopts, mtabopt, B_TRUE);
	}
}

void
zfs_adjust_mount_options(zfs_handle_t *zhp, const char *mntpoint,
    char *mntopts, char *mtabopt)
{
	char prop[ZFS_MAXPROPLEN];

	/*
	 * Checks to see if the ZFS_PROP_SELINUX_CONTEXT exists
	 * if it does, create a tmp variable in case it's needed
	 * checks to see if the selinux context is set to the default
	 * if it is, allow the setting of the other context properties
	 * this is needed because the 'context' property overrides others
	 * if it is not the default, set the 'context' property
	 */
	if (zfs_prop_get(zhp, ZFS_PROP_SELINUX_CONTEXT, prop, sizeof (prop),
	    NULL, NULL, 0, B_FALSE) == 0) {
		if (strcmp(prop, "none") == 0) {
			zfs_selinux_setcontext(zhp, ZFS_PROP_SELINUX_FSCONTEXT,
			    MNTOPT_FSCONTEXT, mntopts, mtabopt);
			zfs_selinux_setcontext(zhp, ZFS_PROP_SELINUX_DEFCONTEXT,
			    MNTOPT_DEFCONTEXT, mntopts, mtabopt);
			zfs_selinux_setcontext(zhp,
			    ZFS_PROP_SELINUX_ROOTCONTEXT, MNTOPT_ROOTCONTEXT,
			    mntopts, mtabopt);
		} else {
			append_mntopt(MNTOPT_CONTEXT, prop,
			    mntopts, mtabopt, B_TRUE);
		}
	}

	/* A hint used to determine an auto-mounted snapshot mount point */
	append_mntopt(MNTOPT_MNTPOINT, mntpoint, mntopts, NULL, B_FALSE);
}

/*
 * By default the filesystem by preparing the mount options (i.e. parsing
 * some flags from the "opts" parameter into the "flags" parameter) and then
 * directly calling the system call mount(2). We don't need the mount utility
 * or update /etc/mtab, because this is a symlink on all modern systems.
 *
 * If the environment variable ZFS_MOUNT_HELPER is set, we fall back to the
 * previous behavior:
 * The filesystem is mounted by invoking the system mount utility rather
 * than by the system call mount(2).  This ensures that the /etc/mtab
 * file is correctly locked for the update.  Performing our own locking
 * and /etc/mtab update requires making an unsafe assumption about how
 * the mount utility performs its locking.  Unfortunately, this also means
 * in the case of a mount failure we do not have the exact errno.  We must
 * make due with return value from the mount process.
 */
int
do_mount(zfs_handle_t *zhp, const char *mntpt, const char *opts, int flags)
{
	const char *src = zfs_get_name(zhp);
	int error = 0;

	if (!libzfs_envvar_is_set("ZFS_MOUNT_HELPER")) {
		char badopt[MNT_LINE_MAX] = {0};
		unsigned long mntflags = flags, zfsflags = 0;
		char myopts[MNT_LINE_MAX] = {0};

		if (zfs_parse_mount_options(opts, &mntflags,
		    &zfsflags, 0, badopt, NULL)) {
			return (EINVAL);
		}
		strlcat(myopts, opts, MNT_LINE_MAX);
		zfs_adjust_mount_options(zhp, mntpt, myopts, NULL);
		if (mount(src, mntpt, MNTTYPE_ZFS, mntflags, myopts)) {
			return (errno);
		}
	} else {
		char *argv[9] = {
		    (char *)"/bin/mount",
		    (char *)"--no-canonicalize",
		    (char *)"-t", (char *)MNTTYPE_ZFS,
		    (char *)"-o", (char *)opts,
		    (char *)src,
		    (char *)mntpt,
		    (char *)NULL };

		/* Return only the most critical mount error */
		error = libzfs_run_process(argv[0], argv,
		    STDOUT_VERBOSE|STDERR_VERBOSE);
		if (error) {
			if (error & MOUNT_FILEIO) {
				error = EIO;
			} else if (error & MOUNT_USER) {
				error = EINTR;
			} else if (error & MOUNT_SOFTWARE) {
				error = EPIPE;
			} else if (error & MOUNT_BUSY) {
				error = EBUSY;
			} else if (error & MOUNT_SYSERR) {
				error = EAGAIN;
			} else if (error & MOUNT_USAGE) {
				error = EINVAL;
			} else
				error = ENXIO; /* Generic error */
		}
	}

	return (error);
}

int
do_unmount(zfs_handle_t *zhp, const char *mntpt, int flags)
{
	(void) zhp;

	/*
	 * MS_CRYPT and MS_OVERLAY are libzfs-internal flags; strip them so they
	 * are never passed to umount2(2), which rejects unknown flag bits with
	 * EINVAL. MS_FORCE/MS_DETACH are real umount2(2) flags and kept.
	 */
	flags &= ~(MS_CRYPT | MS_OVERLAY);

	if (!libzfs_envvar_is_set("ZFS_MOUNT_HELPER")) {
		int rv = umount2(mntpt, flags);

		return (rv < 0 ? errno : 0);
	}

	char *argv[7] = {
	    (char *)"/bin/umount",
	    (char *)"-t", (char *)MNTTYPE_ZFS,
	    NULL, NULL, NULL, NULL };
	int rc, count = 3;

	if (flags & MS_FORCE)
		argv[count++] = (char *)"-f";

	if (flags & MS_DETACH)
		argv[count++] = (char *)"-l";

	argv[count] = (char *)mntpt;
	rc = libzfs_run_process(argv[0], argv, STDOUT_VERBOSE|STDERR_VERBOSE);

	if (rc == 0)
		return (0);
	if (rc > 0 && geteuid() != 0)
		return (EPERM);
	return (EINVAL);
}

#ifdef HAVE_MOUNT_SETATTR
/*
 * Build a struct mount_attr for the changed namespace properties.
 * Parallel to zfs_add_options() but produces mount_setattr(2) input
 * instead of a mount options string.
 */
static void
zfs_add_options_setattr(zfs_handle_t *zhp, struct mount_attr *attr,
    uint32_t nspflags)
{
	const char *source;

	if (nspflags & ZFS_MNT_PROP_READONLY) {
		if (getprop_uint64(zhp, ZFS_PROP_READONLY, &source))
			attr->attr_set |= MOUNT_ATTR_RDONLY;
		else
			attr->attr_clr |= MOUNT_ATTR_RDONLY;
	}
	if (nspflags & ZFS_MNT_PROP_EXEC) {
		if (getprop_uint64(zhp, ZFS_PROP_EXEC, &source))
			attr->attr_clr |= MOUNT_ATTR_NOEXEC;
		else
			attr->attr_set |= MOUNT_ATTR_NOEXEC;
	}
	if (nspflags & ZFS_MNT_PROP_SETUID) {
		if (getprop_uint64(zhp, ZFS_PROP_SETUID, &source))
			attr->attr_clr |= MOUNT_ATTR_NOSUID;
		else
			attr->attr_set |= MOUNT_ATTR_NOSUID;
	}
	if (nspflags & ZFS_MNT_PROP_DEVICES) {
		if (getprop_uint64(zhp, ZFS_PROP_DEVICES, &source))
			attr->attr_clr |= MOUNT_ATTR_NODEV;
		else
			attr->attr_set |= MOUNT_ATTR_NODEV;
	}
	if (nspflags & (ZFS_MNT_PROP_ATIME | ZFS_MNT_PROP_RELATIME)) {
		uint64_t atime = getprop_uint64(zhp, ZFS_PROP_ATIME, &source);
		uint64_t relatime = getprop_uint64(zhp,
		    ZFS_PROP_RELATIME, &source);

		attr->attr_clr |= MOUNT_ATTR__ATIME;
		if (!atime)
			attr->attr_set |= MOUNT_ATTR_NOATIME;
		else if (relatime)
			attr->attr_set |= MOUNT_ATTR_RELATIME;
		else
			attr->attr_set |= MOUNT_ATTR_STRICTATIME;
	}
}
#endif /* HAVE_MOUNT_SETATTR */

/*
 * Selectively update per-mount VFS flags for the changed namespace
 * properties using mount_setattr(2).  Unlike a full remount via mount(2),
 * this only modifies the specified flags without resetting others --
 * avoiding clobbering temporary mount flags set by the administrator.
 *
 * For non-legacy datasets, the single known mountpoint is used.
 * For legacy datasets, /proc/mounts is iterated since legacy datasets
 * can be mounted at multiple locations.
 *
 * Falls back to a full remount via zfs_mount() when mount_setattr(2)
 * is not available (ENOSYS), except for legacy mounts where a full
 * remount would clobber temporary flags.
 */
int
zfs_mount_setattr(zfs_handle_t *zhp, uint32_t nspflags)
{
#ifdef HAVE_MOUNT_SETATTR
	struct mount_attr attr = { 0 };
	char mntpt_prop[ZFS_MAXPROPLEN];
	boolean_t legacy = B_FALSE;
	libzfs_handle_t *hdl = zhp->zfs_hdl;
	FILE *mnttab;
	struct mnttab entry;
	int ret = 0;

	if (!zfs_is_mountable_internal(zhp))
		return (0);

	zfs_add_options_setattr(zhp, &attr, nspflags);
	if (attr.attr_set == 0 && attr.attr_clr == 0)
		return (0);

	if (zfs_prop_valid_for_type(ZFS_PROP_MOUNTPOINT, zhp->zfs_type,
	    B_FALSE)) {
		verify(zfs_prop_get(zhp, ZFS_PROP_MOUNTPOINT, mntpt_prop,
		    sizeof (mntpt_prop), NULL, NULL, 0, B_FALSE) == 0);
		legacy = (strcmp(mntpt_prop, ZFS_MOUNTPOINT_LEGACY) == 0);
	}

	if (!legacy) {
		char *mntpt = NULL;

		if (!zfs_is_mounted(zhp, &mntpt))
			return (0);

		ret = mount_setattr(AT_FDCWD, mntpt, 0,
		    &attr, sizeof (attr));
		free(mntpt);
		if (ret != 0) {
			if (errno == ENOSYS)
				return (zfs_mount(zhp, MNTOPT_REMOUNT, 0));
			return (zfs_error_fmt(hdl, EZFS_MOUNTFAILED,
			    "cannot set mount "
			    "attributes for '%s'", zhp->zfs_name));
		}
		return (0);
	}

	/* Legacy: iterate /proc/mounts for all mountpoints. */
	if ((mnttab = fopen(MNTTAB, "re")) == NULL)
		return (0);

	while (getmntent(mnttab, &entry) == 0) {
		if (strcmp(entry.mnt_fstype, MNTTYPE_ZFS) != 0)
			continue;
		if (strcmp(entry.mnt_special, zhp->zfs_name) != 0)
			continue;

		ret = mount_setattr(AT_FDCWD, entry.mnt_mountp, 0,
		    &attr, sizeof (attr));
		if (ret != 0) {
			if (errno == ENOSYS) {
				ret = 0;
				break;
			}
			ret = zfs_error_fmt(hdl, EZFS_MOUNTFAILED,
			    "cannot set mount "
			    "attributes for '%s'", zhp->zfs_name);
			break;
		}
	}

	(void) fclose(mnttab);
	return (ret);
#else
	(void) nspflags;
	return (zfs_mount(zhp, MNTOPT_REMOUNT, 0));
#endif
}

/*
 * A mount of a file system, as listed in /proc/self/mountinfo.
 */
typedef struct mounted_fs {
	char *mf_name;		/* dataset */
	char *mf_mntpt;		/* mountpoint */
	int mf_id;		/* ID of the mount */
	unsigned long mf_flags;	/* per-mount MS_* flags */
	size_t mf_order;	/* position in the list of mounts */
	int mf_error;		/* why it couldn't be changed */
} mounted_fs_t;

#define	MS_ATIME_MODE	(MS_NOATIME | MS_RELATIME | MS_STRICTATIME)

/*
 * The per-mount flags in a comma separated list of mount options.  A mount
 * that shows neither noatime nor relatime has strictatime.
 */
static unsigned long
mountinfo_flags(char *opts)
{
	static const struct {
		const char *name;
		unsigned long flag;
	} table[] = {
		{ "ro",			MS_RDONLY },
		{ "nosuid",		MS_NOSUID },
		{ "nodev",		MS_NODEV },
		{ "noexec",		MS_NOEXEC },
		{ "noatime",		MS_NOATIME },
		{ "nodiratime",		MS_NODIRATIME },
		{ "relatime",		MS_RELATIME },
#ifdef MS_NOSYMFOLLOW
		{ "nosymfollow",	MS_NOSYMFOLLOW },
#endif
	};
	unsigned long flags = 0;
	char *opt;

	while ((opt = strsep(&opts, ",")) != NULL) {
		for (size_t i = 0; i < ARRAY_SIZE(table); i++) {
			if (strcmp(opt, table[i].name) == 0)
				flags |= table[i].flag;
		}
	}
	if ((flags & MS_ATIME_MODE) == 0)
		flags |= MS_STRICTATIME;

	return (flags);
}

/*
 * Undo the \ooo escapes of a field of /proc/self/mountinfo, in place.
 */
static void
mountinfo_unescape(char *str)
{
	char *out = str;

	while (*str != '\0') {
		if (str[0] == '\\' && str[1] >= '0' && str[1] <= '3' &&
		    str[2] >= '0' && str[2] <= '7' &&
		    str[3] >= '0' && str[3] <= '7') {
			*out++ = (char)(((str[1] - '0') << 6) |
			    ((str[2] - '0') << 3) | (str[3] - '0'));
			str += 4;
		} else {
			*out++ = *str++;
		}
	}
	*out = '\0';
}

/*
 * Parse a line of /proc/self/mountinfo, see proc_pid_mountinfo(5):
 *
 *	id parent major:minor root mountpoint options [tag...] - type source ...
 *
 * Returns B_TRUE if it is a mount of the root of a descendant or a snapshot
 * of the file system.  The strings in the result point into the line.
 */
static boolean_t
mountinfo_parse(char *line, const char *fsname, mounted_fs_t *mf)
{
	char *field[6];
	char *type, *str;
	size_t len = strlen(fsname);

	for (size_t i = 0; i < ARRAY_SIZE(field); i++) {
		if ((field[i] = strsep(&line, " ")) == NULL)
			return (B_FALSE);
	}
	while ((str = strsep(&line, " ")) != NULL && strcmp(str, "-") != 0)
		;
	type = strsep(&line, " ");
	mf->mf_name = strsep(&line, " ");
	if (type == NULL || mf->mf_name == NULL ||
	    strcmp(type, MNTTYPE_ZFS) != 0 || strcmp(field[3], "/") != 0)
		return (B_FALSE);

	mountinfo_unescape(mf->mf_name);
	if (strncmp(mf->mf_name, fsname, len) != 0 ||
	    (mf->mf_name[len] != '/' && mf->mf_name[len] != '@'))
		return (B_FALSE);

	mf->mf_id = atoi(field[0]);
	mf->mf_mntpt = field[4];
	mountinfo_unescape(mf->mf_mntpt);
	mf->mf_flags = mountinfo_flags(field[5]);
	return (B_TRUE);
}

static int
mounted_fs_compare(const void *a, const void *b)
{
	const mounted_fs_t *l = a, *r = b;
	int cmp = strcmp(l->mf_name, r->mf_name);

	return (cmp != 0 ? cmp : TREE_CMP(l->mf_order, r->mf_order));
}

/*
 * List the mounts of the descendants and snapshots of a file system in this
 * mount namespace, sorted by dataset.
 */
static size_t
mounted_descendants(zfs_handle_t *zhp, mounted_fs_t **listp)
{
	libzfs_handle_t *hdl = zhp->zfs_hdl;
	mounted_fs_t *list = NULL;
	size_t count = 0, alloc = 0, linelen = 0;
	char *line = NULL;
	FILE *fp;

	*listp = NULL;
	if ((fp = fopen("/proc/self/mountinfo", "re")) == NULL)
		return (0);

	while (getline(&line, &linelen, fp) > 0) {
		mounted_fs_t mf;

		if (!mountinfo_parse(line, zhp->zfs_name, &mf))
			continue;
		if (count == alloc) {
			size_t newalloc = MAX(alloc * 2, 64);

			list = zfs_realloc(hdl, list, alloc * sizeof (*list),
			    newalloc * sizeof (*list));
			alloc = newalloc;
		}
		mf.mf_name = zfs_strdup(hdl, mf.mf_name);
		mf.mf_mntpt = zfs_strdup(hdl, mf.mf_mntpt);
		mf.mf_order = count;
		mf.mf_error = 0;
		list[count++] = mf;
	}
	free(line);
	(void) fclose(fp);

	if (count > 1)
		qsort(list, count, sizeof (*list), mounted_fs_compare);
	*listp = list;
	return (count);
}

static void
free_mounted_descendants(mounted_fs_t *list, size_t count)
{
	for (size_t i = 0; i < count; i++) {
		free(list[i].mf_name);
		free(list[i].mf_mntpt);
	}
	free(list);
}

/*
 * Warn about the mounts that couldn't be changed, except for the ones that
 * were unmounted in the meantime.  A new mount can have the ID of an old one,
 * but it has the new options.
 */
static void
warn_unchanged_mounts(zfs_handle_t *zhp, const mounted_fs_t *list,
    size_t count)
{
	mounted_fs_t *now;
	size_t nnow = mounted_descendants(zhp, &now);
	const mounted_fs_t *first = NULL;
	size_t failed = 0;

	for (size_t i = 0; i < count; i++) {
		if (list[i].mf_error == 0)
			continue;
		for (size_t j = 0; j < nnow; j++) {
			if (now[j].mf_id != list[i].mf_id ||
			    now[j].mf_flags != list[i].mf_flags)
				continue;
			if (failed++ == 0)
				first = &list[i];
			break;
		}
	}

	if (failed != 0) {
		(void) fprintf(stderr, dgettext(TEXT_DOMAIN, "warning: "
		    "%zu mounted descendant(s) or snapshot(s) of '%s' keep "
		    "the old mount options until mounted again, the first is "
		    "'%s' on '%s': "
		    "%s\n"), failed, zhp->zfs_name, first->mf_name,
		    first->mf_mntpt, first->mf_error == ESTALE ?
		    dgettext(TEXT_DOMAIN, "another file system is mounted "
		    "over it") : zfs_strerror(first->mf_error));
	}
	free_mounted_descendants(now, nnow);
}

/*
 * The changed properties that a descendant inherits from where the file
 * system has them from now, i.e. that no dataset in between, nor the
 * descendant, has a value of its own for.
 */
static uint32_t
inherited_namespace_props(zfs_handle_t *zhp, zfs_handle_t *child,
    uint32_t nspflags)
{
	static const zfs_prop_t props[] = {
		ZFS_PROP_ATIME, ZFS_PROP_RELATIME, ZFS_PROP_DEVICES,
		ZFS_PROP_EXEC, ZFS_PROP_SETUID, ZFS_PROP_READONLY
	};
	uint32_t inherited = 0;

	for (size_t i = 0; i < ARRAY_SIZE(props); i++) {
		uint32_t flag = zfs_namespace_prop_flag(props[i]);
		const char *from, *source;

		if ((nspflags & flag) == 0)
			continue;
		(void) getprop_uint64(zhp, props[i], &from);
		(void) getprop_uint64(child, props[i], &source);
		if (from == NULL || source == NULL)
			continue;
		if (strcmp(from, ZPROP_SOURCE_VAL_RECVD) == 0)
			from = zhp->zfs_name;
		if (strcmp(from, source) == 0)
			inherited |= flag;
	}
	return (inherited);
}

/*
 * The flags of a mount after the given properties changed.
 */
static unsigned long
changed_mount_flags(zfs_handle_t *zhp, unsigned long flags, uint32_t nspflags)
{
	static const struct {
		zfs_prop_t prop;
		unsigned long flag;
	} table[] = {
		{ ZFS_PROP_EXEC,	MS_NOEXEC },
		{ ZFS_PROP_SETUID,	MS_NOSUID },
		{ ZFS_PROP_DEVICES,	MS_NODEV },
	};
	const char *source;

	for (size_t i = 0; i < ARRAY_SIZE(table); i++) {
		if ((nspflags & zfs_namespace_prop_flag(table[i].prop)) == 0)
			continue;
		if (getprop_uint64(zhp, table[i].prop, &source))
			flags &= ~table[i].flag;
		else
			flags |= table[i].flag;
	}

	/*
	 * The module makes the file system read-only for all of its mounts.
	 * The flag of the mount isn't needed for that, and can't be set while
	 * a file is open for writing.  But one that is set has to go.
	 */
	if ((nspflags & ZFS_MNT_PROP_READONLY) &&
	    !getprop_uint64(zhp, ZFS_PROP_READONLY, &source))
		flags &= ~MS_RDONLY;

	if (nspflags & (ZFS_MNT_PROP_ATIME | ZFS_MNT_PROP_RELATIME)) {
		boolean_t noatime = (flags & MS_NOATIME) != 0;
		boolean_t set_mode = (nspflags & ZFS_MNT_PROP_RELATIME) != 0;

		/*
		 * relatime has no effect on a noatime mount.  If atime did
		 * not change, that is either its property or a temporary
		 * option, and it stays.
		 */
		if (nspflags & ZFS_MNT_PROP_ATIME) {
			boolean_t was = noatime;

			noatime = !getprop_uint64(zhp, ZFS_PROP_ATIME, &source);
			set_mode |= (was != noatime);
		}
		if (set_mode) {
			flags &= ~MS_ATIME_MODE;
			if (noatime)
				flags |= MS_NOATIME;
			else if (getprop_uint64(zhp, ZFS_PROP_RELATIME,
			    &source))
				flags |= MS_RELATIME;
			else
				flags |= MS_STRICTATIME;
		}
	}
	return (flags);
}

/*
 * The ID of the mount that a file descriptor is in, or -1.
 */
static int
mount_id(int fd)
{
	char path[40], line[128];
	FILE *fp;
	int id = -1;

	(void) snprintf(path, sizeof (path), "/proc/self/fdinfo/%d", fd);
	if ((fp = fopen(path, "re")) == NULL)
		return (-1);
	while (fgets(line, sizeof (line), fp) != NULL) {
		if (sscanf(line, "mnt_id: %d", &id) == 1)
			break;
	}
	(void) fclose(fp);
	return (id);
}

/*
 * Change the flags of a mount.  The path is only used if it leads to that
 * mount, and not to another one that covers it.
 */
static int
change_mount_flags(const mounted_fs_t *mf, unsigned long flags)
{
	char path[32];
	int error = 0;
	int fd;

	if ((fd = open(mf->mf_mntpt, O_PATH | O_DIRECTORY | O_CLOEXEC)) < 0)
		return (errno);
	if (mount_id(fd) != mf->mf_id) {
		error = ESTALE;
		goto out;
	}

#ifdef HAVE_MOUNT_SETATTR
	static const struct {
		unsigned long flag;
		uint64_t attr;
	} table[] = {
		{ MS_RDONLY,	MOUNT_ATTR_RDONLY },
		{ MS_NOEXEC,	MOUNT_ATTR_NOEXEC },
		{ MS_NOSUID,	MOUNT_ATTR_NOSUID },
		{ MS_NODEV,	MOUNT_ATTR_NODEV },
	};
	struct mount_attr attr = { 0 };

	for (size_t i = 0; i < ARRAY_SIZE(table); i++) {
		if (((flags ^ mf->mf_flags) & table[i].flag) == 0)
			continue;
		if (flags & table[i].flag)
			attr.attr_set |= table[i].attr;
		else
			attr.attr_clr |= table[i].attr;
	}
	if ((flags ^ mf->mf_flags) & MS_ATIME_MODE) {
		attr.attr_clr |= MOUNT_ATTR__ATIME;
		if (flags & MS_NOATIME)
			attr.attr_set |= MOUNT_ATTR_NOATIME;
		else if (flags & MS_RELATIME)
			attr.attr_set |= MOUNT_ATTR_RELATIME;
		else
			attr.attr_set |= MOUNT_ATTR_STRICTATIME;
	}
	if (mount_setattr(fd, "", AT_EMPTY_PATH, &attr, sizeof (attr)) == 0)
		goto out;
	if (errno != ENOSYS) {
		error = errno;
		goto out;
	}
#endif
	/*
	 * Without mount_setattr(2), a bind remount changes the flags of this
	 * mount alone.  It replaces all of them, so the others are passed too.
	 */
	(void) snprintf(path, sizeof (path), "/proc/self/fd/%d", fd);
	if (mount(NULL, path, NULL, MS_REMOUNT | MS_BIND | flags, NULL) != 0)
		error = errno;
out:
	(void) close(fd);
	return (error);
}

/*
 * The values of the given properties of a file system changed.  Bring the
 * per-mount flags of the mounted descendants and snapshots that inherit them
 * in line.
 *
 * All of these properties are on or off, so a mount whose flag differs from
 * the old value, because of a temporary mount option, already has the new
 * one, and nothing is changed there.
 *
 * The properties are already set, and for the file system itself they are
 * in effect, so a descendant that cannot be changed is only warned about.
 */
void
zfs_mount_setattr_inherited(zfs_handle_t *zhp, uint32_t nspflags)
{
	libzfs_handle_t *hdl = zhp->zfs_hdl;
	mounted_fs_t *list;
	size_t count = mounted_descendants(zhp, &list);
	boolean_t failed = B_FALSE;

	for (size_t i = 0, next; i < count; i = next) {
		zfs_handle_t *child;
		uint32_t inherited = 0;
		char mntpt[ZFS_MAXPROPLEN];
		boolean_t legacy = B_FALSE;

		for (next = i + 1; next < count; next++) {
			if (strcmp(list[i].mf_name, list[next].mf_name) != 0)
				break;
		}

		child = make_dataset_handle(hdl, list[i].mf_name);
		if (child == NULL)
			continue;
		inherited = inherited_namespace_props(zhp, child, nspflags);
		/* Snapshots are always read-only, so atime doesn't matter. */
		if (child->zfs_type == ZFS_TYPE_SNAPSHOT) {
			inherited &= ZFS_MNT_PROP_EXEC | ZFS_MNT_PROP_SETUID |
			    ZFS_MNT_PROP_DEVICES;
		}
		if (inherited == 0) {
			zfs_close(child);
			continue;
		}

		/*
		 * As in zfs_mount_setattr(), all mounts of a legacy file
		 * system follow its properties, but only the first one of
		 * the others, which leaves out bind mounts.  A snapshot has
		 * no mountpoint property, and is like a legacy file system.
		 */
		if (child->zfs_type == ZFS_TYPE_SNAPSHOT)
			legacy = B_TRUE;
		else if (zfs_prop_get(child, ZFS_PROP_MOUNTPOINT, mntpt,
		    sizeof (mntpt), NULL, NULL, 0, B_FALSE) == 0)
			legacy = (strcmp(mntpt, ZFS_MOUNTPOINT_LEGACY) == 0);

		for (size_t m = i; m < (legacy ? next : i + 1); m++) {
			unsigned long flags = changed_mount_flags(child,
			    list[m].mf_flags, inherited);

			/*
			 * nosuid below .zfs can come from the module parameter
			 * zfs_snapshot_no_setuid, so it is never taken away.
			 */
			if (child->zfs_type == ZFS_TYPE_SNAPSHOT &&
			    strstr(list[m].mf_mntpt, "/.zfs/snapshot/") != NULL)
				flags |= list[m].mf_flags & MS_NOSUID;

			if (flags == list[m].mf_flags)
				continue;
			list[m].mf_error = change_mount_flags(&list[m], flags);
			if (list[m].mf_error != 0)
				failed = B_TRUE;
		}
		zfs_close(child);
	}

	if (failed && hdl->libzfs_printerr)
		warn_unchanged_mounts(zhp, list, count);

	free_mounted_descendants(list, count);
}

int
zfs_mount_delegation_check(void)
{
	return ((geteuid() != 0) ? EACCES : 0);
}

/* Called from the tail end of zpool_disable_datasets() */
void
zpool_disable_datasets_os(zpool_handle_t *zhp, boolean_t force)
{
	(void) zhp, (void) force;
}

/* Called from the tail end of zfs_unmount() */
void
zpool_disable_volume_os(const char *name)
{
	(void) name;
}
