#!/bin/bash
# Make the SSH host key once (it is in the volume, so the fingerprint stays the same across pods),
# start the Herdr server (it restores the saved workspaces), then run sshd in the foreground.
# tini (PID 1) reaps the processes that Herdr and the agents leave.
set -euo pipefail
cd "$HOME"

# A new, empty volume: start from Debian's default dotfiles.
[[ -e .profile ]] || cp -r /etc/skel/. "$HOME/"

keydir=$HOME/.sshd
if [[ ! -s $keydir/ssh_host_ed25519_key ]]; then
  install -d -m 0700 "$keydir"
  ssh-keygen -q -t ed25519 -N '' -C "herdr@rpi-01" -f "$keydir/ssh_host_ed25519_key"
  echo "new SSH host key:"
  ssh-keygen -l -f "$keydir/ssh_host_ed25519_key.pub"
fi

# SSH sessions don't see the pod's environment, so kubectl gets a kubeconfig that points at the
# ServiceAccount token (RBAC in apps/herdr/rbac.yaml). Written on each start.
sa=/var/run/secrets/kubernetes.io/serviceaccount
if [[ -r $sa/token ]]; then
  install -d -m 0700 .kube
  cat > .kube/config <<KUBECONFIG
apiVersion: v1
kind: Config
clusters:
  - name: rpi-01
    cluster:
      server: https://kubernetes.default.svc
      certificate-authority: $sa/ca.crt
users:
  - name: herdr-agent
    user:
      tokenFile: $sa/token
contexts:
  - name: rpi-01
    context: { cluster: rpi-01, user: herdr-agent, namespace: herdr }
current-context: rpi-01
KUBECONFIG
  chmod 0600 .kube/config
fi

# Headless: `herdr` over SSH and `herdr --remote` attach to it. Its log is
# ~/.config/herdr/herdr-server.log. A login shell, so the panes get the same environment as SSH.
bash -lc 'exec herdr server' >/dev/null 2>&1 &

exec /usr/sbin/sshd -D -e
