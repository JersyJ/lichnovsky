resource "cloudflare_zero_trust_tunnel_cloudflared" "pi" {
  account_id = var.account_id
  name       = "lichnovsky-pi"
  config_src = "cloudflare"
}

data "cloudflare_zero_trust_tunnel_cloudflared_token" "pi" {
  account_id = var.account_id
  tunnel_id  = cloudflare_zero_trust_tunnel_cloudflared.pi.id
}

locals {
  # Single source of truth for public hostnames (tunnel ingress, DNS CNAMEs) and Cloudflare Access.
  # Deliberately NOT a wildcard: private apps (tv., dns., steward., *arr.) stay LAN/Tailscale-only.
  public_services = {
    apex = {
      host    = var.domain # website
      enabled = true
    }
    www = {
      host    = "www.${var.domain}"
      enabled = true
    }
    vault = {
      host    = "vault.${var.domain}"
      enabled = true
      # Only the admin page: protecting all of vault. would break the Bitwarden apps.
      access = {
        key  = "vault_admin"
        name = "Vaultwarden admin"
        path = "/admin"
      }
    }
    photos = {
      host    = "photos.${var.domain}"
      enabled = false # Immich (not deployed; set true when enabling argocd/later/immich)
    }
    papra = {
      host    = "papra.${var.domain}"
      enabled = true
      access = {
        key  = "papra"
        name = "Papra"
      }
    }
    status = {
      host    = "status.${var.domain}"
      enabled = true
      access = {
        key  = "status"
        name = "Uptime Kuma"
      }
    }
    argocd = {
      host    = "argocd.${var.domain}"
      enabled = true
      access = {
        key  = "argocd"
        name = "Argo CD"
      }
    }
    grafana = {
      host    = "grafana.${var.domain}"
      enabled = true
      access = {
        key  = "grafana"
        name = "Grafana"
      }
    }
    share = {
      host    = "share.${var.domain}" # Gokapi: pages and uploads only; videos come from R2 directly
      enabled = true
    }
  }

  public_hosts = [
    for svc in values(local.public_services) : svc.host
    if svc.enabled
  ]

  protected_apps = {
    for slug, svc in local.public_services :
    try(svc.access.key, slug) => {
      name   = svc.access.name
      domain = "${svc.host}${try(svc.access.path, "")}"
    }
    if svc.enabled && try(svc.access, null) != null
  }
}

resource "cloudflare_zero_trust_tunnel_cloudflared_config" "pi" {
  account_id = var.account_id
  tunnel_id  = cloudflare_zero_trust_tunnel_cloudflared.pi.id

  config = {
    ingress = concat(
      [for h in local.public_hosts : { hostname = h, service = var.origin_service }],
      [{ service = "http_status:404" }], # required catch-all, must be last
    )
  }
}

resource "cloudflare_dns_record" "public" {
  for_each = toset(local.public_hosts)

  zone_id = var.zone_id
  name    = each.value
  type    = "CNAME"
  content = "${cloudflare_zero_trust_tunnel_cloudflared.pi.id}.cfargotunnel.com"
  proxied = true
  ttl     = 1 # "automatic"; required value for proxied records
  comment = "Cloudflare Tunnel lichnovsky-pi (managed by OpenTofu)"
}
