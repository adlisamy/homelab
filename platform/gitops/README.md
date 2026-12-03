# Platform GitOps

This directory is the hand-off point between imperative bootstrap and
continuous reconciliation.

- Ansible (and k3s) stop at the cluster runtime and the one-time Argo CD
  install. See `infra/ansible/playbooks/platform-bootstrap.yaml` and
  `infra/ansible/roles/argocd_bootstrap/tasks/main.yaml`.
- Everything after that - CRDs, operators, platform services, application
  manifests - is reconciled by Argo CD **from Git**, not pushed by Ansible.

## Layout

```
platform/gitops/
  root-app.yaml          # app-of-apps root; the only object applied by hand
  apps/                  # one Argo CD Application per platform area
    gateway-api.yaml     # Gateway API CRDs (cluster-scoped)
    cert-manager.yaml    # operator, from the upstream Helm chart
    monitoring.yaml      # Prometheus + Grafana, from kube-prometheus-stack
    loki.yaml            # log store
    tempo.yaml           # trace store
    alloy.yaml           # pod log and OTLP trace collector
    traefik.yaml         # ingress + Gateway API controller (Helm chart)
    kargo.yaml           # Kargo promotion engine (OCI chart, values in kargo/)
    vault.yaml           # HashiCorp Vault, Raft storage (values in vault/)
    external-secrets.yaml # External Secrets Operator (values in external-secrets/)
    security.yaml        # -> platform/security  (ClusterIssuers / TLS)
    gateways.yaml        # -> apps/gateways      (Gateway / HTTPRoute)
    secrets.yaml         # -> platform/secrets   (ClusterSecretStore / ExternalSecrets)

platform/ingress/        # Traefik routing config (TLSOption, Middleware)
platform/security/       # cert-manager configuration (ClusterIssuer)
apps/gateways/           # Gateway API objects for applications
```

The split follows the repository's existing directory intent: Ansible remains
under `infra/`, in-cluster platform services under `platform/`, and workloads
under `apps/`.

## Why an app-of-apps

`root-app.yaml` points Argo CD at `platform/gitops/apps/`; each file there is
an `Application` for one area. Adding a platform service is therefore a Git
change (a new file plus its manifests), never an Ansible task. `sync-wave`
annotations order the roll-out: operators first (`0`), then their CRDs'
consumers (`1`), then Gateway API routes (`2`).

## Prerequisites before the first sync

1. **A Git remote Argo CD can reach.** The manifests point at
   `git@github.com:adlisamy/homelab.git` (SSH), branch `main`. If the repo
   moves, change it in `root-app.yaml` and under `apps/`:

   ```sh
   REPO_URL=git@github.com:<org>/<repo>.git
   grep -rl 'adlisamy/homelab' platform/gitops | xargs sed -i "s#git@github.com:adlisamy/homelab.git#${REPO_URL}#"
   ```

2. **Repository credential.** The repository is private, so Argo CD
   authenticates with an SSH deploy key:

   - the public half of `~/.ssh/argocd_homelab_deploy.pub` is added to the
     repository as a **read-only deploy key**;
   - the private half lives in the `repo-homelab` Secret in the `argocd`
     namespace, labelled `argocd.argoproj.io/secret-type=repository`:

     ```sh
     kubectl -n argocd create secret generic repo-homelab \
       --from-literal=type=git \
       --from-literal=url=git@github.com:adlisamy/homelab.git \
       --from-file=sshPrivateKey=$HOME/.ssh/argocd_homelab_deploy
     kubectl -n argocd label secret repo-homelab argocd.argoproj.io/secret-type=repository
     ```

   This hand-made Secret is only needed on a fresh cluster. Once Vault and
   ESO are running, the `repo-homelab` ExternalSecret adopts it and the key
   comes from Vault (`kv/platform/argocd/repo-homelab`, see
   `docs/runbooks/external-secrets.md`).

   The private key is never committed (it lives outside the repository), and
   `ssh_known_hosts` is unnecessary because Argo CD's repo-server already
   bundles GitHub's host keys.

3. **The commit pushed to that branch.** Argo CD reads `targetRevision: main`,
   so the manifests above must exist on `main`.

## Bootstrap

Apply the root application once, from a host with cluster-admin access:

```sh
kubectl apply -f platform/gitops/root-app.yaml
```

Argo CD then creates `gateway-api`, `cert-manager`, `monitoring`, `traefik`,
`platform-security` and `platform-gateways` itself, and keeps them in sync.

## Verifying without applying

Every manifest here is a plain Kubernetes object. Validate against the live
cluster with a server-side dry run:

```sh
kubectl apply --dry-run=server -f platform/gitops/root-app.yaml
kubectl apply --dry-run=server -f platform/gitops/apps/
kubectl apply --dry-run=server -f apps/gateways/
```

## Ingress controller ownership

Traefik is **not** a k3s addon here. `traefik.yaml` installs the upstream
chart with Argo CD, and the addon is disabled in
`infra/ansible/roles/k3s_server/tasks/main.yaml`. Two Helm releases must never
manage the same ingress resources, so ownership changes hands exactly once and
the order matters:

1. Publish the repo and confirm the `traefik` Application renders (the k3s
   addon is still serving traffic at this point).
2. Apply the Ansible `disable: traefik` change and restart `k3s-server`. k3s
   uninstalls its `traefik` and `traefik-crd` releases; ingress is down.
3. Sync the `traefik` Application: it installs the controller, the
   `IngressClass`/`GatewayClass` named `traefik`, and the CRDs
   (the chart's `crds/` directory, applied by Argo CD via `--include-crds`).

Do steps 2 and 3 inside a maintenance window - the gap between them is real
downtime for every Ingress. See `docs/runbooks/gitops-bootstrap.md` for the
exact commands.

## What is deliberately not here yet

- `platform/observability/`, `platform/storage/`, `platform/rbac/` and
  `platform/ingress/` do not yet contain manifests reconciled from those paths.
  Monitoring is installed directly from its upstream chart by
  `apps/monitoring.yaml`; add a path-based `Application` alongside local
  manifests when a platform area needs them.
- No Argo CD `ApplicationSet` and no repository credentials: the platform set
  is small enough that explicit Applications are easier to reason about.

## Accessing monitoring

The Prometheus and Grafana Services are kept internal to the cluster. To open
Grafana locally, use:

```sh
kubectl -n monitoring port-forward svc/kube-prometheus-stack-grafana 3000:80
```

Then open `http://localhost:3000`. Grafana's admin password is stored in the
`kube-prometheus-stack-grafana` Secret in the `monitoring` namespace. Prometheus
can be reached locally with:

```sh
kubectl -n monitoring port-forward svc/kube-prometheus-stack-prometheus 9090
```

Loki and Tempo are provisioned as Grafana data sources. Alloy collects pod
logs across namespaces and forwards application traces received over OTLP to
Tempo. Applications can send OTLP/gRPC to
`alloy.monitoring.svc.cluster.local:4317` or OTLP/HTTP to
`http://alloy.monitoring.svc.cluster.local:4318`. No trace data appears until
applications are instrumented to export OTLP.

Loki and Tempo each use a single replica, a 5 GiB `local-path` volume, and
three-day retention. This is a small-cluster setup, not an HA design; the
local-path data is tied to the node that hosts each volume. The OTLP receiver
is cluster-internal and is not exposed through the Gateway. Loki is configured
for single-tenant use without tenant authentication; do not expose its
Gateway publicly without adding authentication.

## Accessing Argo CD

Argo CD is served at `https://argocd.gateway.lab`. Traefik terminates TLS with
the `*.gateway.lab` wildcard certificate (`gateway-wildcard`) issued by the
`selfsigned` ClusterIssuer; the browser will warn
until that certificate is trusted. HTTP requests are redirected to HTTPS.
Argo CD uses HTTP only for the in-cluster hop from Traefik to its Service.
After the GitOps sync applies `argocd-cmd-params-cm`, restart `argocd-server`
once so it reads the updated setting:

```sh
kubectl -n argocd rollout restart deployment/argocd-server
```

## Accessing Kargo

Kargo is served at `https://kargo.gateway.lab` (add the name to the same DNS /
`/etc/hosts` entry as the other `*.gateway.lab` hosts). Traefik terminates TLS
with the wildcard certificate and forwards plain HTTP to `kargo-api`, so the
chart runs with `api.tls.enabled: false` and `api.tls.terminatedUpstream: true`.

Log in as `admin` with the password whose hash is stored in the
`kargo-admin-credentials` Secret, synced by ESO from Vault
(`kv/platform/kargo/admin`, see `docs/runbooks/external-secrets.md`). Without the Gateway, port-forward instead:

```sh
kubectl -n kargo port-forward svc/kargo-api 8080:80
```

## Accessing Vault

Vault is served at `https://vault.gateway.lab` (Traefik terminates TLS with the
wildcard certificate; Vault itself listens on plain HTTP inside the cluster).
Initialising, unsealing and the first configuration are manual by design:
the unseal keys and root token never live in the cluster or in Git. Follow
`docs/runbooks/vault.md`. After every `vault-0` restart Vault comes back
**sealed** and the `vault` Application shows Progressing until it is unsealed.

## Secrets

Secrets live in Vault (KV v2 at `kv/`) and reach the cluster through
External Secrets Operator: the `vault-platform` ClusterSecretStore logs in
with Vault's Kubernetes auth (role `external-secrets`, read-only on
`kv/data/platform/*`), and the ExternalSecrets in `platform/secrets/`
write the Kubernetes Secrets. Nothing sensitive is in Git; the policy is in
`vault/policies/`. Setup, rotation and troubleshooting:
`docs/runbooks/external-secrets.md`.
