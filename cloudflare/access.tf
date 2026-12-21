resource "cloudflare_zero_trust_access_policy" "owner" {
  account_id       = var.account_id
  name             = "Owner"
  decision         = "allow"
  include          = [for e in var.access_emails : { email = { email = e } }]
  session_duration = "24h"
}

moved {
  from = cloudflare_zero_trust_access_application.admin["Argo CD"]
  to   = cloudflare_zero_trust_access_application.admin["argocd"]
}

moved {
  from = cloudflare_zero_trust_access_application.admin["Grafana"]
  to   = cloudflare_zero_trust_access_application.admin["grafana"]
}

moved {
  from = cloudflare_zero_trust_access_application.admin["Papra"]
  to   = cloudflare_zero_trust_access_application.admin["papra"]
}

moved {
  from = cloudflare_zero_trust_access_application.admin["Uptime Kuma"]
  to   = cloudflare_zero_trust_access_application.admin["status"]
}

moved {
  from = cloudflare_zero_trust_access_application.admin["Vaultwarden admin"]
  to   = cloudflare_zero_trust_access_application.admin["vault_admin"]
}

resource "cloudflare_zero_trust_access_application" "admin" {
  for_each = local.protected_apps

  account_id       = var.account_id
  name             = each.value.name
  type             = "self_hosted"
  domain           = each.value.domain
  session_duration = "24h"

  policies = [{
    id         = cloudflare_zero_trust_access_policy.owner.id
    precedence = 1
  }]
}

# Public status page: these paths bypass Access
resource "cloudflare_zero_trust_access_policy" "public" {
  account_id = var.account_id
  name       = "Public (bypass)"
  decision   = "bypass"
  include    = [{ everyone = {} }]
}

resource "cloudflare_zero_trust_access_application" "status_page" {
  account_id       = var.account_id
  name             = "Uptime Kuma public status page"
  type             = "self_hosted"
  session_duration = "24h"
  destinations = [for p in ["/status", "/status-page", "/api/status-page", "/assets", "/upload", "/icon.svg", "/favicon.ico"] :
    { type = "public", uri = "status.${var.domain}${p}" }
  ]
  policies = [{
    id         = cloudflare_zero_trust_access_policy.public.id
    precedence = 1
  }]
}
