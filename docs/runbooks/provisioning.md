# Provisioning Runbook

`terraform apply` manages the Ansible inventory as a stateful `local_file` resource. The file is tracked in Terraform state: if it is deleted or modified, the next `terraform apply` detects the drift and recreates it.

## Steps

1. cd infra/terraform && terraform apply

2. cd infra/ansible && ansible-galaxy collection install -r requirements.yml

3. ansible-playbook -i inventory/lab playbooks/site.yaml
   (also writes ~/.kube/config on this host, context `homelab`)

## Notes

- `-01` suffix = k3s server; the rest = agents.
- IPs "pending"? Run `terraform refresh` then `terraform apply`.
- Manual refresh: `ops/scripts/generate_inventory.sh`.
- SSH host-key checking is enabled. Before the first Ansible run, obtain each VM's
  SSH host-key fingerprint through a trusted channel (for example, the VM console)
  and add the verified key to the control host's `~/.ssh/known_hosts`.

## Files

- infra/terraform/inventory.tf
- infra/terraform/root.tf (local provider)
- ops/scripts/generate_inventory.sh
- infra/ansible/inventory/lab/hosts.yaml (generated)

## Rebuilding the cluster

The cluster layout changed: k3s now uses its embedded containerd and embedded
etcd (instead of apt containerd and a separate etcd service), and Calico is
tuned. The datastore cannot be converted in place: nodes built with the old
layout must be rebuilt, not re-provisioned. Rebuild (or run
`ops/scripts/rebuild-cluster.sh`, which does all of this):

1. `sudo ops/scripts/host-tuning.sh` (once per host)
2. `cd infra/terraform && terraform destroy && terraform apply`
3. `cd infra/ansible && ansible-galaxy collection install -r requirements.yml && ansible-playbook -i inventory/lab playbooks/site.yaml` (also writes `~/.kube/config`)
4. `ansible-playbook -i inventory/lab playbooks/platform-bootstrap.yaml`
5. `kubectl apply -f platform/gitops/root-app.yaml` (after the `repo-homelab` deploy-key Secret exists)

## Resource budget (15 GiB host)

| Node | vCPU | RAM | Role |
|------|------|-----|------|
| k3s-node-01 | 2 | 3072 MiB | server: control plane, embedded etcd, Argo CD |
| k3s-node-02 | 2 | 2560 MiB | agent |
| k3s-node-03 | 2 | 2560 MiB | agent |

About 7 GiB remains for the host. VM disks use `cache=none,io=native,discard=unmap`
and a virtio balloon with free page reporting, so freed guest memory returns to
the host and `fstrim` inside the guests shrinks the qcow2 files.

## Etcd snapshots

```sh
sudo k3s etcd-snapshot list
sudo k3s etcd-snapshot save --name manual
```
