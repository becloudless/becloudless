terraform {
  required_providers {
    gitea = {
      source  = "go-gitea/gitea"
      version = "~> 0.8"
    }
    external = {
      source  = "hashicorp/external"
      version = "~> 2.3"
    }
  }
}

# A repository of an organization of forgejo, with deploy keys whose public keys are derived from the SSH private keys encrypted with SOPS
# in the repository itself (the host key of a nixos group, the identity of flux): the private key is the only source of truth, the public key is
# never copied. Only the public key is returned by the script, the private key does not reach the state.
# The tools `sops` (with the key to decrypt the files), `ssh-keygen` and `jq` are needed where terraform runs.
data "external" "public_key" {
  for_each = var.secret_keys

  program = ["bash", "${path.module}/public-key.sh"]
  query = {
    file    = each.value.file
    extract = each.value.extract
  }
}

resource "gitea_repository" "this" {
  username       = var.org
  name           = var.name
  description    = var.description
  private        = true
  default_branch = var.default_branch
  auto_init      = false # empty: the history is pushed

  lifecycle {
    prevent_destroy = true
    # the settings of an existing repository that are not managed here (the import keeps them, the defaults of the provider differ from the ones of forgejo)
    ignore_changes = [
      auto_init, gitignores, issue_labels, license, readme, mirror, migration_clone_address, migration_clone_addresse, migration_service,
      ignore_whitespace_conflicts, allow_manual_merge, autodetect_manual_merge, archive_on_destroy,
      migration_issue_labels, migration_milestones, migration_mirror_interval, migration_releases,
    ]
  }
}

resource "gitea_repository_key" "this" {
  for_each = var.secret_keys

  repository = gitea_repository.this.id
  title      = coalesce(each.value.title, each.key)
  key        = data.external.public_key[each.key].result.public_key
  read_only  = var.read_only
}
