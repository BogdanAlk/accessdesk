#!/usr/bin/env bash
set -e
sudo systemctl start libvirtd.service
if ! virsh -c qemu:///system net-info default 2>/dev/null | grep -q '^Active: *yes'; then
  if ! sudo virsh net-start default 2>/dev/null; then
    sudo ip link set virbr0 down 2>/dev/null || true
    sudo ip link delete virbr0 2>/dev/null || true
    sudo virsh net-start default
  fi
fi
virsh -c qemu:///system net-list --all
virsh -c qemu:///system list --all
