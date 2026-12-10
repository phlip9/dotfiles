#!/usr/bin/env bash
set -euo pipefail

#
# Export GitHub's GPG public keys as nix/gpg/<label>.<keyid>.asc.
# Run from the repo root. Review stale files after a key removal or rename.
#

# Strip GitHub's optional trailing email. Encode armor for line-based reads.
keys=$(gh api --hostname github.com --paginate users/phlip9/gpg_keys --jq '
  .[] | [
    .key_id,
    ((.raw_key // "") | gsub("\r\n"; "\n") | @base64),
    ((.name // "") | sub(" \\([^()]*@[^()]*\\)$"; ""))
  ] | @tsv
')
if [[ -z "$keys" ]]; then
  printf 'GitHub returned no GPG keys for phlip9\n' >&2
  exit 1
fi

# Validate the export before replacing any tracked files.
staging=$(mktemp -d nix/.gpg.XXXXXX)
trap 'rm -rf "$staging"' EXIT
while IFS=$'\t' read -r key_id encoded label; do
  if [[ ! "$key_id" =~ ^[[:xdigit:]]{16}$ ]]; then
    printf 'Missing or invalid GPG key ID: %s\n' "$key_id" >&2
    exit 1
  fi
  if [[ ! "$label" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
    printf 'Missing or invalid label for GPG key %s: %s\n' "$key_id" "$label" >&2
    exit 1
  fi
  filename="$label.$key_id.asc"
  key_file="$staging/$filename"
  if [[ -e "$key_file" ]]; then
    printf 'Duplicate GPG key filename: %s\n' "$filename" >&2
    exit 1
  fi
  armor=$(printf '%s' "$encoded" | base64 -d)
  printf '%s\n' "$armor" > "$key_file"
  if [[ $(head -n 1 "$key_file") != '-----BEGIN PGP PUBLIC KEY BLOCK-----' ||
        $(tail -n 1 "$key_file") != '-----END PGP PUBLIC KEY BLOCK-----' ]]; then
    printf 'Missing ASCII armor for GPG key %s\n' "$key_id" >&2
    exit 1
  fi
done <<< "$keys"

mkdir -p nix/gpg
mv -f "$staging"/*.asc nix/gpg/
