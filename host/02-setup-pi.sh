#!/usr/bin/env bash
# Phase 1 host preparation for rpi-01 (Raspberry Pi OS Trixie, booted from NVMe).
# Idempotent: safe to run again. Run as root:  sudo bash 02-setup-pi.sh
# Reboot afterwards (the memory cgroup only takes effect after a reboot).
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "run with sudo"; exit 1; }
HERE=$(cd "$(dirname "$0")" && pwd)
step() { printf '\n== %s\n' "$*"; }

step "1/11 memory cgroup (Pi firmware disables it by default; k3s needs it to enforce limits)"
CMDLINE=/boot/firmware/cmdline.txt
if grep -q 'cgroup_enable=memory' "$CMDLINE"; then
  echo "already set"
else
  cp -n "$CMDLINE" "$CMDLINE.bak-before-k3s"
  sed -i '1 s/$/ cgroup_memory=1 cgroup_enable=memory/' "$CMDLINE"   # must stay ONE line
  echo "added. Takes effect after reboot"
fi
cat "$CMDLINE"

step "2/11 packages: security updates + tools"
apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq unattended-upgrades parted smartmontools nvme-cli jq ufw >/dev/null
echo 'unattended-upgrades unattended-upgrades/enable_auto_updates boolean true' | debconf-set-selections
dpkg-reconfigure -f noninteractive unattended-upgrades
echo "unattended-upgrades enabled"

step "3/11 firmware (EEPROM) update"
rpi-eeprom-update -a || true   # stages a newer bootloader if there is one; applied on reboot

step "4/11 inotify limits (the default 128 per user is used up by k3s and one containerd-shim per pod)"
install -D -m 0644 /dev/stdin /etc/sysctl.d/90-inotify.conf <<'EOF'
fs.inotify.max_user_instances = 512
EOF
sysctl -q --system
cat /proc/sys/fs/inotify/max_user_instances

step "5/11 journald on disk (survives reboots), capped at 1 GB / 1 month"
install -D -m 0644 "$HERE/journald-homelab.conf" /etc/systemd/journald.conf.d/homelab.conf
systemctl restart systemd-journald
journalctl --flush   # moves this boot's journal from RAM to /var/log/journal
journalctl --disk-usage

step "6/11 Wi-Fi power saving off (stops latency spikes and dropped connections on a server)"
install -D -m 0644 /dev/stdin /etc/NetworkManager/conf.d/99-wifi-powersave-off.conf <<'EOF'
[connection]
# 2 = disable
wifi.powersave = 2
EOF
echo "written. Takes effect after reboot"

step "7/11 host DNS: public resolvers, not the ones DHCP hands out"
# DHCP hands out AdGuard, which runs on this Pi. CoreDNS forwards to this host's resolv.conf,
# so the cluster's DNS would depend on one of its own pods, which isn't running yet at boot.
install -D -m 0644 /dev/stdin /etc/NetworkManager/conf.d/99-dns.conf <<'EOF'
[global-dns-domain-*]
servers=9.9.9.9,1.1.1.1
EOF
nmcli general reload   # no flags: re-reads conf.d (dns-full alone ignores it)
grep nameserver /etc/resolv.conf

step "8/11 backup disk: SD card -> ext4 'backup' at /srv/backup"
DEV=/dev/mmcblk0
if blkid -L backup >/dev/null 2>&1; then
  echo "a filesystem labelled 'backup' already exists: $(blkid -L backup); not formatting"
else
  # Safety checks: must be the SD card, not the boot/root disk, not mounted, ~119 GB.
  [[ -b $DEV ]] || { echo "ERROR: $DEV not found"; exit 1; }
  findmnt -n -o SOURCE / | grep -q nvme0n1 || { echo "ERROR: root is not on NVMe, refusing"; exit 1; }
  if lsblk -n -o MOUNTPOINTS "$DEV" | grep -q .; then echo "ERROR: $DEV is mounted, refusing"; exit 1; fi
  size_gb=$(( $(blockdev --getsize64 "$DEV") / 1000000000 ))
  (( size_gb > 100 && size_gb < 140 )) || { echo "ERROR: $DEV is ${size_gb} GB, expected ~128 GB, refusing"; exit 1; }
  echo "formatting $DEV (${size_gb} GB)"
  wipefs -a "$DEV"
  parted -s "$DEV" mklabel gpt mkpart backup ext4 0% 100%
  udevadm settle
  mkfs.ext4 -q -F -L backup "${DEV}p1"
fi
mkdir -p /srv/backup
if ! findmnt -n /srv/backup >/dev/null; then
  chattr +i /srv/backup   # empty mount point is immutable: if the card is missing, writes FAIL
fi
grep -q 'LABEL=backup' /etc/fstab || \
  echo 'LABEL=backup /srv/backup ext4 defaults,noatime,nofail,x-systemd.device-timeout=10s 0 2' >> /etc/fstab
systemctl daemon-reload
findmnt -n /srv/backup >/dev/null || mount /srv/backup
mkdir -p /srv/backup/restic /srv/backup/etcd
chown 1000:1000 /srv/backup/restic   # the rest-server pod runs as UID 1000
chmod 700 /srv/backup/etcd
df -h /srv/backup

step "9/11 media folder for Jellyfin (on the NVMe)"
mkdir -p /srv/media
echo "/srv/media ready"

step "10/11 quieter fan curve (see fan-curve.sh)"
bash "$HERE/fan-curve.sh"

step "11/11 host firewall (ufw over iptables-nft; blocks LAN access to :3000, :9100, kubelet, etcd)"
iptables --version | grep -q nf_tables || { echo "ERROR: iptables is not using nf_tables; refusing to configure ufw"; exit 1; }
sed -i 's/^DEFAULT_FORWARD_POLICY=.*/DEFAULT_FORWARD_POLICY="ACCEPT"/' /etc/default/ufw
ufw default deny incoming >/dev/null
ufw default allow outgoing >/dev/null
# Allow pod and service CIDRs so Traefik, Prometheus, and k8up reach hostNetwork pods and k3s API.
ufw allow from 10.42.0.0/16 >/dev/null
ufw allow from 10.43.0.0/16 >/dev/null
for net in 192.168.50.0/24 100.64.0.0/10; do
  ufw allow from "$net" to any port 22 proto tcp >/dev/null      # SSH (host)
  ufw allow from "$net" to any port 2222 proto tcp >/dev/null    # SSH (Herdr agent pod)
  ufw allow from "$net" to any port 53 proto tcp >/dev/null      # AdGuard DNS
  ufw allow from "$net" to any port 53 proto udp >/dev/null      # AdGuard DNS
  ufw allow from "$net" to any port 80 proto tcp >/dev/null      # Traefik ServiceLB
  ufw allow from "$net" to any port 443 proto tcp >/dev/null     # Traefik ServiceLB
  ufw allow from "$net" to any port 6443 proto tcp >/dev/null    # k3s API
  ufw allow from "$net" to any port 41641 proto udp >/dev/null   # Tailscale direct WireGuard
  ufw allow from "$net" to any port 50413 proto tcp >/dev/null   # qBittorrent BitTorrent
  ufw allow from "$net" to any port 50413 proto udp >/dev/null   # qBittorrent BitTorrent
done
ufw --force enable >/dev/null
ufw reload >/dev/null
ufw status verbose

printf '\nDone. Now reboot:  sudo reboot\n'
