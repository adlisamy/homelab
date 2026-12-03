# Runbook: External Secrets Operator with Vault

ESO (`external-secrets` Application) reads secrets from Vault and writes them
as Kubernetes Secrets. The wiring lives in `platform/secrets/` (the
`platform-secrets` Application):

| Object | Kind | Vault path (KV v2 mount `kv/`) | Target Secret |
|---|---|---|---|
| `vault-platform` | ClusterSecretStore | (auth: role `external-secrets`) | n/a |
| `kargo-admin-credentials` | ExternalSecret (ns `kargo`) | `kv/platform/kargo/admin` | `kargo-admin-credentials` |
| `repo-homelab` | ExternalSecret (ns `argocd`) | `kv/platform/argocd/repo-homelab` | `repo-homelab` |

Prerequisite: Vault is initialised, unsealed, and has `kv/` (KV v2), the
`kubernetes` auth method, and the audit device enabled. See
[vault.md](vault.md).

## Talking to Vault

From a host with `kubectl` and the `vault` CLI:

```sh
kubectl -n vault port-forward svc/vault 8200:8200 &
export VAULT_ADDR=http://127.0.0.1:8200
vault login          # root token for now; replace with a personal admin
                     # identity once one exists
```

The port-forward avoids the self-signed certificate on
`https://vault.gateway.lab`.

## One-time configuration

### 1. Policy and role for ESO

```sh
vault policy write external-secrets platform/gitops/vault/policies/external-secrets.hcl

vault write auth/kubernetes/role/external-secrets \
  bound_service_account_names=external-secrets \
  bound_service_account_namespaces=external-secrets \
  audience=vault \
  token_policies=external-secrets \
  token_ttl=15m \
  token_max_ttl=1h
```

`audience=vault` must match `audiences` in the ClusterSecretStore. Vault
1.21+ rejects a login whose token audience is not bound on the role.

### 2. Seed Vault from the existing Secrets

This copies the current values, so nothing changes for Kargo or Argo CD when
ESO takes over.

```sh
# Kargo admin credentials
vault kv put kv/platform/kargo/admin \
  password_hash="$(kubectl -n kargo get secret kargo-admin-credentials \
      -o jsonpath='{.data.ADMIN_ACCOUNT_PASSWORD_HASH}' | base64 -d)" \
  token_signing_key="$(kubectl -n kargo get secret kargo-admin-credentials \
      -o jsonpath='{.data.ADMIN_ACCOUNT_TOKEN_SIGNING_KEY}' | base64 -d)"

# Argo CD deploy key, from the file so the trailing newline OpenSSH needs is
# kept ("$(...)" would strip it)
vault kv put kv/platform/argocd/repo-homelab \
  ssh_private_key=@"$HOME/.ssh/argocd_homelab_deploy"
```

Check: `vault kv get kv/platform/kargo/admin` (the values are shown, so
clear your terminal afterwards).

### 3. Push and let Argo CD sync

`external-secrets` (wave 1) comes up first, then `platform-secrets` (wave 2).

```sh
kubectl get clustersecretstore vault-platform          # READY True, STATUS Valid
kubectl get externalsecret -A                          # STATUS SecretSynced
kubectl -n kargo get secret kargo-admin-credentials \
  -o jsonpath='{.metadata.ownerReferences[0].kind}'    # ExternalSecret
kubectl -n argocd get secret repo-homelab --show-labels  # secret-type=repository
```

In Argo CD, Settings > Repositories should still show the repository as
Successful.

## Ownership choices

- `kargo-admin-credentials` uses `creationPolicy: Owner`. ESO adopts the
  hand-made Secret (it has no `ownerReference`), and deleting the
  ExternalSecret deletes the Secret.
- `repo-homelab` uses `creationPolicy: Orphan`. Argo CD needs this Secret to
  read the repository that declares ESO, so it must survive if ESO or the
  ExternalSecret is removed.
- Both use `deletionPolicy: Retain`. If the key disappears from Vault, the
  last value stays and the ExternalSecret reports `SecretSyncedError`.

## Fresh cluster bootstrap

There is a chicken-and-egg problem: Argo CD cannot install ESO without the
repository credential. On a new cluster, create `repo-homelab` by hand once
(see `platform/gitops/README.md`) and apply the root app. ESO then adopts it.
Vault must be unsealed before any ExternalSecret can refresh.

## Rotating a secret (exercise)

Rotate the Kargo token signing key, which logs everyone out of Kargo:

```sh
vault kv patch kv/platform/kargo/admin \
  token_signing_key="$(openssl rand -base64 48 | tr -d '=+/' | head -c 32)"

# Do not wait for refreshInterval (1h)
kubectl -n kargo annotate externalsecret kargo-admin-credentials \
  force-sync="$(date +%s)" --overwrite

# Kargo reads the Secret as environment variables, at start only
kubectl -n kargo rollout restart deployment kargo-api
```

`vault kv metadata get kv/platform/kargo/admin` shows the version history,
and `vault kv rollback -version=<n> kv/platform/kargo/admin` undoes it.

## Troubleshooting

`kubectl describe clustersecretstore vault-platform` and
`kubectl -n external-secrets logs deploy/external-secrets`:

| Symptom | Likely cause |
|---|---|
| `permission denied` on login | role bound to another SA name or namespace |
| `audience claim does not match` | `audiences` in the store differs from `audience` on the role |
| `permission denied` on read | policy path: KV v2 needs `kv/data/...`, not `kv/...` |
| `Vault is sealed` / connection refused | unseal `vault-0` (see vault.md) |
| `secret not found` | wrong `remoteRef.key` (no `kv/` or `data/` prefix there) |
| store not usable from a namespace | namespace missing from the store `conditions` |

Vault's audit log (`kubectl -n vault logs vault-0`) shows every login and
read, with the requesting ServiceAccount.
