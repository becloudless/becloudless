
variable "domain" {
  type = string
}

variable "mail_domain" {
  type = string
}

variable "dkim_p" {
  type = string
}

# mailbox (without `mailto:`) receiving the DMARC aggregate reports; empty = no rua tag.
# On another domain, that domain must publish `<domain>._report._dmarc` TXT "v=DMARC1" (RFC 7489 7.1)
variable "dmarc_rua" {
  type    = string
  default = ""
}

# the MX (a name with A records, no CNAME), e.g. a name shared by several servers (one A record each) for several domains; null = `mail_domain`.
# The SPF (`mx a:<mail_domain>`) covers it
variable "mx_host" {
  type    = string
  default = null
}
