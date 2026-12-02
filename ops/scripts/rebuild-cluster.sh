#!/usr/bin/env bash
# Rebuild the 3-node k3s lab end to end with the lean layout
# (embedded etcd + containerd, tuned Calico, kubelet reservations).
#
# Usage (from the repo root, as your normal user):
#   ops/scripts/rebuild-cluster.sh
# Optional environment:
#   SKIP_HOST_TUNING=1   skip ops/scripts/host-tuning.sh (needs sudo)
#   ARGOCD_DEPLOY_KEY=~/.ssh/<argocd deploy key>   private key so Argo CD can
#                        read git@github.com:adlisamy/homelab.git; when set,
#                        the repo secret and platform root-app are applied.
#
# DESTRUCTIVE: terraform destroy removes the existing k3s-node-0{1,2,3} VMs.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
TF="$REPO/infra/terraform"
ANS="$REPO/infra/ansible"
INV="$ANS/inventory/lab/hosts.yaml"
SSH_KEY="${SSH_KEY:-$HOME/.ssh/kvm_ed25519}"
SSH_OPTS=(-i "$SSH_KEY" -o BatchMode=yes -o ConnectTimeout=5)

log() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }

read -r -p "This destroys and recreates k3s-node-01..03. Continue? [y/N] " ok
[[ "$ok" =~ ^[Yy]$ ]] || exit 1

if [[ -z "${SKIP_HOST_TUNING:-}" ]]; then
  log "Host tuning (sudo)"
  sudo "$REPO/ops/scripts/host-tuning.sh"
fi

log "Making sure libvirt is running"
sudo systemctl start libvirtd 2>/dev/null || sudo systemctl start virtqemud 2>/dev/null || true

log "Destroying old VMs"
cd "$TF"
terraform init -input=false >/dev/null
terraform destroy -auto-approve -input=false

log "Creating VMs"
terraform apply -auto-approve -input=false

log "Waiting for DHCP leases so the inventory has real IPs"
for _ in $(seq 1 20); do
  grep -q 'pending' "$INV" || break
  sleep 15
  terraform apply -auto-approve -input=false >/dev/null
done
if grep -q 'pending' "$INV"; then
  echo "IPs still pending; check: virsh -c qemu:///system net-dhcp-leases homelab-net"
  exit 1
fi
cat "$INV"

mapfile -t IPS < <(grep ansible_host "$INV" | awk '{print $2}')

log "Waiting for SSH and cloud-init on ${IPS[*]}"
for ip in "${IPS[@]}"; do
  ssh-keygen -R "$ip" >/dev/null 2>&1 || true
  for _ in $(seq 1 60); do
    timeout 3 bash -c "echo > /dev/tcp/$ip/22" 2>/dev/null && break
    sleep 5
  done
  # Fresh VMs on the isolated lab network: trust on first use. Compare the
  # fingerprint printed here with the VM console if you want to verify it.
  ssh-keyscan -t ed25519 "$ip" 2>/dev/null | tee -a "$HOME/.ssh/known_hosts" | ssh-keygen -lf -
  ssh "${SSH_OPTS[@]}" "ubuntu@$ip" 'cloud-init status --wait >/dev/null; echo "$(hostname): cloud-init done"'
done

log "Configuring nodes and installing k3s + Calico"
cd "$ANS"
ansible-playbook -i inventory/lab playbooks/site.yaml

log "Bootstrapping Argo CD"
ansible-playbook -i inventory/lab playbooks/platform-bootstrap.yaml

SERVER="${IPS[0]}"
kc() { ssh "${SSH_OPTS[@]}" "ubuntu@$SERVER" "K3S_CONFIG_FILE=/dev/null kubectl --kubeconfig /etc/rancher/k3s/k3s.yaml $*"; }

if [[ -n "${ARGOCD_DEPLOY_KEY:-}" ]]; then
  log "Registering the Git repository in Argo CD"
  key="$(sed 's/^/    /' "${ARGOCD_DEPLOY_KEY/#\~/$HOME}")"
  kc apply -f - <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: repo-homelab
  namespace: argocd
  labels:
    argocd.argoproj.io/secret-type: repository
stringData:
  type: git
  url: git@github.com:adlisamy/homelab.git
  sshPrivateKey: |
$key
EOF
  log "Applying the platform root Application"
  kc apply -f - < "$REPO/platform/gitops/root-app.yaml"
else
  echo "ARGOCD_DEPLOY_KEY not set: skipping the repo secret and root-app."
  echo "Apply them later (see docs/runbooks/gitops-bootstrap.md)."
fi

log "Cluster status"
kc get nodes -o wide
kc get tigerastatus
kc get pods -A
ssh "${SSH_OPTS[@]}" "ubuntu@$SERVER" 'free -h'
free -h
