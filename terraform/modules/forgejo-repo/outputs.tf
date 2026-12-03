output "repository_id" {
  value = gitea_repository.this.id
}

output "public_keys" {
  description = "The public key of each deploy key, by title."
  value       = { for title, key in data.external.public_key : title => key.result.public_key }
}
