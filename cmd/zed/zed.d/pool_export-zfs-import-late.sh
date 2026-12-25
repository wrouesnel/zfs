#!/bin/sh
# shellcheck disable=SC2154
#
# The administrator exported a pool: don't import it when a device appears that
# zfs-import-late@.service is still waiting for.

command -v systemctl >/dev/null 2>&1 || exit 0
systemctl --no-block stop "$(systemd-escape \
    --template=zfs-import-late@.service -- "${ZEVENT_POOL}")"
