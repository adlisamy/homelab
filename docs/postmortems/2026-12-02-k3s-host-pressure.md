# Post-mortem: k3s lab overloading the host (2026-12-02)

## Summary

The 3-node k3s lab made the laptop (15 GiB RAM, one NVMe) swap heavily and
feel slow. The root cause was not k3s itself but **running production-sized
components and defaults on a single machine**: separate etcd and containerd
services, 10 GiB of VM RAM on a 15 GiB host, unbounded workloads, and disk
caching configured twice. The cluster was rebuilt with the same feature set
(Calico, etcd, GitOps, monitoring) at a fraction of the cost.

## Impact

- Host: 8.7 GiB swap in use before the rebuild, `vm.swappiness=60`.
- VMs: 4 + 3 + 3 GiB allocated, node-01 using ~4.1 GiB.
- Guest disk writes around 105 MB/s at idle-ish load on the shared NVMe.

## What went wrong, and the fix

### 1. Rebuilding what k3s already ships

k3s is a single binary that already contains containerd, etcd and the
control plane. The old roles installed apt `containerd` and a separate etcd
on top, then pointed k3s at them.

Old (`k3s_server` config):
```yaml
datastore-endpoint: "http://192.168.56.75:2379"   # plain HTTP, no auth
container-runtime-endpoint: "unix:///run/containerd/containerd.sock"
kubelet-arg: "cgroup-driver=systemd"              # hand-aligned with containerd
```
New:
```yaml
cluster-init: true            # embedded etcd, TLS by default, HA-ready
etcd-snapshot-schedule-cron: "0 */12 * * *"
secrets-encryption: true
```
Cost of the old way: two extra daemons (~0.5-1 GiB RAM), an etcd listening
unauthenticated on the node IP, and the cgroup-driver mismatch that caused
the `ContainerCreating` incident. Lesson: **use the platform's integrated
components unless you have a reason not to; every replaced piece becomes
yours to secure, size and keep compatible.**

### 2. Sizing VMs as if the host were empty

`[4096, 3072, 3072]` = 10 GiB on a 15 GiB laptop that also runs a desktop,
browser and Docker. When the host swaps, every VM page fault becomes NVMe I/O,
so the cluster gets slower exactly when it is busiest.

Fix: `[3072, 2560, 2560]` (8 GiB), a virtio balloon with
`free_page_reporting = "on"` so freed guest RAM goes back to the host, host
`vm.swappiness=10` plus zram. Lesson: **budget the host first**
(host needs + VMs <= ~85% of RAM), then size VMs.

### 3. No resource boundaries inside the cluster

Kubelets had no reservations or eviction thresholds and most pods had no
requests/limits. A busy pod could starve the kubelet or the kernel; the
guest OOM killer, not Kubernetes, decided what died.

Fix (every node):
```yaml
kube-reserved=cpu=200m,memory=256Mi
system-reserved=cpu=100m,memory=256Mi
eviction-hard=memory.available<200Mi,nodefs.available<10%
```
plus requests/limits on Calico, Argo CD, Traefik, cert-manager and the
monitoring stack. Lesson: **requests/limits and kubelet reservations are what
make a small node predictable** (same idea as LimitRange/ResourceQuota, one
level lower).

### 4. Double caching and noisy disks

VM disks used the default cache mode, so data was cached in the guest and
again in the host page cache, which also competes with VM RAM. Inside the
guests, snapd, unattended-upgrades, multipathd and unbounded journald added
background writes; Prometheus kept 7 days at a 15 s scrape interval.

Fix: `cache = "none"`, `io = "native"`, `discard = "unmap"`; weekly
`fstrim`; masked background services; journald capped at 200 MB; Prometheus
3 days / 4 GB / 30 s. Lesson: **on shared storage, I/O you do not need is
latency you pay for everywhere.**

### 5. Calico configured for a generic network

`encapsulation: VXLAN` with a hard-coded `mtu: 1450` wrapped every packet
even though all nodes sit on one L2 bridge.

Fix: `VXLANCrossSubnet` (routed, no encapsulation on the same subnet),
`bgp: Disabled` (no BIRD daemon), MTU auto-detected, single control-plane
replica, plus the `APIServer` CR so `tigerastatus` is fully green.

### 6. Ansible doing extra or fragile work

| Before | Problem | After |
|---|---|---|
| `fuser` lock-wait loop after `apt update` | ran in the wrong order, `apt` already has `lock_timeout` | single `apt` task with `lock_timeout: 600` |
| `stat` then download k3s | version bumps never upgraded, no integrity check | `get_url` with sha256 checksum URL + restart handler |
| Read-only kubeconfig + RBAC on workers | credentials on every node, extra SA/token | removed; admin kubeconfig exported to the laptop |
| `serial: 1` for agents | slower joins for no benefit | agents join in parallel |
| Debug task, commented blocks, `net-tools` | noise | removed |
| No collection pinning | fresh machines fail on missing modules | `requirements.yml` |

### 7. Issues found during the rebuild itself

- **`tigerastatus tiers` degraded**: Calico 3.30+ needs the `APIServer` CR for
  policy tiers. Leaving it out to save ~64 MiB left the operator permanently
  degraded. Lean is fine; incomplete is not.
- **kubeconfig still pointing at 127.0.0.1**: the role used
  `regex_replace('127\.0\.0\.1', ...)`. ansible-core 2.19+ no longer
  unescapes backslashes in Jinja string literals, so the pattern silently never
  matched. Fixed with a plain `replace()` and a backslash-free regex.
  Lesson: **test templating against the Ansible version you actually run**, and
  make roles verify their own result (the role now ends with `kubectl get nodes`,
  which is what caught it).
- **Old kubectl on the host** (v1.29 vs a v1.36 server): outside the supported
  +/-1 minor skew. The role now installs a matching kubectl into `~/.local/bin`.

## Lessons learned (quick reference)

1. Use what the distribution integrates (k3s: containerd, etcd) before adding your own.
2. Budget host RAM first; VMs get what is left, not the other way round.
3. Every node gets kubelet reservations; every workload gets requests/limits.
4. Cache once: `cache=none` on VM disks, trim, cap logs and metrics retention.
5. Match the CNI mode to the network (same L2 -> no encapsulation).
6. No credentials on nodes that do not need them.
7. Pin and verify binaries (checksums) and make version bumps actually upgrade.
8. Every automation step should verify its outcome, not just "changed".

## What went well

- Clean Terraform -> Ansible -> Argo CD separation made a full rebuild a
  ~10-minute, scripted operation (`ops/scripts/rebuild-cluster.sh`).
- Earlier runbooks (cgroup mismatch, dpkg lock) pointed straight at causes.

## Follow-ups

- [ ] Static IPs via libvirt DHCP reservations, so kubeconfig/inventory survive rebuilds
      and the control-plane monitoring targets can be re-enabled.
- [ ] Find and stop the non-lab memory users on the host (Docker containers, desktop apps).
- [ ] Manage Argo CD with Argo CD (Helm values in Git) instead of `kubectl set resources`.
- [ ] Off-VM copy of etcd snapshots.
