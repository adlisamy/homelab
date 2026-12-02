#!/usr/bin/env bash
# Host (laptop) tuning for running the 3-node k3s lab without swapping.
# Review, then run once with: sudo ops/scripts/host-tuning.sh
# Idempotent. Revert by deleting /etc/sysctl.d/90-homelab-host.conf and
# /etc/default/zramswap, then reboot.
set -euo pipefail

[[ $EUID -eq 0 ]] || { echo "run with sudo" >&2; exit 1; }

# 1. Prefer dropping page cache over swapping VM memory to the NVMe.
cat > /etc/sysctl.d/90-homelab-host.conf <<'EOF'
vm.swappiness = 10
vm.vfs_cache_pressure = 50
vm.dirty_background_bytes = 67108864
vm.dirty_bytes = 268435456
EOF
sysctl --system >/dev/null

# 2. Compressed swap in RAM (zram) instead of hitting the disk first.
if ! dpkg -s zram-tools >/dev/null 2>&1; then
  apt-get update -qq && apt-get install -y -qq zram-tools
fi
cat > /etc/default/zramswap <<'EOF'
ALGO=zstd
PERCENT=25
PRIORITY=100
EOF
systemctl restart zramswap

# 3. KSM merges identical pages across the three Ubuntu guests.
if [[ -w /sys/kernel/mm/ksm/run ]]; then
  echo 1 > /sys/kernel/mm/ksm/run
  echo 1000 > /sys/kernel/mm/ksm/pages_to_scan
  echo 50 > /sys/kernel/mm/ksm/sleep_millisecs
fi

# 4. Report other Kubernetes/container runtimes still running on the host.
for unit in snap.microk8s.daemon-kubelite docker containerd; do
  if systemctl is-active --quiet "$unit" 2>/dev/null; then
    echo "NOTE: $unit is running on the host and competes with the lab VMs."
    echo "      Stop it with: sudo systemctl disable --now $unit"
  fi
done

swapon --show
free -h
