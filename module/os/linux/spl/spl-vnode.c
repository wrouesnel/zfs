// SPDX-License-Identifier: GPL-2.0-or-later
/*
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
 *
 *  Solaris Porting Layer (SPL) path based rename and unlink.
 *
 *  These do what renameat(2) and unlinkat(2) do for a path in the
 *  kernel's own namespace, using only the public VFS interfaces that
 *  in-kernel users such as nfsd and ksmbd use: kern_path() on the
 *  parent directory, a lookup of the last component under the parent's
 *  lock, mnt_want_write() for write access and freeze protection, then
 *  vfs_rename() or vfs_unlink().
 */

#include <sys/types.h>
#include <sys/cred.h>
#include <sys/kmem.h>
#include <sys/vnode.h>
#include <linux/fs.h>
#include <linux/mount.h>
#include <linux/namei.h>

/*
 * Split "path" into a newly allocated copy of its parent directory
 * (*dirp, free with kmem_strfree()) and a pointer to its last component
 * within "path" (*namep).  Only absolute paths with a real last
 * component are accepted.
 */
static int
spl_vfs_split(const char *path, char **dirp, const char **namep)
{
	const char *slash;
	char *dir;

	if (path == NULL || path[0] != '/')
		return (EINVAL);

	slash = strrchr(path, '/');
	if (slash[1] == '\0' || strcmp(slash + 1, ".") == 0 ||
	    strcmp(slash + 1, "..") == 0)
		return (EINVAL);

	dir = kmem_strdup(path);
	if (slash == path)
		dir[1] = '\0';
	else
		dir[slash - path] = '\0';

	*dirp = dir;
	*namep = slash + 1;
	return (0);
}

static inline void *
spl_vfs_idmap(void)
{
	return (zfs_get_init_idmap());
}

#if !defined(HAVE_START_RENAMING) || !defined(HAVE_START_REMOVING)
/*
 * Look up "name" in "parent", whose inode the caller has locked.
 */
static struct dentry *
spl_vfs_lookup(const char *name, struct dentry *parent)
{
#if defined(HAVE_LOOKUP_NOPERM)
	struct qstr q = QSTR_INIT(name, strlen(name));

	return (lookup_noperm(&q, parent));
#else
	return (lookup_one_len(name, parent, strlen(name)));
#endif
}
#endif

#if !defined(HAVE_START_RENAMING)
static int
spl_vfs_do_rename(struct dentry *dir, struct dentry *old, struct dentry *new)
{
#if defined(HAVE_VFS_RENAMEDATA)
	struct renamedata rd = { };

#if defined(HAVE_RENAMEDATA_MNT_IDMAP)
	rd.mnt_idmap = spl_vfs_idmap();
#elif defined(HAVE_RENAMEDATA_OLD_MNT_IDMAP)
	rd.old_mnt_idmap = spl_vfs_idmap();
	rd.new_mnt_idmap = spl_vfs_idmap();
#elif defined(HAVE_RENAMEDATA_OLD_MNT_USERNS)
	rd.old_mnt_userns = spl_vfs_idmap();
	rd.new_mnt_userns = spl_vfs_idmap();
#endif
#if defined(HAVE_RENAMEDATA_OLD_PARENT)
	rd.old_parent = dir;
	rd.new_parent = dir;
#else
	rd.old_dir = d_inode(dir);
	rd.new_dir = d_inode(dir);
#endif
	rd.old_dentry = old;
	rd.new_dentry = new;
	return (vfs_rename(&rd));
#else
	return (vfs_rename(d_inode(dir), old, d_inode(dir), new, NULL, 0));
#endif
}
#endif

/*
 * Rename "fname" to "tname" in directory "dir", replacing "tname" if it
 * exists.  The caller holds write access to the mount.
 */
static int
spl_vfs_rename_in(struct dentry *dir, const char *fname, const char *tname)
{
#if defined(HAVE_START_RENAMING)
	struct renamedata rd = { };
	struct qstr oq = QSTR_INIT(fname, strlen(fname));
	struct qstr nq = QSTR_INIT(tname, strlen(tname));
	int error;

	rd.mnt_idmap = spl_vfs_idmap();
	rd.old_parent = dir;
	rd.new_parent = dir;
	error = start_renaming(&rd, 0, &oq, &nq);
	if (error == 0) {
		error = vfs_rename(&rd);
		end_renaming(&rd);
	}
	return (-error);
#else
	struct dentry *old, *new;
	int error;

	/* Same directory: lock_rename() just locks it. */
	(void) lock_rename(dir, dir);

	old = spl_vfs_lookup(fname, dir);
	if (IS_ERR(old)) {
		error = -PTR_ERR(old);
		goto out;
	}
	if (d_is_negative(old)) {
		error = ENOENT;
		goto out_old;
	}
	new = spl_vfs_lookup(tname, dir);
	if (IS_ERR(new)) {
		error = -PTR_ERR(new);
		goto out_old;
	}
	error = -spl_vfs_do_rename(dir, old, new);
	dput(new);
out_old:
	dput(old);
out:
	unlock_rename(dir, dir);
	return (error);
#endif
}

/*
 * Remove the non-directory "name" from directory "dir".  The caller holds
 * write access to the mount.
 */
static int
spl_vfs_unlink_in(struct dentry *dir, const char *name)
{
	struct dentry *victim;
	int error;

#if defined(HAVE_START_REMOVING)
	struct qstr q = QSTR_INIT(name, strlen(name));

	victim = start_removing(spl_vfs_idmap(), dir, &q);
	if (IS_ERR(victim))
		return (-PTR_ERR(victim));
	if (d_is_dir(victim))
		error = EISDIR;
	else
		error = -vfs_unlink(spl_vfs_idmap(), d_inode(dir), victim,
		    NULL);
	end_removing(victim);
#else
	inode_lock_nested(d_inode(dir), I_MUTEX_PARENT);
	victim = spl_vfs_lookup(name, dir);
	if (IS_ERR(victim)) {
		error = -PTR_ERR(victim);
	} else {
		if (d_is_negative(victim))
			error = ENOENT;
		else if (d_is_dir(victim))
			error = EISDIR;
		else
#if defined(HAVE_IDMAP_MNTIDMAP) || defined(HAVE_IDMAP_USERNS)
			error = -vfs_unlink(spl_vfs_idmap(), d_inode(dir),
			    victim, NULL);
#else
			error = -vfs_unlink(d_inode(dir), victim, NULL);
#endif
		dput(victim);
	}
	inode_unlock(d_inode(dir));
#endif
	return (error);
}

/*
 * Rename "from" to "to", replacing "to" if it exists, as "cr".  Both
 * must be absolute paths in the same directory.  Returns 0 or an errno.
 */
int
spl_vfs_rename(const char *from, const char *to, struct cred *cr)
{
	char *fdir = NULL, *tdir = NULL;
	const char *fname, *tname;
	const struct cred *saved;
	struct path dpath;
	int error;

	error = spl_vfs_split(from, &fdir, &fname);
	if (error == 0)
		error = spl_vfs_split(to, &tdir, &tname);
	if (error == 0 && strcmp(fdir, tdir) != 0)
		error = EXDEV;
	if (error != 0)
		goto out_free;

	saved = override_creds(cr);

	error = -kern_path(fdir, LOOKUP_FOLLOW | LOOKUP_DIRECTORY, &dpath);
	if (error != 0)
		goto out_creds;

	error = -mnt_want_write(dpath.mnt);
	if (error != 0)
		goto out_path;

	error = spl_vfs_rename_in(dpath.dentry, fname, tname);

	mnt_drop_write(dpath.mnt);
out_path:
	path_put(&dpath);
out_creds:
	revert_creds(saved);
out_free:
	if (fdir != NULL)
		kmem_strfree(fdir);
	if (tdir != NULL)
		kmem_strfree(tdir);
	return (error);
}
EXPORT_SYMBOL(spl_vfs_rename);

/*
 * Remove the non-directory "path" (absolute) as "cr".  Returns 0 or an
 * errno.
 */
int
spl_vfs_unlink(const char *path, struct cred *cr)
{
	char *dirpath = NULL;
	const char *name;
	const struct cred *saved;
	struct path dpath;
	int error;

	error = spl_vfs_split(path, &dirpath, &name);
	if (error != 0)
		return (error);

	saved = override_creds(cr);

	error = -kern_path(dirpath, LOOKUP_FOLLOW | LOOKUP_DIRECTORY, &dpath);
	if (error != 0)
		goto out_creds;

	error = -mnt_want_write(dpath.mnt);
	if (error != 0)
		goto out_path;

	error = spl_vfs_unlink_in(dpath.dentry, name);

	mnt_drop_write(dpath.mnt);
out_path:
	path_put(&dpath);
out_creds:
	revert_creds(saved);
	kmem_strfree(dirpath);
	return (error);
}
EXPORT_SYMBOL(spl_vfs_unlink);
