# Architecture

This document tells you which components run, how requests get to them, and why we selected each
component. Read this document first. The installation steps are in [setup.md](setup.md). The daily
work is in [operations.md](operations.md).

## Overview

One Raspberry Pi 5 (8 GB, NVMe SSD) runs k3s. Argo CD deploys all components from this repository.
Thus, you make all changes in Git.

```mermaid
flowchart TB
  GH["GitHub: JersyJ/lichnovsky (public)"] -->|git push| Argo["Argo CD (AppProjects + ApplicationSet)"]

  subgraph Clients["Three ways in, one set of URLs (*.lichnovsky.eu)"]
    direction LR
    Inet["Internet<br/>Cloudflare edge (WAF, Access SSO, TLS)"]
    LAN["Home LAN<br/>AdGuard DNS -> 192.168.50.244"]
    TS["Tailscale (anywhere)<br/>Split DNS -> 192.168.50.244"]
  end

  subgraph Pi["rpi-01 · Raspberry Pi 5 (8 GB) · k3s + ufw host firewall"]
    direction TB

    subgraph Ingress["Ingress & Networking"]
      direction LR
      CF["cloudflared x2"] -->|ClusterIP :80| Traefik["Traefik (ServiceLB :80/:443)<br/>Let's Encrypt wildcard cert · styled error pages"]
      AdGuard["AdGuard Home<br/>hostNetwork :53"]
      TSConn["Tailscale Connector<br/>hostNetwork subnet router"]
    end

    subgraph Workloads["Applications (namespace-scoped, NetworkPolicies)"]
      direction LR
      PublicApps["Public / Access:<br/>Website · Vaultwarden · Papra<br/>Uptime Kuma · Gokapi · Grafana · Argo CD"]
      PrivateApps["LAN / Tailscale only:<br/>Steward · AdGuard UI<br/>Jellyfin + Media stack (Seerr, *arr, qBit, Lingarr)"]
    end

    subgraph Platform["Observability & Backups"]
      direction LR
      Obs["Prometheus · Alertmanager · Loki ◄── Alloy"]
      Bkp["k8up (restic) + SQLite snapshots ──► rest-server"]
    end

    subgraph Storage["Storage"]
      direction LR
      NVMe[("NVMe SSD<br/>app PVCs · /srv/media")]
      SD[("SD card 128 GB<br/>/srv/backup (restic + etcd)")]
    end

    Traefik --> PublicApps
    Traefik --> PrivateApps
    PublicApps -.-> NVMe
    PrivateApps -.-> NVMe
    Bkp --> SD
  end

  Inet -->|Cloudflare Tunnel| CF
  LAN -->|direct HTTPS| Traefik
  TS -->|WireGuard direct| TSConn --> Traefik
  Argo -.->|reconciles| Workloads
  Argo -.->|reconciles| Platform
  Obs -->|alerts| Discord["Discord"]
```

## Three ways in, one set of URLs

Each app has one name, for example `https://vault.lichnovsky.eu`. The path depends on the location
of the client:

| Client | DNS answer | Path | Limits |
|---|---|---|---|
| Internet | Cloudflare (tunnel CNAME) | Cloudflare edge → tunnel → cloudflared → Traefik | 100 MB request body. No video streaming. |
| Home LAN | AdGuard rewrite → `192.168.50.244` | Directly to Traefik | None |
| Tailscale | Split DNS → AdGuard → `192.168.50.244` | Tailnet → subnet router → Traefik | None |

Traefik has a Let's Encrypt wildcard certificate. The certificate uses DNS-01, thus no port must be
open. HTTPS operates the same on all paths. The Bitwarden apps and the Vaultwarden web vault must
have HTTPS. Traefik redirects plain `http://` to HTTPS.

cloudflared uses its own Traefik entry point (`tunnel`, Service `traefik-tunnel`), which is not on
the LAN IP. Only this entry point trusts `X-Forwarded-*` and `CF-Connecting-IP`, so apps see the
real internet client IP. On the LAN and Tailscale entry points, Traefik ignores these headers.
Thus, no device can fake its client IP. The Traefik Service uses `externalTrafficPolicy: Local`,
thus LAN clients keep their own IP. Tailscale clients keep their tailnet address (`100.x`): the
subnet router runs on the network of the Pi, and the Pi itself is the destination, so nothing
masquerades them. An app sees the client IP only if it trusts the Traefik pods
(`10.42.0.0/16`) as a proxy: Gokapi, Jellyfin (`KnownProxies`), qBittorrent (reverse proxy
support), Sonarr, Radarr and Prowlarr (`TrustedNetworks`), Uptime Kuma and Seerr (trust proxy).
AdGuard counts failed logins by the proxy address, so its lock applies to all clients.

**Never enable "no login for local addresses"** (Sonarr, Radarr, Prowlarr, qBittorrent subnet
whitelist, and similar). All requests come through Traefik from a private address, also requests
from the internet for most apps. Such an option would skip the login for everybody.

The Tailscale subnet router (the operator's Connector pod) runs on the network of the Pi, not on
the pod network. A MutatingAdmissionPolicy (`platform/tailscale/connector-host-network.yaml`) sets
`hostNetwork` when the pod is created, because the operator has no option for it. The pod network
masquerades with a random source port for each destination (a "hard" NAT). Through it, remote
devices could not connect directly and used a slow Tailscale relay (DERP). On the network of the
Pi, the NAT is "easy", also behind the CGNAT of the ISP, and connections are direct. After an
operator update, do the Tailscale check in [operations.md](operations.md#check-tailscale).

On the network of the Pi, Tailscale shares the firewall tables with k3s. k3s uses iptables-nft,
and its network policy controller reads all rules with `iptables-save`. In the Tailscale image,
`iptables` is the legacy variant, which the kernel of the Pi does not have. Thus, Tailscale wrote
native nftables rules that `iptables-save` cannot read, and the network policies stopped updating.
The same policy also changes the start command: it links `iptables` to `iptables-nft` and sets
the iptables mode of Tailscale.

The [README](../README.md) shows which apps are public and which apps are behind Cloudflare Access.
Private names have no public DNS record. They are only AdGuard rewrites.

**Access controls only the internet path.** At home and through Tailscale, requests go directly to
Traefik. Thus, each app must use its own login. Sign-up is closed in all apps, and each app has one
admin.

Jellyfin is private, because the CDN terms of Cloudflare do not permit video from your own server
through the CDN. The tunnel is part of the CDN.

## Stack

| Area | Component | Reason |
|---|---|---|
| Kubernetes | **k3s** (embedded etcd) + **ufw** (`iptables-nft`) | One binary with Traefik, ServiceLB and local-path storage. etcd gives snapshots and lets you add nodes. `ufw` blocks direct LAN access to host-network ports like `:3000` and `:9100`. |
| GitOps | **Argo CD**, which also manages itself | UI, `AppProject` RBAC (`platform` vs namespace-scoped `apps`), single `ApplicationSet`, drift detection and self-heal |
| Secrets | **Sealed Secrets** (static key, no 30-day auto-rotation) | Encrypted Secrets that are safe in Git. One offline key backup stays valid until intentionally rotated. |
| Certificates | **cert-manager** + Let's Encrypt DNS-01 | Wildcard certificate for HTTPS on the LAN and Tailscale. No open port. |
| Public ingress | **Cloudflare Tunnel** + **Traefik** | No open ports; operates behind CGNAT with WAF and Access in front. Traefik also serves styled `404` and `502–504` error pages through the `web` app (`platform/cluster/traefik/helmchartconfig.yaml`). |
| Cloudflare configuration | **OpenTofu** (`cloudflare/`), state encrypted in R2 | Single `public_services` map drives the tunnel, DNS and Access alongside rate limits, cache rules, TLS, DNSSEC and the heartbeat Worker. |
| Remote access | **Tailscale operator** | Private access at full speed (Jellyfin, large uploads) |
| DNS | **AdGuard Home** | Ad blocking for the house and split-horizon DNS for the app names |
| Passwords | **Vaultwarden** | Compatible with Bitwarden and very small |
| Documents | **Papra** | Simple document archive with a rootless image |
| Personal inbox | **Steward** (`steward.lichnovsky.eu`) | Private web inbox for Dominik's work steward (`JersyJ/steward`), LAN/Tailscale only with outbound HTTPS for web push |
| File sharing | **Gokapi** + **Cloudflare R2** | Links that expire (for example videos for Discord, which has a 20 MB limit). Only users with an account can upload. Viewers download directly from R2: the CDN terms do not permit video through the tunnel, but R2 is made for it, and its egress is free. |
| Media | **Jellyfin**, direct play | The Pi 5 has no hardware video encoder. Thus, the media must play without transcoding. |
| Media automation | **Seerr**, **Sonarr**, **Radarr**, **Prowlarr**, **qBittorrent**, **Bazarr**, **Lingarr**, **FlareSolverr** | For a request in Seerr, the stack searches, downloads, renames, adds subtitles and translates them via DeepL (Lingarr). The `*arr` images are rootless from home-operations. |
| Media settings as code | **Configarr** (CronJob, each hour) | Applies from Git: TRaSH-Guides quality profiles and naming, root folders, the download client, the Discord connection and the app links of Prowlarr. It does all that Recyclarr does, and more. Buildarr has no maintenance. Notifiarr keeps its configuration on its website. |
| Metrics, alerts | **kube-prometheus-stack** → Discord | Prometheus, Grafana, Alertmanager (distroless), node-exporter |
| Logs | **Loki** (single binary) + **Alloy** | Alloy replaces Promtail (end of life 2026-03-02); Loki ruler alerts on failed logins |
| Uptime | **Uptime Kuma** (isolated `status` namespace) | Checks from the inside, and the public status page powering the website's live dots |
| Heartbeat | **Cloudflare Worker** (each 5 minutes) | Sees from the outside when the full Pi is unavailable |
| Backups | **k8up** (restic) + nightly SQLite `VACUUM INTO` → **restic rest-server** on the SD card | Encrypted, deduplicated snapshots each night, on a second device |
| Website | **Astro**, built by GitHub Actions into an nginx image (`web/`) | Static pages use few resources on the Pi, and Cloudflare caches them fully. Source, build and deployment are in one repository. |
| CI & updates | **GitHub Actions** (`validate.yml`, `web.yml`) + **Renovate** | PR validation (yamllint, gitleaks, shellcheck, OpenTofu, CRD-schema kubeconform, policy checks) and weekly automated update PRs |

The manifests pin all versions. Renovate keeps them current.

**Not used, on purpose:** On one or two Pis, distributed storage (Longhorn, Ceph) costs more RAM
and SSD wear than it saves. Home Assistant operates better on its own device (HAOS).

## Memory

Measured on 2026-12-22 with all apps running: of 8.0 GB, k3s and all pods use 6.5 GB, and **1.55 GB
is available**. To check, look at *available* in `free -m`, not at *free*. *Free* is always low,
because Linux uses unused memory as file cache and releases it when apps need it.

The kubelet evicts pods when less than 256 MB is free. Thus, the real headroom is approximately
1.3 GB.

| Group | Memory | Largest users |
|---|---|---|
| `tv` (Jellyfin, media stack) | 1.98 GB | FlareSolverr 555 MB (Chromium), Jellyfin 280 MB, Sonarr/Bazarr/Seerr/Radarr/Prowlarr 180–255 MB each, Lingarr 110 MB, qBittorrent 35 MB |
| `monitoring` | 1.39 GB | Prometheus 650 MB, Grafana 370 MB, Loki 190 MB, Alloy 95 MB |
| k3s (API server, etcd, kubelet) | 1.28 GB | |
| `argocd` | 0.50 GB | Controller 330 MB |
| `status` | 0.16 GB | Uptime Kuma 165 MB |
| `papra` | 0.13 GB | |
| All other namespaces | 0.53 GB | kube-system 155 MB, cert-manager 105 MB, tailscale 90 MB, AdGuard 70 MB, Steward 70 MB, cloudflared 55 MB, k8up/Vaultwarden/web/Gokapi/backups 10–40 MB each |

The pods request 4.5 GB of approximately 7 GB that the scheduler can give (64 %).

These settings keep the memory use low:

- `GOMEMLIMIT=1300MiB` for k3s (`host/k3s-memory.conf`). Without it, Go lets the heap grow to
  approximately 2× its live data. This setting decreased k3s from 1.8 GB to 1.3 GB.
- `GOMEMLIMIT=650MiB` for the Argo CD controller. Its cache also excludes resource types that change
  frequently (Events, ACME orders). Refer to `platform/values/argocd.yaml`.
- Grafana starts only the datasource plugins that are in use (`disable_plugins` in
  `platform/values/kube-prometheus-stack.yaml`). Each other plugin would be a process of 5–12 MB.
- The kubelet reserves 768 Mi. If less than 256 Mi is free, the kubelet evicts pods
  (`host/k3s-config.yaml`). Thus, at a peak, one pod restarts and the Pi does not freeze.

**Immich operates without machine learning** when you enable it. It uses approximately 0.7–0.9 GB
at idle and 1.5–2 GB during a large import. With the current apps, approximately 0.9 GB stays free
at idle, and nothing during a large import. Before you enable Immich, get approximately 0.5 GB:

1. Decrease the Prometheus retention from 30 to 15 days (approximately 150–250 MB).
2. Remove FlareSolverr (150 MB), if the indexers operate without it.
3. Do the first import during the night, when the other apps are idle.

The machine-learning models of Immich need 1–1.5 GB more, which is more than is free. Refer to
[operations.md → Enable Immich](operations.md#enable-immich).

## Kubernetes structure

Every folder under `apps/` uses a lightweight `kustomization.yaml`. Shared policies (standard app
egress and Traefik-only ingress `NetworkPolicy` templates) live in `components/` as Kustomize
Components. All Helm chart values live in `platform/values/`. Cluster-scoped local
`PersistentVolume`s (`media-library`, `backup-restic`) live in `platform/cluster/storage.yaml`.
`platform/backups/` is a small local Helm chart driven by a single `namespaces:` list in
`platform/backups/values.yaml`.

- The website (`apps/web/`) has one file for each resource; CI writes each new image tag into
  `apps/web/kustomization.yaml`.
- Jellyfin and the media stack live together in `apps/media/` (namespace `tv`) and share the
  `media-library` volume.
- **Data protection:** Every PVC manifest and cluster-scoped PV sets
  `argocd.argoproj.io/sync-options: Prune=false,Delete=false`, and `argocd/apps.yaml` sets
  `preserveResourcesOnDeletion: true` (with no `resources-finalizer`), so removing an element or
  renaming a manifest never cascade-deletes volumes. `ignoreApplicationDifferences` ignores
  `/spec/syncPolicy` so any single app can be paused cleanly without editing Git.

**Namespaces:** Platform components use names for their function (`networking`, `monitoring`,
`tailscale`, `backups`). Apps use `web`, `vaultwarden`, `papra`, `dns` (AdGuard), `tv`, `share`
(Gokapi), `status` (Uptime Kuma), `steward` (Steward inbox) and `photos` (Immich). Jellyfin and
the media stack share the namespace `tv`, because they share the media volume. Uptime Kuma runs in
its own `status` namespace (`baseline` Pod Security) instead of `privileged` `monitoring`.

A SealedSecret is encrypted for one namespace and one name. If you move an app to a different
namespace, you must seal its secrets again.

### Sync order

Argo CD applies the Applications wave by wave. Each wave must be *Healthy* before the next wave
starts. `platform/values/argocd.yaml` adds the Application health check that makes this possible.

| Wave | Applications | Reason |
|---|---|---|
| -11 | `projects` (`AppProject/platform`, `AppProject/apps`) | Enforces cluster-scoped vs strictly namespace-scoped RBAC before any Application syncs |
| -10 | `argocd` | Manages its own upgrades |
| -9 | `sealed-secrets`, `cert-manager` | All later waves need secrets or certificates |
| -8 | `platform` | Namespaces, cluster-scoped PVs (`storage.yaml`), infrastructure secrets, ClusterIssuer, wildcard certificate, Traefik configuration |
| -7 | `kube-prometheus-stack`, `k8up`, `tailscale-operator` (+ `cloudnative-pg`) | Install the CRDs that later apps use |
| -6 | `loki`, `tailscale-config` | Need the Tailscale CRDs. Alloy needs Loki. |
| -5 | `alloy` | Needs Loki |
| 0 | `apps` (`ApplicationSet`) | Deploys all wave-0 Git-path applications |
| 1 | `backups` | Needs the k8up CRDs and the volumes of the apps |

`scripts/validate.py` makes sure of this order. For each custom resource in an enabled app, an
enabled chart or k3s must install its CRD.

## References

- k3s: https://docs.k3s.io · HelmChartConfig: https://docs.k3s.io/helm
- Argo CD sync waves: https://argo-cd.readthedocs.io/en/stable/user-guide/sync-waves/
- Sealed Secrets: https://github.com/bitnami/sealed-secrets
- Alloy (Promtail migration): https://grafana.com/docs/alloy/latest/set-up/migrate/from-promtail/
- Cloudflare CDN terms on video: https://blog.cloudflare.com/updated-tos/
- Jellyfin hardware acceleration: https://jellyfin.org/docs/general/post-install/transcoding/hardware-acceleration/
- Tailscale operator: https://tailscale.com/kb/1236/kubernetes-operator
- k8up: https://docs.k8up.io · restic rest-server: https://github.com/restic/rest-server
- OpenTofu state encryption: https://opentofu.org/docs/language/state/encryption/
