# Operations

This document is for the daily work after the installation: changes, updates, alerts, backups,
restores, and solutions for known problems.

## Change the configuration

1. Edit the files.
2. Commit and push.

Argo CD applies the change in approximately 3 minutes. If you change a resource with
`kubectl edit`, self-heal reverts the change. GitHub Actions (`.github/workflows/validate.yml`) and
the pre-push hook run `scripts/validate.py`, which renders all charts, validates all manifests
against chart CRD schemas, and checks sync order, backup wiring, resources, hardening, and pinned
images.

- **New secret:** Add a case in `scripts/seal.sh`. Start the file name with `sealed-`, because
  gitleaks ignores only these files.
- **New app:** Add a Kustomize folder in `apps/` and an element in `argocd/apps.yaml` (and its
  namespace in `platform/cluster/namespaces.yaml` and `argocd/projects.yaml`).
- **Website:** Edit `web/` and push. CI builds and deploys the website. Refer to
  [web/README.md](../web/README.md).
- **Media stack settings** (quality profiles, naming, download client, Discord connection, app
  links of Prowlarr): Edit `apps/media/configarr.yaml` and push. Configarr applies the settings at
  :17 each hour. To apply them immediately, run
  `kubectl -n tv create job --from=cronjob/configarr configarr-now`.

## Updates

- **Charts and images:** Renovate (`.github/renovate.json`) makes pull requests on Saturdays. It
  puts all patch updates into one pull request. For a major update, you must first approve it on
  the dependency dashboard. When you merge a pull request, Argo CD deploys it. For major updates,
  read the release notes.
- **k3s:** Update k3s one time each quarter, or for a CVE.
  1. Make sure that the pinned charts support the new Kubernetes version.
  2. Change `K3S_VERSION` in `host/03-install-k3s.sh`.
  3. Copy the script to the Pi and run it again. The script makes an etcd snapshot and then
     upgrades k3s.

  Upgrade only one minor version at a time.
- **Operating system:** unattended-upgrades installs the security updates. For kernel updates,
  restart the Pi at a time that is convenient.
- **Tailscale operator:** After an update, do the [Tailscale check](#check-tailscale).

### Check Tailscale

Do this after an operator update, or when Tailscale is slow away from home:

```sh
TS=$(kubectl -n tailscale get pod -l tailscale.com/parent-resource=pi-lan -o name)
kubectl -n tailscale get $TS -o jsonpath='{.spec.hostNetwork}{"\n"}'  # must be true
kubectl -n tailscale logs $TS -c tailscale | grep "netfilter running"  # must say iptables mode
kubectl -n tailscale exec $TS -c tailscale -- tailscale status         # direct = good, relay = slow
```

- **`hostNetwork` is not `true`:** The operator changed the pod labels. Correct the match in
  `platform/tailscale/connector-host-network.yaml`, then delete the pod.
- **The log says `nftables mode`:** The start command in the policy did not apply (for example,
  the image moved `iptables-nft` or `containerboot`). Tailscale then writes rules that stop the
  network policies of k3s. Correct the command in the policy, then delete the pod.
- **The pod does not start:** The start command fails in a new image. Remove the `JSONPatch`
  mutation from the policy, push, and delete the pod.
- **A device stays on `relay "<city>"`:** Its network is behind a strict NAT. `tailscale netcheck`
  on the device shows `MappingVariesByDestIP: true`.

## Alerts

- **Alertmanager → Discord.** Alertmanager groups the alerts by namespace and alert name. It sends
  an active alert again each 12 hours, and it sends a message when the problem is solved.
  `platform/monitoring/monitors.yaml` adds alerts for the Pi temperature, the tunnel, the memory
  pressure, `BackupMissing` (no successful backup of a namespace for 36 hours) and
  `ConfigarrNotSyncing` (no successful configarr run for 4 hours). A failed Job sends
  `KubeJobFailed` to Discord, except a scheduled configarr run: a short internet outage fails a run
  or two, and the next run fixes it. The failed Job stays, and Prometheus and Alertmanager show its
  `KubeJobFailed` as active until you delete the Job (`kubectl -n tv delete job <name>`).
  To test Alertmanager:
  ```bash
  kubectl -n monitoring port-forward svc/kube-prometheus-stack-alertmanager 9093 &
  curl -XPOST localhost:9093/api/v2/alerts -H 'Content-Type: application/json' \
    -d '[{"labels":{"alertname":"TestAlert","severity":"warning","namespace":"test"}}]'
  ```
- **Argo CD → Discord** (same channel). Argo CD sends ❌ with its error when a sync fails. It sends
  ✅ when an app is healthy with a new revision (chart version or commit). The configuration is
  under `notifications` in `platform/values/argocd.yaml`.
- **Sonarr, Radarr, Prowlarr → Discord** (same channel). Sonarr and Radarr report imports,
  upgrades, health errors and downloads that need a manual import. Prowlarr reports health errors.
  Each hour, Configarr sets the connections from `notifications` in `apps/media/configarr.yaml`.
  To change the webhook, run `scripts/seal.sh media-notify` and push.
- **Failed logins → Discord.** Loki evaluates the rules in `platform/monitoring/log-alerts.yaml`
  and sends the alerts to Alertmanager. The rules count failed logins in the logs of Vaultwarden
  (also wrong admin tokens), Argo CD, Grafana and Gokapi. To change a limit or add a rule, edit
  the file and push. Test a query in Grafana → *Explore* → Loki.
- **NetworkPolicy check → Discord.** Each 30 minutes, the CronJob `netpol-canary`
  (`platform/monitoring/canary.yaml`) tries connections that the NetworkPolicies must block. If
  one opens, you get the alert `NetworkPolicyNotEnforced`. Read
  `kubectl -n monitoring logs -l app=netpol-canary --tail=20`, then refer to
  [Troubleshooting](#troubleshooting), "A NetworkPolicy has no effect".
- **Audit log.** The API server writes each access to a Secret, each `exec` into a pod and each
  change of access rights to `/var/lib/rancher/k3s/server/logs/audit.log` on the Pi
  (`host/k3s-audit-policy.yaml`). No alert uses it. It tells you who did what after an incident:
  `sudo jq 'select(.objectRef.resource=="secrets") | {t: .requestReceivedTimestamp, user: .user.username, verb, ns: .objectRef.namespace, name: .objectRef.name}' /var/lib/rancher/k3s/server/logs/audit.log`.
- **Heartbeat Worker.** If the Pi stops, all monitors on the Pi stop too. Thus, a Cloudflare Worker
  gets `https://lichnovsky.eu/healthz` each 5 minutes. After 2 failures in sequence, it sends 🔴 to
  Discord. When the site is available again, it sends 🟢 with the downtime. The Worker finds a
  stopped Pi, a power or internet failure and a broken tunnel. To test the Worker:
  1. Stop auto-sync on `root` and `cloudflared`. If you do not, Argo CD reverts the next step.
  2. Scale cloudflared to 0.
  3. Wait approximately 10 minutes.
  4. Run `kubectl apply -f bootstrap/root.yaml`.
- **Disk health:** Each month, run `sudo smartctl -a /dev/nvme0n1`. Look at *Percentage Used* and
  *Media and Data Integrity Errors*. Prometheus (20 GB / 30 days) and Loki (30 days) write the most
  data.

## Backups

The apps write consistent snapshots into their own volumes. Each night, k8up runs restic in each
namespace. restic sends encrypted, deduplicated snapshots to the restic rest-server, which keeps them
on the SD card. Each namespace has its own repository and login, and can get only to its own
repository (`--private-repos`). The rest-server is append-only (`--append-only`): a login can add
snapshots, but it cannot delete or change them. Thus, a stolen backup login cannot remove the
history. Because of this, k8up cannot prune. The CronJob `restic-prune`
(`platform/backups/templates/prune.yaml`) removes old snapshots each Sunday at 06:30, directly on the disk.
To run it immediately: `kubectl -n backups create job --from=cronjob/restic-prune restic-prune-now`.

```
Vaultwarden, Papra, Gokapi, Steward, Uptime Kuma ── SQLite snapshots (02:30-02:55) ─┐
Immich DB ───────────────────────────────────────── pg_dump (03:00) ────────────────┤
AdGuard, media (*arr zips), Herdr ──────────────────────────────────────────────────┼──► k8up/restic (03:30-04:35) ──► rest-server ──► /srv/backup/restic/<ns>
k3s etcd snapshots (each 12 h) ─────────────────────────────────────────────────────┴─────────────────────────────────────────────────► /srv/backup/etcd
```

| Data | Location | Frequency / retention |
|---|---|---|
| Manifests, configuration, sealed secrets | GitHub | Each push |
| Private key of Sealed Secrets | Password manager and offline | Once after installation (automatic 30-day rotation is disabled; back up again only after intentional manual rotation) |
| restic password, Grafana password, k3s token | Password manager | When you make them |
| Vaultwarden, Papra, Uptime Kuma, AdGuard, media stack settings (Jellyfin, Lingarr, Sonarr, Radarr, Prowlarr, Bazarr, Seerr, qBittorrent), Gokapi settings and database, Steward inbox state, Herdr home folder | SD card | Each day. Keep 7 daily, 4 weekly, 6 monthly (`restic-prune`, each week). `restic check` each week. |
| etcd (cluster state) | SD card | Each 12 hours. Keep 10. |
| **No backup:** Prometheus and Loki data, Jellyfin media library (and downloads), Immich photo library, the files that Gokapi shares (they are in R2 and expire) | – | You can make them again, or they are too large for the card |

**If you lose the restic password, you cannot read the backups.**

**To back up a different namespace:**

1. Run `scripts/seal.sh backup-namespace <ns>`. This adds a login for the namespace and keeps the
   other logins.
2. Add the namespace with its backup and check schedules to `platform/backups/values.yaml` (which
   generates both the k8up `Schedule` and the `rest-server` `NetworkPolicy` entry).
3. Add the annotation `k8up.io/backup: "true"` to each PVC that you want in the backup.
4. After the next backup, make sure that a new snapshot exists.

k8up backs up only PVCs with this annotation. If a schedule finds no PVC, it still shows
*Succeeded* ("nothing to backup").

The restic pods run as root. The UID of the k8up image cannot read files with mode 0600 (for
example `rsa_key.pem` of Vaultwarden). Without root, restic skips these files and shows no error.
If the SD card is not installed, the empty mount point `/srv/backup` is immutable. Thus, the
backups fail with an error and do not fill the NVMe.

**The backups protect against:** deleted data, bad upgrades, corruption, a broken NVMe, a broken SD
card. **They do not protect against** theft, fire or a power surge, because the two copies are in
the same box. Until you have an off-site copy, copy the encrypted backups to a laptop or USB disk
from time to time:

```bash
rsync -aH --delete rpi-01:/srv/backup/ /path/to/usb/lichnovsky-backup/
```

For a larger backup disk, mount the disk at `/srv/backup` instead of the card. Then copy the folder
with `rsync -aH`. You do not have to change the cluster.

### Restore

Do a restore test each quarter. If you do not test a backup, you do not know that it works.

- **Single files, all namespaces:**
  ```bash
  kubectl -n backups port-forward svc/rest-server 8000:8000 &
  # REST_PASSWORD: kubectl -n papra get secret k8up-repo -o jsonpath='{.data.REST_PASSWORD}' | base64 -d
  export RESTIC_REPOSITORY=rest:http://papra:<REST_PASSWORD>@localhost:8000/papra/
  export RESTIC_PASSWORD=<restic password>
  restic snapshots
  restic restore latest --target ./restore --include /data/papra-data
  ```
- **Full volume:** Restore into a *new* PVC with k8up. Examine the data, then replace the old PVC.
  ```yaml
  apiVersion: k8up.io/v1
  kind: Restore
  metadata: { name: restore-papra, namespace: papra }
  spec:
    restoreMethod:
      folder: { claimName: papra-restore }
    podSecurityContext: { runAsUser: 0 }
    backend:
      repoPasswordSecretRef: { name: k8up-repo, key: RESTIC_PASSWORD }
      rest:
        url: http://rest-server.backups.svc.cluster.local:8000/papra
        userSecretRef: { name: k8up-repo, key: REST_USER }
        passwordSecretReg: { name: k8up-repo, key: REST_PASSWORD }
  ```
- **Vaultwarden:**
  1. Stop the pod.
  2. In the restored volume, copy the applicable `db_<timestamp>.sqlite3` over `db.sqlite3`.
  3. Delete `db.sqlite3-wal` and `db.sqlite3-shm`.
  4. Start the pod again.
- **Papra, Gokapi, Steward, and Uptime Kuma (SQLite snapshots):**
  Each app runs a nightly `VACUUM INTO` snapshot CronJob before k8up (`db.sqlite.backup` in Papra,
  `gokapi.sqlite.backup` in Gokapi, `state.db.backup` in Steward, `kuma.db.backup` in Uptime Kuma).
  To restore cleanly:
  1. Scale the Deployment to `0`.
  2. Replace the live database file with its `.backup` file and delete any `*-wal` and `*-shm` files.
  3. Scale the Deployment back to `1`.
- **Media stack (`*arr` apps):**
  Sonarr, Radarr, Prowlarr, and Bazarr write consistent scheduled zip backups into
  `/config/Backups/scheduled` automatically, which k8up includes in the `tv` backup. Restore from a
  scheduled zip via the app's System → Backup UI if the live SQLite database is ever torn.
- **Loss of the full NVMe:**
  1. Install a new SSD.
  2. Do [setup.md](setup.md) steps 3–6. Restore the Sealed Secrets key before you give control to
     Git. The host script does not change a card with the label `backup`.
  3. Argo CD builds all apps again.
  4. Restore the volumes as described above.

  This takes approximately 2 hours, plus the restore time.

## Enable Immich

Immich (with CloudNativePG for Postgres in `argocd/later/immich/cloudnative-pg.yaml`) is ready, but
it is not deployed. Immich operates **without machine learning**, because of the RAM (refer to
[architecture.md → Memory](architecture.md#memory)).

- **Not available without machine learning:** smart search ("dog on a beach"), faces and persons,
  duplicate detection, OCR.
- **Available:** backup from the phones, timeline, albums, sharing, the map, and search by date,
  location and camera.

1. Set `public_services.photos.enabled = true` in `cloudflare/tunnel.tf` and run
   `tofu -chdir=cloudflare apply` to publish `photos.lichnovsky.eu`.
2. Move `argocd/later/immich/cloudnative-pg.yaml` into `argocd/`, uncomment the `immich` element in
   `argocd/apps.yaml`, add `cnpg-system` to `AppProject/apps` destinations in `argocd/projects.yaml`,
   commit, and push.
3. Open `https://photos.lichnovsky.eu`. The first user becomes the admin.
4. Disable machine learning: **Administration → Settings → Machine Learning**. There is no
   machine-learning container, thus the jobs can only fail.
5. Disable the database backup of Immich: **Administration → Settings → Backup Settings**. This
   backup uses `pg_dumpall`, which needs a Postgres superuser. Thus, it fails each night. Instead, a
   CronJob runs `pg_dump` at 03:00, and k8up backs up the dump.
6. For the first import, set the thumbnail concurrency to 1–2 (**Administration → Jobs**). Import
   on the LAN, and let the import run during the night.

**Machine learning later, without the RAM of the Pi:** Run the `immich-machine-learning` container
with Docker on a laptop or desktop. Use the same version as the server. Add its URL under
**Administration → Machine Learning**. The jobs run while that computer is on. Other jobs fail. To
run them again, use *Missing* on the Job Status page. The container has no authentication and gets
image previews. Thus, use it only on the LAN or through Tailscale.

**The photo library has no backup**, because it is too large for the SD card. Keep the originals on
the phones, and do not use *Free up space*. With a larger backup disk, add
`k8up.io/backup: "true"` to the PVC `immich-library`.

To restore the Immich database from a dump:

```bash
kubectl -n photos scale deploy/immich-server --replicas=0
kubectl -n photos cp ./immich-YYYYMMDD-HHMMSS.dump immich-db-1:/var/lib/postgresql/data/restore.dump
kubectl -n photos exec -it immich-db-1 -- pg_restore --clean --if-exists --no-owner \
  --role=immich -d immich /var/lib/postgresql/data/restore.dump
kubectl -n photos scale deploy/immich-server --replicas=1
```

Renovate does not update the Postgres image. A major version needs the upgrade procedure of CNPG.
The VectorChord version must also stay in the range that Immich supports.

## Media stack

```
Seerr ──request──► Radarr / Sonarr ──search──► Prowlarr ──► indexers (FlareSolverr if tagged)
                        │ ▲
                  grab  │ │ import (hardlink, rename)          Bazarr: subtitles next to the video
                        ▼ │
                    qBittorrent ──► /media/downloads   ──►   /media/movies, /media/shows ──► Jellyfin
```

All apps mount the media volume at `/media`. Thus, the paths are the same in all apps, and an
import is a hardlink. A completed download is in the library immediately. It continues to seed and
does not use the disk space two times. qBittorrent stops to seed at ratio 1 or after 24 hours.
Then Sonarr or Radarr removes the torrent. The copy in the library stays.

### Add a movie or series

Family members use Seerr. Their guide is [movies-and-series.md](movies-and-series.md). Your requests,
and requests from users with *Auto-Approve* (Seerr → *Users*), start immediately. Other requests
wait under *Requests* until you approve them. Discord tells you about them. Discord also tells you
about the issues that users report.

**The sequence after a request:**

1. Radarr or Sonarr searches all indexers. It selects the best release that the quality profile
   permits. The TRaSH rules put good 1080p WEB and Blu-ray groups first. They block fakes,
   re-encodes and low quality.
2. qBittorrent downloads the release.
3. The import renames the file and hardlinks it into the library.
4. Jellyfin shows the title. Discord reports the import.
5. Bazarr adds subtitles, usually in less than one hour.

If no release is acceptable yet, the title stays on the wanted list. Radarr and Sonarr look for new
releases each 15 minutes and get the first release that is acceptable. If a better release comes
later, it replaces the file (an upgrade).

**Add a title directly in Radarr or Sonarr** (more options):

- Radarr → *Movies → Add New* → search. Set root folder `/media/movies`, profile *1080p*, monitor
  *Movie Only* and minimum availability *Released*. Select *Start search for missing movie*. Push
  *Add Movie*.
- Sonarr → *Series → Add New* → search. Set root folder `/media/shows`, profile *1080p* and monitor
  *All Episodes*. For only the episodes from now on, use *Future Episodes*. Set series type
  *Standard* (or *Anime* or *Daily*) and season folders on. Select *Start search for missing
  episodes*. Push *Add*.

**Select the release yourself:** On a movie, season or episode, open **Interactive Search** (the
person icon). It shows all releases, and the reason for each rejected release. Push the download
icon of a release. Use this for a special version, or when the automatic search finds no
acceptable release.

**Profiles:** The two apps have the same two profiles, from TRaSH-Guides through Configarr:

- **1080p** (default): prefers mid-size x265 (HEVC) releases of about 1–2 Mbit/s, for example
  ELiTE (about 400 MB for 44 minutes). They play directly also on a slow line, and the TV and
  modern devices decode HEVC. The order:
  1. mid-size x265
  2. MeGusta and PSA (smaller, a softer picture)
  3. large x265 (episode 0.8–1.2 GB, movie 4–6 GB)
  4. H.264 (the TRaSH quality tiers), when no x265 release exists
  5. rejected: x265 over 1.2 GB (episode) or 6 GB (movie)

  A browser that cannot play HEVC needs a transcode, which the Pi does in software. The scores
  and the size limits are in `apps/media/configarr.yaml` (`custom_formats`).
- **4K, else 1080p:** gets 2160p if a release exists, else 1080p. It upgrades to 2160p when a
  release becomes available.

The minimum sizes for 1080p (Sonarr 2.5 MB per minute, Radarr 8 MB per minute) are below the TRaSH
values, so that the small x265 releases pass.

To get a title in 4K, select **4K, else 1080p**. In Seerr, you find it in the request dialog under
*Advanced* (only for admins and users with advanced requests). Later, you can change it in Radarr or
Sonarr → the title → *Edit*. For other qualities (720p, HDTV, a remux, few seeders), use
*Interactive Search*.

The Pi cannot transcode 4K. Thus, 4K plays only on devices that decode 4K HEVC and HDR (the TV apps,
not most browsers or old phones). A 4K movie uses 15–60 GB.

**Language:** The profiles accept only the original language (an English movie in English). They
reject dubbed releases. Bazarr gives Czech and English subtitles. To permit dubbed releases, change
the language settings in `apps/media/configarr.yaml`.

**Files that you already have:**

1. Copy the files to the Pi with the naming from [setup.md](setup.md) (Jellyfin).
2. In Radarr, use *Movies → Library Import*. In Sonarr, use *Series → Library Import*. Select the
   root folder (`/media/movies` or `/media/shows`) and make sure that each title has the correct
   match.
3. Set the profile *1080p* and select the monitor option:
   - **Movie Only** (in Sonarr: *All Episodes* or *Last Season*): Radarr or Sonarr searches for a
     better release. If it finds one, it replaces your file. Use this for small or low-quality
     files.
   - **None:** Your files stay as they are. Radarr or Sonarr does not download anything for them.
     Use this if you want to keep a special version or dub.
4. Push *Import*.

After the import, Bazarr knows the titles and adds the missing subtitles. Bazarr works only on
titles that Sonarr or Radarr knows. Seerr shows the titles as available.

**Missing episodes of a series that you already have:** Seerr requests only full seasons. If
Jellyfin has a season partially, Seerr cannot request that season.

1. In Sonarr, import the series (*Library Import*). Set monitor to *Last Season* or *Missing
   Episodes*. Select *Start search for missing episodes*.
2. Sonarr keeps the existing files and downloads the missing episodes.
3. In Seerr, push *Settings → Jobs & Cache* → *Sonarr Scan* → *Run Now*.

**Delete a title:** In Radarr or Sonarr → the title → *Delete*. Select *Delete files*. If you
delete the title only in Jellyfin or on the disk, Radarr or Sonarr downloads it again. To let users
request the title again, use *Manage → Clear Data* on the title in Seerr.

### If a download does not start or stops

- **Indexers:** Add indexers by hand in Prowlarr. They are not in Git, because this repository is
  public. Prowlarr sends them to Sonarr and Radarr.
- **No download:** In Sonarr or Radarr, *Activity → Queue* shows the reason. *System → Status* shows
  broken indexers and download client failures. In Prowlarr, test each indexer under *Indexers*.
  Radarr and Sonarr put a failed download on the blocklist and search for a different release.
- **A download stops (stalled):** The release has too few seeders. In *Activity → Queue*, push ✕
  for the release. Select *Blocklist release* and *Search for a replacement*.
- **An indexer is missing in Radarr or Sonarr:** Radarr and Sonarr refuse an indexer if their test
  search finds nothing in their categories (movies 2000s, TV 5000s). The Prowlarr log then shows
  `400` for that app. Use an indexer that has that type of content.
- **The import fails with "hardlink" or "permission":** All pods run as UID 1000. `/srv/media` must
  belong to UID 1000. On the Pi, run `sudo chown -R 1000:1000 /srv/media`.
- **Settings change back:** Configarr does this. Change `apps/media/configarr.yaml` instead.

### VPN for qBittorrent (planned)

At this time, qBittorrent has no VPN. Peers in each swarm see the home IP address, and the ISP sees
which data qBittorrent downloads. The home connection is probably behind CGNAT. Thus, other peers
cannot connect to qBittorrent, and a port forward on the router cannot solve this.

**How a VPN solves this:**

```
┌ qBittorrent pod ─────────────────────────┐
│ qBittorrent ──► Gluetun ══WireGuard══════╪══► VPN server ──► peers
│                 (kill switch)            │      peers see the IP address of the VPN server
└──────────────────────────────────────────┘      the ISP sees only encrypted traffic
```

- [Gluetun](https://github.com/qdm12/gluetun) is a sidecar container in the qBittorrent pod
  (approximately 30–50 MB RAM). The two containers share one network. Thus, all traffic of
  qBittorrent goes through the WireGuard tunnel of Gluetun.
- **Kill switch:** The firewall of Gluetun blocks all traffic outside the tunnel. If the VPN is
  down, qBittorrent has no connection. It cannot use the home IP address.
- **Port forwarding:** The provider opens a port on its server and sends the traffic through the
  tunnel to qBittorrent. Then peers can connect to qBittorrent, also behind CGNAT.
- Only qBittorrent uses the VPN. All other apps use the normal connection.

**Provider:** The provider must have port forwarding. Mullvad and IVPN removed it in 2023. NordVPN
and Surfshark do not have it.

| Provider | Port forwarding | Notes |
|---|---|---|
| **ProtonVPN Plus** (recommended) | Automatic (NAT-PMP). The port changes at each connection. | Gluetun gets the port and sets it in qBittorrent automatically. Swiss, audited no-logs policy. |
| **AirVPN** (alternative) | Fixed. You select the port one time in the client area. | Popular for torrents. You set the port in qBittorrent one time. |
| Private Internet Access | Automatic | Low price. Based in the USA, owned by Kape. |

**Changes in the cluster:**

1. Make a new namespace `downloads` for qBittorrent and Gluetun. Gluetun needs the capability
   `NET_ADMIN`. The namespace `tv` has the Pod Security level baseline, which does not permit
   `NET_ADMIN`. Thus, only this pod gets a namespace with a higher level.
2. Add a second PersistentVolume for `/srv/media` with a PVC in `downloads`. The mount path stays
   `/media`. Thus, imports stay hardlinks.
3. Add Gluetun to the qBittorrent pod. Set `VPN_SERVICE_PROVIDER`, `VPN_TYPE=wireguard` and
   `VPN_PORT_FORWARDING=on`. For ProtonVPN, `VPN_PORT_FORWARDING_UP_COMMAND` sends the new port to
   the qBittorrent API on `127.0.0.1:8080` (`WebUI\LocalHostAuth=false` permits this).
4. Add a case `vpn` in `scripts/seal.sh` for the WireGuard private key (and the address, if the
   provider gives one).
5. In `apps/media/configarr.yaml`, change the qBittorrent host to `qbittorrent.downloads`.
6. Remove the LoadBalancer `qbittorrent-bt` and the router port forward, if one exists.
7. Optional: Gluetun has an HTTP proxy. Add it as an indexer proxy in Prowlarr (through Configarr).
   Then Prowlarr searches also go through the VPN. This helps if the ISP blocks torrent sites.

**Steps for the admin:**

1. Buy the subscription.
2. In the dashboard of the provider, make a WireGuard configuration. For ProtonVPN, select a P2P
   server and enable port forwarding.
3. Run `scripts/seal.sh vpn` and enter the private key.
4. Commit and push.

**Tests before use:**

- The IP address that peers see is the address of the VPN server, not the home IP address.
- Kill switch: Stop the VPN in Gluetun. qBittorrent must then have no connection.
- The forwarded port is open. qBittorrent shows the connection status as connected, not firewalled.

The Pi 5 can do WireGuard at several hundred Mbit/s. Thus, the Wi-Fi stays the limit, not the VPN.

## Share videos (Gokapi)

Gokapi (`https://share.lichnovsky.eu`) shares files through links that expire. The guide for the
users is [share.md](share.md). Gokapi sends the bare address to its *Redirection URL*, which is
the upload page (`/admin`). Without a login, Gokapi shows its login page there.

```
Uploader ──login──► Gokapi on the Pi (through the tunnel: pages and upload)
                         │ stores the file
                         ▼
                 R2 bucket lichnovsky-share (deletes after 15 days)
                         ▲
Viewer ─── link ─────────┘  the video comes directly from R2, not through the tunnel
```

- **Users:** Only persons with an account can upload. Make the accounts in Gokapi under *Users*.
  Give them the upload permission, but not the admin permissions.
- **Expiry:** Each share expires after a number of days (default 14, the maximum) or downloads.
  The uploader selects this. Gokapi then deletes the file. If Gokapi does not delete a file, the R2
  rule deletes it after 15 days. Thus, an expiry of more than 14 days does not work: R2 deletes the
  file first.
- **Download limit:** Gokapi enables a limit of 1 download by default. For Discord, turn the limit
  off: the preview of Discord and each playback count as downloads. Gokapi remembers the setting
  in each browser.
- **Limits:** 5 GB for each file (`GOKAPI_MAX_FILESIZE` in `apps/share/share.yaml`). Gokapi uploads
  in parts of 45 MB, thus the 100 MB limit of the tunnel has no effect.
- **Upload path:** The browser sends the parts to Gokapi on the Pi. Gokapi puts them together on
  the NVMe (`/app/data`), calculates the hash, sends the file to R2 and deletes the local copy. Only
  the downloads go directly from R2.
- **No encryption:** R2 must give the video directly to the browser or to Discord. Thus, do not
  set an encryption level in Gokapi. R2 encrypts the stored data.
- **Costs:** The free tier of R2 is 10 GB of storage (average for the month). Downloads are free.
  Because each file stays at most 14 days, you can upload approximately 20 GB each month for free.
  Above that, each additional 10 GB of average storage costs approximately $0.15 each month. A
  Cloudflare budget alert of $0.01 sends an e-mail at the first cost (refer to
  [cloudflare/README.md](../cloudflare/README.md)). Neither R2 nor Gokapi can set a hard storage
  limit.
- **Backup:** Gokapi's configuration and SQLite database (`gokapi-config` and `gokapi-data`) are
  backed up nightly by k8up (`platform/backups/values.yaml`). The shared files live in R2 and
  expire anyway, so they are not backed up.
- **Run the setup wizard again:** Add `args: ["--reconfigure"]` to the container in
  `apps/share/share.yaml`, push, and open `/setup/` at home. Then remove the line and push.
- **Uploads from outside the home** go through the tunnel. This is acceptable for some uploads. The
  terms of Cloudflare are mainly about the delivery of video, and that goes directly from R2.

## Herdr (coding agents)

[Herdr](https://herdr.dev) runs Claude Code sessions in an isolated pod on the Pi (`apps/herdr/`,
image built from `herdr/` by `.github/workflows/herdr.yml`). Sessions keep working when the laptop
disconnects, and you attach over key-only SSH on `192.168.50.244:2222` (LAN and Tailscale only;
never on Cloudflare).

- **Isolation:** Unprivileged UID `1000`, read-only root filesystem, `1 GiB` memory limit (fits 1–2
  Claude Code sessions), SSH agent forwarding disabled, and strictly **read-only** cluster RBAC
  (`platform/cluster/herdr-rbac.yaml`, no Secrets, no `pods/exec`, no writes). Changes go through
  Git PRs.
- **Host firewall:** Port `2222/tcp` must be allowed from LAN/Tailscale in `ufw`
  (`host/02-setup-pi.sh`).

**First-time setup after first CI build:**

1. Make the GHCR package `lichnovsky-herdr` public (same as `lichnovsky-web` in [setup.md](setup.md)).
2. Add an SSH entry on your laptop (`~/.ssh/config`):
   ```
   Host herdr
     HostName 192.168.50.244
     Port 2222
     User agent
   ```
3. Run `ssh herdr` (verify the host key fingerprint against `kubectl -n herdr logs deploy/herdr`),
   then run `claude` (login), `gh auth login`, and `herdr integration install claude`. **Do not**
   give the agent's GitHub token write access to `JersyJ/lichnovsky` — Argo CD deploys pushes to
   `main` automatically, so write access to this repo would bypass the pod's read-only RBAC.
4. Optionally add `herdr machine add herdr` on your laptop for the unified sidebar, and a TCP
   monitor for `herdr-ssh.herdr.svc.cluster.local:2222` in Uptime Kuma.

## Add a second Pi

1. On the new board, do [setup.md](setup.md) step 3, up to and including the host scripts `01` and
   `02`. Use the name `rpi-02`. Without an SD card, `02-setup-pi.sh` stops at the backup-disk step.
   All steps before it are complete.
2. Join the Pi as an **agent**. One etcd member is sufficient. Two members are *worse* than one.
   ```bash
   ssh -t rpi 'sudo cat /var/lib/rancher/k3s/server/node-token'
   # on rpi-02
   curl -sfL https://get.k3s.io | INSTALL_K3S_VERSION="v1.37.4+k3s1" \
     K3S_URL=https://192.168.50.244:6443 K3S_TOKEN=<token> sh -s - agent --node-name rpi-02
   ```
3. Workloads with a `local-path` volume stay on rpi-01, because each volume is on one node. AdGuard
   is pinned to rpi-01. The second cloudflared replica, Immich machine learning and stateless
   workloads can move to rpi-02.

rpi-02 can also keep a second copy of `/srv/backup`, or a second AdGuard that
[adguardhome-sync](https://github.com/bakito/adguardhome-sync) keeps in sync.

A highly available control plane needs three servers. Two nodes give more capacity, but not more
availability.

## Troubleshooting

| Symptom | Cause / solution |
|---|---|
| App `argocd` stops at *waiting for deletion of hook … argocd-redis-secret-init* | The bootstrap `helm install` made these objects. Argo CD does not delete objects that it does not own. Run `kubectl -n argocd delete job,rolebinding,role,serviceaccount argocd-redis-secret-init`. |
| App `platform` stays *Progressing* after the bootstrap | Its SealedSecrets cannot be decrypted yet ([setup.md, step 6](setup.md#6-argo-cd-and-secrets)). |
| cloudflared is *Running*, but the sites give 1033/530 | No connection to the edge. Possibly outbound UDP 7844 (QUIC) is blocked. Add `--protocol http2` to its arguments. |
| Pods are OOM-killed, but the limits are correct | The memory cgroup is not enabled. Run `grep memory /sys/fs/cgroup/cgroup.controllers`. |
| AdGuard CrashLoop: `bind: address already in use` | A process on the host uses port 53 (`ss -lunp`), or the web UI uses port 80, which belongs to Traefik. |
| Vaultwarden: "not a secure context … Subtle Crypto API" | You opened it with `http://`. Use `https://`. |
| Grafana restarts, and the kernel log shows `gpx_grafana-*` killed | Its plugin processes used more memory than the limit. Increase the limit in `platform/values/kube-prometheus-stack.yaml`. |
| Discord alerts fail: `unsupported protocol scheme` | The pasted webhook URL has an unwanted character. Run `scripts/seal.sh alertmanager-notify` again. |
| Changes do not show on `lichnovsky.eu` | The edge cache of Cloudflare. Send `Cache-Control`, or purge the cache in the dashboard. |
| A certificate stays at `Issuing` | The cert-manager token needs *Zone:DNS:Edit* on `lichnovsky.eu`. |
| The Bitwarden app shows "cannot connect" only away from home | Access is on the full `vault.` host, not only on `/admin`. |
| Backups fail, and the rest-server pod is `Pending` | The SD card is not mounted (`findmnt /srv/backup`). Install the card again and run `sudo mount /srv/backup`. |
| A large upload fails away from home, but works at home | The 100 MB request limit of Cloudflare. Use Tailscale. |
| Tailscale is slow away from home | The connection uses a relay. Do the [Tailscale check](#check-tailscale). |
| An app cannot connect to a different app or to a device at home (timeout) | A NetworkPolicy blocks it. Pods in `vaultwarden`, `papra`, `share`, `tv`, `status` and `web` have explicit Ingress and Egress NetworkPolicies (only Traefik — and Uptime Kuma where monitored — may reach them; internal apps like `flaresolverr` and `lingarr` have no external ingress). Pods in `steward` can connect only to DNS and the internet on port 443 (web push). Only Traefik can connect into `monitoring` (Grafana). On the Pi host, `ufw` (over `iptables-nft`) allows LAN/Tailscale only on ports 22, 53, 80, 443, 2222, 6443, 41641/udp, and 50413. Add the connection to the policy of that namespace or to `host/02-setup-pi.sh`. |
| A NetworkPolicy has no effect | The k3s policy controller cannot read the firewall rules. On the Pi, `sudo journalctl -u k3s \| grep "Aborting sync"` shows it. Usually Tailscale runs in nftables mode: do the [Tailscale check](#check-tailscale). |
| No Tailscale access after the subnet router restarts | Remove `platform/tailscale/connector-host-network.yaml` in Git, push, and delete the `ts-pi-lan-*` pod. At home, `sudo tailscale set --accept-routes=false` on the laptop gives access through the LAN. |
