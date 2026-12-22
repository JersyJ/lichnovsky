#!/usr/bin/env bash
# Generate a persistent SSH host key once inside the PVC, write a read-only kubeconfig from the
# mounted ServiceAccount token, start `herdr server`, and run sshd in the foreground.
set -euo pipefail
cd "$HOME"

[[ -e .profile ]] || cp -r /etc/skel/. "$HOME/"

keydir="$HOME/.sshd"
if [[ ! -s "$keydir/ssh_host_ed25519_key" ]]; then
  install -d -m 0700 "$keydir"
  ssh-keygen -q -t ed25519 -N '' -C "herdr@rpi-01" -f "$keydir/ssh_host_ed25519_key"
  echo "new SSH host key:"
  ssh-keygen -l -f "$keydir/ssh_host_ed25519_key.pub"
fi
# Ensure strict key permissions on every start (fsGroup can widen mode to 0660, causing sshd to exit).
chmod 0600 "$keydir/ssh_host_ed25519_key"

# SSH sessions don't inherit Kubernetes pod env vars, so point kubectl at the projected SA token.
sa=/var/run/secrets/kubernetes.io/serviceaccount
if [[ -r "$sa/token" ]]; then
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

# Start Herdr server headless in a login shell so panes inherit the same environment as SSH.
bash -lc 'exec herdr server' </dev/null &

exec /usr/sbin/sshd -D -e
