# Agent Center on sauna

see: nixos/mods/agent-center.nix
see: ~/dev/lexe-projects/agent-center/doc/SETUP.md

## First install

1. Deploy sauna: `just deploy sauna` (service is skipped until step 2).
2. On sauna, as phlip9: `agent-center-install`.
3. On sauna, in ~/dev/dotfiles: `hms` (links the skill into
   `~/.claude/skills`, `~/.codex/skills`).

## Update

1. `git -C ~/dev/lexe-projects pull`
2. `agent-center-install`

Build another checkout: `agent-center-install <path-to-lexe-projects>`.

## Connect

1. Open https://agent-center.phlip9.com, sign in w/ GitHub (phlip9 only).
2. Fallback: `ssh -L 4400:127.0.0.1:4400 sauna`, open http://127.0.0.1:4400

## Check

1. `systemctl status agent-center`
2. `journalctl -u agent-center -f`
3. In a Paseo agent: `agent-center inbox` prints `You owe nothing.`

## Rotate login secrets

1. `sops nixos/sauna/secrets.yaml`: replace
   `agent-center-oauth2-client-secret` (new secret from the GitHub OAuth app
   `phlip9-agent-center`) and/or `agent-center-oauth2-cookie-secret`
   (`openssl rand -base64 32 | tr -- '+/' '-_'`; signs everyone out).
2. `just deploy sauna`

## Data

- `/var/lib/agent-center/` (sqlite db, `backups/`)
