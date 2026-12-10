#!/usr/bin/env bash
set -euo pipefail

#
# Refresh nix/phlip9.keys from GitHub with key titles and SHA256 fingerprints.
# Run from the repo root.
#

# /user/keys reads the active account. Guard against a switched gh login.
login=$(gh api --hostname github.com user --jq .login)
if [[ "$login" != phlip9 ]]; then
  printf 'Expected GitHub login phlip9, got %s\n' "$login" >&2
  exit 1
fi
keys=$(gh api --hostname github.com --paginate user/keys \
  --jq '.[] | [.key, .title] | @tsv')
if [[ -z "$keys" ]]; then
  printf 'GitHub returned no SSH auth keys for phlip9\n' >&2
  exit 1
fi

# Stage next to the destination for atomic replacement after fingerprinting.
keys_file=$(mktemp nix/.phlip9.keys.XXXXXX)
trap 'rm -f "$keys_file"' EXIT
while IFS=$'\t' read -r key title; do
  key_info=$(ssh-keygen -E sha256 -lf /dev/stdin <<< "$key")
  read -r _ fingerprint _ <<< "$key_info"
  if [[ -s "$keys_file" ]]; then
    printf '\n' >> "$keys_file"
  fi
  printf '# %s - %s\n%s\n' "$title" "$fingerprint" "$key" >> "$keys_file"
done <<< "$keys"
chmod 644 "$keys_file"
mv -f "$keys_file" nix/phlip9.keys
