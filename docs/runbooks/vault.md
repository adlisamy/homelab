# Runbook: Vault

Vault is installed by Argo CD (`platform/gitops/apps/vault.yaml`), but three
things are deliberately manual: **init**, **unseal** and the first
**configuration**. The unseal keys and the root token must never be stored
in the cluster or in Git.

Topology: one `vault-0` pod, Integrated Storage (Raft) on a 2 GiB
`local-path` volume, TLS terminated by Traefik at `https://vault.gateway.lab`.

## 1. Initialise (once)

```sh
kubectl -n vault get pods            # vault-0 Running, 0/1 Ready = not initialised
kubectl -n vault exec vault-0 -- vault status   # Initialized: false

kubectl -n vault exec vault-0 -- vault operator init \
  -key-shares=5 -key-threshold=3 -format=json > ~/vault-init.json
```

Move the 5 unseal keys and the root token from `~/vault-init.json` into your
password manager, then delete the file (`shred -u ~/vault-init.json`).
`vault-init*.json` is git-ignored as a safety net only.

## 2. Unseal (after init, and after every vault-0 restart)

Vault starts **sealed** after any restart (node reboot, cluster rebuild, chart
upgrade). Three of the five keys are needed:

```sh
kubectl -n vault exec -it vault-0 -- vault operator unseal   # repeat 3x
kubectl -n vault exec vault-0 -- vault status                # Sealed: false
```

Or open `https://vault.gateway.lab` and paste three keys.

Auto-unseal is a later improvement (Transit seal from a second Vault, or a
cloud KMS such as Azure Key Vault). Manual unseal is the honest baseline: it
shows exactly what auto-unseal automates.

## 3. First configuration

Log in with the root token only for this bootstrap, then stop using it.

```sh
kubectl -n vault port-forward svc/vault 8200:8200 &
export VAULT_ADDR=http://127.0.0.1:8200
vault login            # root token

# KV v2 for application secrets: kv/<team>/<app>/<env>/...
vault secrets enable -path=kv kv-v2

# Kubernetes auth: lets in-cluster workloads (External Secrets Operator)
# log in with their ServiceAccount token. Vault runs in-cluster, so it
# discovers the API server and CA from its own pod.
vault auth enable kubernetes
vault write auth/kubernetes/config \
  kubernetes_host="https://kubernetes.default.svc:443"

# Audit log to stdout, collected by Alloy into Loki.
vault audit enable file file_path=stdout
```

Policies and roles for External Secrets Operator are added in the next step.

## 4. Backups

Raft snapshots capture all data. Take one before upgrades or rebuilds:

```sh
vault operator raft snapshot save vault-$(date +%F).snap
# restore: vault operator raft snapshot restore -force vault-YYYY-MM-DD.snap
```

A snapshot is useless without the unseal keys, and both belong outside the
cluster.

## 5. Upgrades

`server.updateStrategyType: OnDelete` means Argo CD updates the StatefulSet
but does not restart the pod. Take a snapshot, then
`kubectl -n vault delete pod vault-0`, then unseal again.
