+++
title = "OVH Mail"
weight = 10
description = "OVH mail DNS module — inputs, outputs, usage"
+++

Manages OVH-hosted email DNS records and MX configuration required for the self-hosted Mailu stack.

Module path: `terraform/modules/ovh-mail/`

## Purpose

This module provisions:

- MX, SPF, DKIM, and DMARC DNS records on an OVH-managed domain
- Any OVH email account redirections (if used alongside Mailu for external relay)

## Prerequisites

- OVH account with API credentials (`OVH_ENDPOINT`, `OVH_APPLICATION_KEY`, `OVH_APPLICATION_SECRET`, `OVH_CONSUMER_KEY`)
- A domain managed by OVH DNS

## Usage

```hcl
module "ovh_mail" {
  source = "./modules/ovh-mail"

  domain      = "example.com"
  mail_domain = "mail.example.com"
  dkim_p      = "MIIB..."
  mx_host     = "mx.example.net" # optional
}
```

## Inputs

| Name | Type | Description |
|---|---|---|
| `domain` | `string` | The OVH-managed domain name |
| `mail_domain` | `string` | Name of the mail server for the clients (SRV records, SPF `a:`), and the MX when `mx_host` is not set |
| `dkim_p` | `string` | DKIM public key (the `p=` value) |
| `dmarc_rua` | `string` | Mailbox of the DMARC aggregate reports (optional) |
| `mx_host` | `string` | The MX (a name with A records, e.g. shared by several servers and domains); null = `mail_domain` |

## Apply

```bash
cd terraform
terraform init
terraform plan
terraform apply
```

Credentials are read from environment variables. Do not commit them to the repository.

