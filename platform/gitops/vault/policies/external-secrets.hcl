# Vault policy for External Secrets Operator (role external-secrets).
# Read-only access to platform secrets in the KV v2 engine mounted at kv/.
#
# KV v2 splits every secret into data/ (the values) and metadata/ (versions,
# timestamps). Reading a secret only needs data/.
#
# Applied by hand (see docs/runbooks/external-secrets.md):
#   vault policy write external-secrets platform/gitops/vault/policies/external-secrets.hcl

path "kv/data/platform/*" {
  capabilities = ["read"]
}
