variable "org" {
  type        = string
  description = "The organization (or the user) that owns the repository. It must exist (`forgejo-orgsync` of the chart app-forgejo creates it)."
}

variable "name" {
  type        = string
  description = "The name of the repository."
  default     = "infra"
}

variable "description" {
  type    = string
  default = ""
}

variable "default_branch" {
  type    = string
  default = "main"
}

variable "secret_keys" {
  type = map(object({
    file    = string
    extract = optional(string, "[\"ssh_host_ed25519_key\"]")
    title   = optional(string) # the key of the map by default (a deploy key is renamed by being recreated)
  }))
  description = <<-EOT
    The deploy keys, by name. `file` is a file encrypted with SOPS and `extract` the path of the SSH private key in it (the sops syntax,
    `["stringData"]["identity"]` for a Kubernetes secret). The public key is derived from it. Forgejo accepts a key once: two entries can not
    have the same private key.
  EOT
  default     = {}
}

variable "read_only" {
  type        = bool
  default     = true
  description = "The deploy keys can only pull (the auto upgrade of the machines and flux only read)."
}
