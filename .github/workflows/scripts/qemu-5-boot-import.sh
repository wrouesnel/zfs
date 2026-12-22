#!/usr/bin/env bash

######################################################################
# 5b) Check that the installed packages import a pool at boot.
#
# On vm1: create a pool with a cache file on its test disk, reboot,
# and check that zfs-import-cache.service imported it and the file
# system is mounted (qemu-5-boot-import-vm.sh).  Then destroy the pool
# and wipe the disk again before the tests format it.  This is the
# first boot-time import CI sees: the tests load the module by hand.
######################################################################

set -eu

source /var/tmp/env.txt

VM=vm1
SCRIPT='$HOME/zfs/.github/workflows/scripts/qemu-5-boot-import-vm.sh'
LOG=/var/tmp/boot-import.txt

case "$OS" in
  freebsd*|alpine*)
    echo "boot-import: $OS doesn't use the systemd units, skipped" | tee $LOG
    exit 0
    ;;
esac

vmrun() {
  ssh zfs@$VM "$SCRIPT $*" 2>&1 | tee -a $LOG
  return ${PIPESTATUS[0]}
}

bootid() {
  ssh -o ConnectTimeout=5 zfs@$VM cat /proc/sys/kernel/random/boot_id \
    2>/dev/null
}

rc=0
vmrun setup || rc=$?
if [ $rc -eq 0 ]; then
  # virt-install defines the VM so that its first reboot powers it off.
  sudo virsh set-lifecycle-action $VM reboot restart --live
  old=$(bootid)
  ssh zfs@$VM sudo systemctl reboot || true
  # Wait for the VM to come back with a new boot ID (5 min at most).
  for ((t=0; t<60; t++)); do
    sleep 5
    new=$(bootid) || continue
    [ -n "$new" ] && [ "$new" != "$old" ] && break
  done
  if [ -z "${new:-}" ] || [ "$new" = "$old" ]; then
    echo "::error::boot-import: $VM didn't come back after the reboot" | \
      tee -a $LOG
    exit 1
  fi
  vmrun check || rc=$?
fi
# Leave the test disk empty whatever happened.
vmrun cleanup || true

if [ $rc -ne 0 ]; then
  echo ":x: Pool not imported at boot on $OS (boot-import.txt)" \
    >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
fi
exit $rc
