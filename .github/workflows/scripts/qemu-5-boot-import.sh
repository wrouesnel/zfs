#!/usr/bin/env bash

######################################################################
# 5b) Check that the installed packages import a pool at boot.
#
# On vm1: create a pool with a cache file on its test disk, reboot,
# and check that zfs-import-cache.service imported it and the file
# system is mounted (qemu-5-boot-import-vm.sh), and that some pools
# whose devices come late are imported, too.  Then do the same with
# no cache file and zfs-import-scan.service.  Last, destroy the pool
# and wipe the disk again before the tests format it.  This is the
# first boot-time import CI sees: the tests load the module by hand.
#
# Each wait for a reboot ends after 3 minutes, so that the step fails
# with a message before its own time limit in zfs-qemu.yml.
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
  timeout 10 ssh -o ConnectTimeout=5 zfs@$VM \
    cat /proc/sys/kernel/random/boot_id 2>/dev/null
}

# Wait up to $2 seconds for a boot ID other than $1.
wait_boot() {
  local new end=$((SECONDS + $2))
  while [ $SECONDS -lt $end ]; do
    new=$(bootid) || new=""
    [ -n "$new" ] && [ "$new" != "$1" ] && return 0
    sleep 3
  done
  return 1
}

reboot_vm() {
  local old
  old=$(bootid)
  ssh zfs@$VM sudo systemctl reboot || true
  wait_boot "$old" 180 && return 0
  echo "::error::boot-import: $VM didn't come back after the reboot" | \
    tee -a $LOG
  # The pool may be what keeps it from booting.  Wipe the test disk from
  # here and start the VM again, so that it can still run its tests.
  # (Its console log ends here.)
  sudo virsh destroy $VM || true
  sudo blkdiscard -f /dev/zvol/zpool/$VM-tests || true
  sudo virsh start $VM || true
  wait_boot "$old" 120 || \
    echo "boot-import: $VM is still down with an empty disk" | tee -a $LOG
  return 1
}

# virt-install defines the VM so that its first reboot powers it off.
sudo virsh set-lifecycle-action $VM reboot restart --live

rc=0
for unit in cache scan; do
  vmrun setup $unit && reboot_vm || { rc=1; break; }
  vmrun check $unit || rc=1
done
# Leave the test disk empty whatever happened.
vmrun cleanup || true

if [ $rc -ne 0 ]; then
  echo ":x: Pool not imported at boot on $OS (boot-import.txt)" \
    >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
fi
exit $rc
