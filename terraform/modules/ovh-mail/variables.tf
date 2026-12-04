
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