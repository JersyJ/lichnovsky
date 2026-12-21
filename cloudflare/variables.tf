variable "state_passphrase" {
  description = "Passphrase for OpenTofu state/plan encryption (>= 16 characters). Set TF_VAR_state_passphrase."
  type        = string
  sensitive   = true

  validation {
    condition     = length(var.state_passphrase) >= 16
    error_message = "state_passphrase must be at least 16 characters."
  }
}

variable "account_id" {
  description = "Cloudflare account ID (dashboard -> lichnovsky.eu -> Overview, right column)."
  type        = string

  validation {
    condition     = can(regex("^[0-9a-f]{32}$", var.account_id))
    error_message = "account_id must be a 32-character lowercase hexadecimal string."
  }
}

variable "zone_id" {
  description = "Zone ID of lichnovsky.eu (same place as the account ID)."
  type        = string

  validation {
    condition     = can(regex("^[0-9a-f]{32}$", var.zone_id))
    error_message = "zone_id must be a 32-character lowercase hexadecimal string."
  }
}

variable "domain" {
  type    = string
  default = "lichnovsky.eu"
}

variable "access_emails" {
  description = "E-mail addresses allowed through Cloudflare Access (one-time PIN login)."
  type        = list(string)
}

variable "origin_service" {
  description = "Where cloudflared sends every public request: the tunnel entry point of Traefik."
  type        = string
  default     = "http://traefik-tunnel.kube-system.svc.cluster.local:80"
}

variable "discord_webhook_url" {
  description = "Discord channel webhook the heartbeat Worker posts to. Set TF_VAR_discord_webhook_url."
  type        = string
  sensitive   = true

  validation {
    condition     = startswith(var.discord_webhook_url, "https://discord.com/api/webhooks/")
    error_message = "discord_webhook_url must start with https://discord.com/api/webhooks/."
  }
}
