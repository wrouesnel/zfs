#!/bin/bash
#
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

#
# Make older_module.zsend.bz2, in two runs as root with an unused FILE:
#   make-older-module-stream.sh new FILE    with a module that records
#                                           directory entry cookies
#   make-older-module-stream.sh old FILE    with one that doesn't; it writes
#                                           FILE.zsend.bz2
# The committed stream was made with OpenZFS 2.4.1 (Ubuntu's 2.4.1-1ubuntu5.1)
# as the old one.
#
[[ $# -eq 2 ]] || { echo "Usage: $0 new|old <file>" >&2; exit 1; }
set -eux
file=$2
mnt=$file.mnt
pool=oldermodule

case $1 in
new)
	truncate -s 512M "$file"
	# features that the old module can open
	zpool create -o cachefile=none -O mountpoint="$mnt" -O atime=off \
	    -o compatibility=/usr/share/zfs/compatibility.d/openzfs-2.2 \
	    "$pool" "$file"
	zfs create "$pool/fs"
	cd "$mnt/fs"
	mkdir small big other tmp
	mkdir {small,big}/Dir{1..8}
	touch big/pad
	for i in {0..2499}; do ln big/pad big/link"$i"; done
	yes one | head -c 300000 >tmp/f1
	cd /
	zpool export "$pool"
	;;
old)
	zpool import -d "$file" -o cachefile=none "$pool"
	cd "$mnt/fs"
	for d in small big; do
		mv "$d/Dir5" "$d/StaleRenamed"
		mv "$d/Dir6" "other/StaleMoved-$d"
		mv "$d/Dir7" "$d/StaleReused"
		mv "$d/Dir8" "$d/StaleAgain"
		mkdir "$d/Unrecorded" "$d/Unrecorded2" "$d/Unrecorded3"
		touch "$d/UnrecordedFile" "$d/UnrecordedFile2"
	done
	mkdir -p big/Unrecorded/sub data solo
	mv tmp/f1 data/f1
	rmdir tmp
	yes zero | head -c 300000 >data/f0
	yes two | head -c 300000 >data/f2
	ln data/f2 big/link
	ln -s Dir1 big/sym
	mkdir -p perm/theirs perm/mine perm/robind perm/idmap/mapped
	touch perm/mine/theirs.f perm/robind/f
	cd /
	zfs snapshot "$pool/fs@older"
	zfs send "$pool/fs@older" | bzip2 -9 >"$file.zsend.bz2"
	zpool destroy "$pool"
	;;
*)
	echo "$0: new or old, not $1" >&2
	exit 1
	;;
esac
