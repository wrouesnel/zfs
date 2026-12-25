#!/usr/bin/env bash

######################################################################
# 5b) Check that a pool is imported and mounted at boot.  This is run
#     on a test VM by qemu-5-boot-import.sh.
#
# qemu-5-boot-import-vm.sh setup|check cache|scan
# qemu-5-boot-import-vm.sh cleanup
#
# setup:   have pool "bootimport" on /dev/vdb with a mounted file
#          system and a file in it, to be imported at the next boot by
#          zfs-import-cache.service (the default: a cache file) or by
#          zfs-import-scan.service (no cache file, and the scan unit
#          enabled instead).  Then the caller reboots the VM.
#          With the cache file also two pools on loop devices that are
#          set up 5 and 40 seconds after the boot has begun.
# check:   after the reboot, fail unless that unit ran (it wasn't
#          skipped by a condition), the pool is imported, and its file
#          system is mounted with the file.  The pool that is 5 s late
#          has to be mounted before local-fs.target, the other one
#          later.
# cleanup: destroy the pool, wipe the disk and go back to the preset's
#          import unit, so the tests get a clean disk and no cache file.
#
# Only for systemd: anything else prints a note and exits 0.
######################################################################

set -eu

POOL=bootimport
MODE=${1:?setup|check|cleanup}
UNIT=zfs-import-${2:-cache}.service
DEV=/dev/vdb
CACHE=/etc/zfs/zpool.cache
LATE="5 40"
LATEUNIT=/etc/systemd/system/bootimport-late@.service
UNITS="zfs-import-cache.service zfs-import-scan.service zfs-mount.service"
UNITS="$UNITS zfs-import-late.service zfs-import-late@bootlate40.service"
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
      grep -E 'zfs|ZFS|spl:|udev-trigger' | head -100 || true
  echo "##[endgroup]"
}

# Two pools whose devices come late: /dev/loop5 and /dev/loop40.
setup_late() {
  sudo tee $LATEUNIT >/dev/null <<'EOF'
[Unit]
Description=Device of a late pool, %i s after the start
DefaultDependencies=no

[Service]
Type=simple
RemainAfterExit=yes
ExecStart=/bin/sh -c 'sleep %i; losetup /dev/loop%i /var/tmp/late%i.img'

[Install]
WantedBy=sysinit.target
EOF
  # What is mounted when the boot goes on to local-fs.target?
  sudo tee /etc/systemd/system/bootimport-intime.service >/dev/null <<'EOF'
[Unit]
Description=Which ZFS file systems were mounted in time?
DefaultDependencies=no
After=zfs-import.target zfs-mount.service
Before=local-fs.target

[Service]
Type=oneshot
ExecStart=/bin/sh -c 'grep " zfs " /proc/mounts >/run/bootimport-intime'

[Install]
WantedBy=local-fs.target
EOF
  sudo modprobe loop
  for s in $LATE; do
    sudo truncate -s 256M /var/tmp/late$s.img
    sudo losetup /dev/loop$s /var/tmp/late$s.img
    sudo zpool create -f bootlate$s /dev/loop$s
    sudo systemctl enable bootimport-late@$s.service
  done
  sudo systemctl enable bootimport-intime.service
}

check_late() {
  local rc=0
  if ! grep -q "^bootlate5 " /run/bootimport-intime; then
    echo "::error::boot-import: the pool that was 5 s late wasn't" \
        "mounted before local-fs.target"
    rc=1
  fi
  for _ in $(seq 120); do
    grep -q "^bootlate40 " /proc/mounts && break
    sleep 1
  done
  # One by one: "zpool list" is happy if it finds one of several pools.
  for s in $LATE; do
    if ! sudo zpool list -H -o name,health bootlate$s || \
        ! grep -q "^bootlate$s " /proc/mounts; then
      echo "::error::boot-import: the pool that was $s s late wasn't" \
          "imported and mounted"
      rc=1
    fi
  done
  return $rc
}

cleanup_late() {
  for s in $LATE; do
    sudo systemctl disable bootimport-late@$s.service || true
    sudo zpool destroy -f bootlate$s 2>/dev/null || true
    sudo losetup -d /dev/loop$s 2>/dev/null || true
    sudo rm -f /var/tmp/late$s.img
  done
  sudo systemctl disable bootimport-intime.service || true
  sudo rm -f $LATEUNIT /etc/systemd/system/bootimport-intime.service
  sudo systemctl daemon-reload
}

fail() {
  echo "::error::boot-import: $*"
  report
  exit 1
}

case "$MODE" in
setup)
  if [ "$UNIT" = zfs-import-cache.service ]; then
    # So far this VM booted with the packages and no pool.
    echo "boot-import: without a pool, zfs-zed.service is" \
        "$(systemctl is-active zfs-zed.service || true)"
    # The packages enable the import units through the preset.  A plain
    # 'make install' doesn't, so apply it as an administrator would.
    if ! systemctl -q is-enabled $UNIT; then
      echo "boot-import: $UNIT not enabled, applying the ZFS presets"
      sudo systemctl preset $UNIT zfs-import.target zfs-mount.service \
          zfs.target
    fi
  else
    sudo systemctl disable zfs-import-cache.service
    sudo systemctl enable $UNIT
  fi
  for u in $UNIT zfs-import.target zfs-mount.service zfs.target; do
    echo "boot-import: $u is $(systemctl is-enabled $u 2>&1)"
  done
  sudo modprobe zfs
  sudo zpool destroy -f $POOL 2>/dev/null || true
  sudo zpool create -f $POOL $DEV
  sudo zfs create $POOL/fs
  echo "$POOL" | sudo tee /$POOL/fs/marker >/dev/null
  if [ "$UNIT" = zfs-import-cache.service ]; then
    setup_late
    test -s $CACHE || fail "zpool create didn't write $CACHE"
  else
    sudo zpool set cachefile=none $POOL
    sudo rm -f $CACHE
  fi
  sudo udevadm settle
  sync
  echo "boot-import: pool $POOL on $DEV, ready for $UNIT"
  ;;
check)
  rc=0
  cond=$(systemctl show -p ConditionResult --value $UNIT)
  state=$(systemctl show -p ActiveState --value $UNIT)
  if [ "$cond" != "yes" ] || [ "$state" != "active" ]; then
    echo "::error::boot-import: $UNIT didn't run" \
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
  if [ "$UNIT" = zfs-import-cache.service ]; then
    check_late || rc=1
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
  echo "boot-import: OK, $POOL imported by $UNIT and mounted"
  report
  if [ "$UNIT" = zfs-import-cache.service ]; then
    cleanup_late
  fi
  ;;
cleanup)
  sudo modprobe zfs
  [ ! -e $LATEUNIT ] || cleanup_late
  if ! sudo zpool list -H $POOL >/dev/null 2>&1; then
    sudo zpool import -f -N $POOL >/dev/null 2>&1 || true
  fi
  sudo zpool destroy -f $POOL 2>/dev/null || true
  sudo zpool labelclear -f ${DEV}1 2>/dev/null || true
  sudo wipefs -aq $DEV
  sudo rm -f $CACHE
  sudo systemctl preset zfs-import-cache.service zfs-import-scan.service
  sudo udevadm settle
  echo "boot-import: pool $POOL destroyed, $DEV wiped"
  ;;
*)
  echo "usage: $0 setup|check cache|scan; $0 cleanup" >&2
  exit 2
  ;;
esac
