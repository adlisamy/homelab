# Post-mortem: control-plane OOM loop after adding Vault and ESO (2026-12-03)

## Summary

About an hour after Vault and External Secrets Operator (ESO) were added, the
API server stopped answering (`TLS handshake timeout`), Grafana stayed
Pending and Loki crash-looped. The trigger was a memory squeeze at two levels
at once: the host was swapping because non-lab workloads were running next to
the VMs, and the control-plane VM (k3s-node-01, 3 GiB, no swap) entered an
OOM loop with the Argo CD application controller.

## Timeline (CET)

| Time | Event |
|---|---|
| ~11:15 | Vault and ESO committed; synced after push |
| ~12:00 | Secrets seeded in Vault, ExternalSecrets syncing |
| 12:23 | Argo CD and the monitoring stack slow, API server unstable |
| 12:28 | Host: 13 Gi used, 1.2 Gi available, 15 Gi swap in use. node-02 memory requests at 94 % |
| 12:35 | Host kernel OOM-kills Brave (global OOM) |
| 12:38 | node-01 kernel OOM-kills `argocd-application-controller` (~390 MiB RSS); load average 68 |
| 12:40 | Controller scaled to 0, Kargo scaled to 0; load drops |

## Root cause chain

1. **Host overcommitted again.** MicroK8s (still installed, see the
   2026-12-02 follow-ups) and 7 Docker containers ran next to the 8 GiB of VMs.
   The host swapped ~15 Gi; guest memory paged out to NVMe, so every guest got
   slow at once.
2. **The control-plane node had no headroom.** node-01 runs the k3s server
   (~1 GiB: API server, etcd, controllers) plus Argo CD. The Argo CD
   controller requested 256 Mi but used ~400 Mi, so the scheduler believed
   the node had room it did not have.
3. **More cluster to cache.** ESO added 25 CRDs (~2 MB of OpenAPI schema; the
   two store CRDs are ~720 KB each). The API server holds and re-aggregates
   those schemas, and the Argo CD controller watches and caches every
   resource type.
4. **The feedback loop.** OOM kill -> controller restart -> full resync with
   default concurrency (20 status processors, 20 kubectl forks) -> memory
   and API spike -> OOM kill. Kubelet soft eviction (350 Mi, 1 min grace) is
   too slow for spikes of this speed; the kernel acted first.

## Fixes

- Host: MicroK8s stopped, containers stopped, swap drained.
- `argocd-cmd-params-cm`: status processors 5, operation processors 2,
  kubectl parallelism 5, repo-server parallelism 2.
- Ansible `argocd_bootstrap`: controller request 512 Mi (what it really
  uses), and the controller and repo-server prefer agent nodes.
- ESO: only the CRDs in use; cluster/push-secret/cluster-generator
  CRDs and reconcilers off (25 -> 21 CRDs, ~330 KB less schema).

## Lessons learned

1. **Requests must match reality.** The scheduler only sees requests; a
   request far below actual usage hides overcommitment until the OOM killer
   finds it.
2. **Protect the control plane.** On a small cluster the server node should
   run the control plane and little else; anything whose memory grows with
   cluster size belongs on the agents.
3. **Defaults are sized for fleets.** Controller concurrency defaults assume
   large nodes; a homelab needs them turned down.
4. **Every CRD has a cost**, even with zero instances: API server memory,
   OpenAPI aggregation, and a watch in every controller that caches the whole
   cluster. Install only what you use.
5. **Finish the follow-ups.** The MicroK8s item from yesterday was the first
   domino today.

## Follow-ups

- [ ] Remove MicroK8s from the host (`sudo snap remove microk8s`).
- [ ] Shrink the 20 GiB swapfile (zram + 2-4 GiB is enough).
- [ ] Manage Argo CD with Argo CD (Kustomize app over the pinned
      `install.yaml`), so requests, placement and params live in one place.
      Not done during the incident: it also takes over `argocd-cm`.
- [ ] Measure with `kubectl top` and set requests on the monitoring stack from
      real usage; decide whether Tempo stays before phase 5.
- [ ] Alert on node memory (`node_memory_MemAvailable_bytes` below 15 %)
      so this shows up before the OOM killer.
