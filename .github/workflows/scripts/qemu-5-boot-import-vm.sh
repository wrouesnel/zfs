#!/usr/bin/env bash

######################################################################
# 5b) Check that a pool is imported and mounted at boot.  This is run
#     on a test VM by qemu-5-boot-import.sh.
#
# qemu-5-boot-import-vm.sh setup|check|cleanup [DEVICE]
#
# setup:   create pool "bootimport" on DEVICE (default /dev/vdb) with
#          the default cache file, and a mounted file system with a
#          file in it.  Then the caller reboots the VM.
# check:   after the reboot, fail unless zfs-import-cache.service
#          ran (it wasn't skipped by a condition), the pool is
#          imported, and its file system is mounted with the file.
# cleanup: destroy the pool and wipe DEVICE so the tests get a clean
#          disk and no cache file.
#
# Only for systemd: anything else prints a note and exits 0.
######################################################################

set -eu

POOL=bootimport
MODE=${1:?setup|check|cleanup}
DEV=${2:-/dev/vdb}
CACHE=/etc/zfs/zpool.cache
UNITS="zfs-import-cache.service zfs-import-scan.service zfs-mount.service"
export PATH="$PATH:/sbin:/usr/sbin:/usr/local/sbin"

if [ ! -d /run/systemd/system ]; then
  echo "boot-import: not booted with systemd, nothing to check"
  exit 0
fi

# Show what systemd did with the ZFS units this boot.
report() {
  echo "##[group]boot-import: unit status and journal"
  for u in $UNITS; do
    echo "$u: $(systemctl show -p ActiveState -p Result \
        -p ConditionResult $u 2>/dev/null | tr '\n' ' ')"
  done
  sudo systemctl status --no-pager $UNITS 2>&1 || true
  sudo journalctl -b --no-pager -o short-monotonic 2>/dev/null | \
      grep -E 'zfs|ZFS|spl:|udev-(settle|trigger)' | head -100 || true
  echo "##[endgroup]"
}

fail() {
  echo "::error::boot-import: $*"
  report
  exit 1
}

case "$MODE" in
setup)
  # So far this VM booted with the packages and no pool.
  echo "boot-import: without a pool, zfs-zed.service is" \
      "$(systemctl is-active zfs-zed.service || true)"
  sudo modprobe zfs
  # The packages enable the import units through the preset.  A plain
  # 'make install' doesn't, so apply it as an administrator would.
  if ! systemctl -q is-enabled zfs-import-cache.service; then
    echo "boot-import: zfs-import-cache.service not enabled," \
        "applying the ZFS presets"
    sudo systemctl preset zfs-import-cache.service zfs-import.target \
        zfs-mount.service zfs.target
  fi
  for u in zfs-import-cache.service zfs-import.target zfs-mount.service \
      zfs.target; do
    echo "boot-import: $u is $(systemctl is-enabled $u 2>&1)"
  done
  sudo zpool create -f $POOL "$DEV"
  sudo zfs create $POOL/fs
  echo "$POOL" | sudo tee /$POOL/fs/marker >/dev/null
  test -s $CACHE || fail "zpool create didn't write $CACHE"
  sudo udevadm settle
  sync
  echo "boot-import: pool $POOL created on $DEV, ready for reboot"
  ;;
check)
  rc=0
  cond=$(systemctl show -p ConditionResult --value zfs-import-cache.service)
  state=$(systemctl show -p ActiveState --value zfs-import-cache.service)
  if [ "$cond" != "yes" ] || [ "$state" != "active" ]; then
    echo "::error::boot-import: zfs-import-cache.service didn't run" \
        "(ConditionResult=$cond ActiveState=$state)"
    rc=1
  fi
  if ! sudo zpool list -H -o name,health $POOL; then
    echo "::error::boot-import: pool $POOL wasn't imported at boot"
    rc=1
  elif [ "$(sudo zfs get -H -o value mounted $POOL/fs)" != "yes" ] || \
      [ "$(cat /$POOL/fs/marker 2>/dev/null)" != "$POOL" ]; then
    echo "::error::boot-import: $POOL/fs wasn't mounted at boot"
    rc=1
  fi
  # A ZFS unit skipped because the module wasn't loaded yet, in the
  # initramfs too: an initramfs whose udev loads zfs can hide this from
  # the checks above.  (systemd 249 and older don't name the condition.)
  skips=$(sudo journalctl -b --no-pager -o cat 2>/dev/null | grep -E \
      'skipped.*ConditionPathIsDirectory=/sys/module/zfs' || true)
  if [ -n "$skips" ]; then
    echo "::error::boot-import: ZFS units skipped because the module" \
        "wasn't loaded:"
    echo "$skips"
    rc=1
  fi
  [ $rc -eq 0 ] || fail "pool not imported and mounted at boot"
  echo "boot-import: OK, $POOL imported by zfs-import-cache.service" \
      "and mounted"
  report
  ;;
cleanup)
  sudo modprobe zfs
  if ! sudo zpool list -H $POOL >/dev/null 2>&1; then
    sudo zpool import -f -N $POOL >/dev/null 2>&1 || true
  fi
  sudo zpool destroy -f $POOL 2>/dev/null || true
  sudo zpool labelclear -f "${DEV}1" 2>/dev/null || true
  sudo wipefs -aq "$DEV"
  sudo rm -f $CACHE
  sudo udevadm settle
  echo "boot-import: pool $POOL destroyed, $DEV wiped"
  ;;
*)
  echo "usage: $0 setup|check|cleanup [DEVICE]" >&2
  exit 2
  ;;
esac
