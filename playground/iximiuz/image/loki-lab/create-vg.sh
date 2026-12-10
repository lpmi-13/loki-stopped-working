#!/bin/bash
# Put the machine's blank second disk into LVM volume group "lokivg", which
# backs the openebs-lvm StorageClass. Runs once per boot, before k3s.
set -euo pipefail

modprobe dm_mod 2>/dev/null || true
if vgs lokivg >/dev/null 2>&1; then
  exit 0
fi

disk=""
for _ in $(seq 1 30); do
  for d in /dev/vd[b-z] /dev/sd[b-z]; do
    [ -b "$d" ] || continue
    # Blank: no partitions, no filesystem or LVM signature, not mounted.
    [ "$(lsblk -nr -o NAME "$d" | wc -l)" = 1 ] || continue
    [ -z "$(lsblk -nr -o FSTYPE,MOUNTPOINT "$d" | tr -d ' \n')" ] || continue
    disk="$d"
    break 2
  done
  sleep 1
done
[ -n "$disk" ] || { echo "no blank disk found for volume group lokivg" >&2; exit 1; }

pvcreate -q "$disk"
vgcreate -q lokivg "$disk"
vgs lokivg
