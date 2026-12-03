#!/usr/bin/env bash
# Data source `external`: {"file": "...", "extract": "[\"key\"]"} on stdin, {"public_key": "ssh-ed25519 AAAA..."} on stdout.
# The SSH private key is read from the SOPS file, piped to ssh-keygen, and never written to a disk nor printed.
set -euo pipefail

eval "$(jq -r '@sh "file=\(.file) extract=\(.extract)"')"

# the value of a sops key can lack the final newline, which ssh-keygen needs at the end of the key
key=$(sops decrypt --extract "$extract" "$file")
public_key=$(printf '%s\n' "$key" | ssh-keygen -y -f /dev/stdin | cut -d' ' -f1,2)

jq -n --arg public_key "$public_key" '{public_key: $public_key}'
