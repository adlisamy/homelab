# K3s Troubleshooting

## `WARN[0000] open /etc/rancher/k3s/config.yaml: permission denied`

`/usr/local/bin/kubectl` is a link to the K3s binary. Before running the
`kubectl` subcommand, K3s tries to read its node configuration at
`/etc/rancher/k3s/config.yaml`. That file is intentionally root-only because
agent configurations contain the join token.

This warning does not prevent `kubectl` from using the user's kubeconfig. The
Ansible `common` role sets `K3S_CONFIG_FILE=/dev/null` in the SSH user's
`~/.profile`, so a new SSH login uses `~/.kube/config` without the warning.

For an existing shell, run:

```sh
export K3S_CONFIG_FILE=/dev/null
```

## Node bootstrap failures seen in this lab

### Package-manager lock on a new VM

`apt.systemd.daily` and `unattended-upgrades` can hold the dpkg lock while a VM
is first provisioned. This caused package installation to fail on
`k3s-node-02`; it was not a K3s join failure.



The `common` role now waits up to five minutes for
`/var/lib/dpkg/lock-frontend` to be released before installing packages. Do not
delete lock files. If the lock is held unusually long, identify the holder with
`sudo fuser -v /var/lib/dpkg/lock-frontend` before taking action.



### Nodes are `Ready`, but pods stay `ContainerCreating` (historical)

The first version of this lab used an external apt containerd whose
`SystemdCgroup` setting did not match the kubelet cgroup driver, producing
`FailedCreatePodSandBox` events. The lab now uses the containerd embedded in
k3s, which k3s configures with a cgroup driver matching the kubelet, so no
`cgroup-driver` kubelet argument is set any more. Check with:

```sh
sudo grep -i SystemdCgroup /var/lib/rancher/k3s/agent/etc/containerd/config.toml
```

### Calico health

```sh
kubectl get tigerastatus
kubectl -n calico-system get pods -o wide
```

### Cluster access from the laptop

Nodes do not carry kubeconfigs any more (the old read-only worker
kubeconfig was removed). The admin kubeconfig is exported to the control host
by `playbooks/kubeconfig.yaml` (also run by `site.yaml`):

```sh
cd infra/ansible && ansible-playbook -i inventory/lab playbooks/kubeconfig.yaml
kubectl config current-context   # homelab
```

The previous `~/.kube/config` is kept as a timestamped backup next to it.
Re-run after a rebuild, since the server IP comes from DHCP.

If an older cluster still has the worker objects:

```sh
kubectl -n kube-system delete secret/worker-kubectl-token serviceaccount/worker-kubectl
kubectl delete clusterrolebinding worker-kubectl-view worker-kubectl-nodes-view
kubectl delete clusterrole worker-kubectl-nodes-view
```
