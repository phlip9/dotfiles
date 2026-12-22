# list all available commands
default:
    just --list

# --- top-level --- #

ci: just-ci bash-ci nix-ci go-ci nvim-ci python-ci o11y-test grafana-ci alerting-ci

fmt: just-fmt nix-fmt go-fmt nvim-fmt

lint: bash-lint nix-lint nvim-lint python-lint

test: go-test nvim-test

# --- just --- #

just-ci: just-fmt

just-fmt:
    just --fmt --unstable

# --- bash --- #

bash-ci: bash-lint

bash-lint:
    nix shell -f . pkgs.shellcheck pkgs.fd --command \
        fd --type file '^.*(\.sh|\.bash|bashrc|bwrap-game|hms|nor|rgs)$' \
            --exec shellcheck --external-sources {}

# --- nix --- #

nix-ci: nix-fmt nix-lint

# Simulate nixbot CI eval (nix-eval-jobs on flake checks)
nix-ci-eval *args:
    nix shell -f . phlipPkgsNixos.nixbot-eval-jobs \
        phlipPkgsNixos.nixbot-eval-jobs.nix --command \
        nix-eval-jobs \
            --workers 4 \
            --option eval-cache false \
            --force-recurse \
            --check-cache-status \
            --flake '.#checks.x86_64-linux' \
            {{ args }}

nix-fmt:
    nix shell -f . pkgs.nixfmt pkgs.fd --command \
        fd --extension "nix" --exec nixfmt --width 80 {}

nix-lint:
    nix shell -f . pkgs.nil --command \
        fd --extension "nix" --exec nil diagnostics

# Update package(s) in pkgs/default.nix and nixos/pkgs/default.nix
[positional-arguments]
phlippkgs-update *packages:
    nix-shell pkgs/update/default.nix \
        --arg packageNames "[$(if (( $# )); then printf ' \"%s\"' "$@"; fi) ]"

wallpaper-colors name="default":
    ./just/wallpaper-colors.sh {{ name }}

# --- go --- #

go-ci: go-fmt go-test

go-fmt:
    nix shell -f . pkgs.go pkgs.fd --command \
        fd --type file '^.*\.go$' --exec-batch gofmt -w {}

go-test *args:
    nix shell -f . pkgs.go --command \
        just go-test-inner

go-test-inner:
    mkdir -p /tmp/go-cache
    cd nixos/pkgs/github-webhook && \
        CGO_ENABLED=0 GOCACHE=/tmp/go-cache GO111MODULE=off go test
    cd nixos/pkgs/github-agent-authd && \
        CGO_ENABLED=0 GOCACHE=/tmp/go-cache GO111MODULE=off go test
    cd nixos/pkgs/nixos-exporter && \
        CGO_ENABLED=0 GOCACHE=/tmp/go-cache GO111MODULE=off go test

# --- python --- #

python-ci: python-lint

# Typecheck all *.py w/ ty. ty finds third-party libs via `python3` on PATH.
python-lint:
    nix shell -f . pkgs.ty pythonDev --command \
        ty check --error-on-warning

# --- neovim --- #

nvim-ci: nvim-fmt nvim-lint nvim-test

nvim-fmt:
    nix shell -f . pkgs.emmy-lua-code-style --command \
        CodeFormat format --workspace nvim/ --overwrite

nvim-lint:
    #!/usr/bin/env bash
    set -euo pipefail
    TMPDIR="$(mktemp -d)"
    trap 'rm -rf "$TMPDIR"' EXIT
    DOTFILES="$HOME/dev/dotfiles"

    nix shell -f . pkgs.lua-language-server --command \
      lua-language-server \
        --check nvim/ \
        --checklevel Hint \
        --configpath "$DOTFILES/.luarc.json" \
        --logpath "$TMPDIR/log" \
        --metapath "$TMPDIR/meta"

nvim-test *args:
    ./just/nvim-test.sh {{ args }}

nvim-print-my-plugins-dir:
    nvim --headless \
        -c 'lua print(vim.opt.runtimepath:get()[1] .. "/pack/myNeovimPackages/start")' \
        -c 'qa!' \
        2>&1 1>/dev/null

nvim-print-base-runtime-dir:
    readlink -f "$(dirname "$(readlink -f "$(which nvim)")")/../share/nvim/runtime"

# Boot into Limine UEFI bootloader in a QEMU VM
qemu-bootloader:
    ./bin/qemu-bootloader.sh

# --- deployment --- #

deploy-bootstrap cfg:
    #!/usr/bin/env bash
    set -euxo pipefail

    IFS=$'\n' paths=($(nix build -f . --print-out-paths --no-link \
        pkgsUnstable.nixos-anywhere \
        nixosConfigs.{{ cfg }}.config.system.build.diskoScript \
        nixosConfigs.{{ cfg }}.config.system.build.toplevel))

    nixos_anywhere=${paths[0]}
    disko_script=${paths[1]}
    toplevel=${paths[2]}

    "$nixos_anywhere/bin/nixos-anywhere" -L \
        --store-paths "$disko_script" "$toplevel" \
        root@{{ cfg }}

deploy *args:
    nix shell -f . pkgsUnstable.deploy-rs --command \
        deploy -f . {{ args }}

# run `tf` opentofu/terraform wrapper that injects sops secrets
tf *args:
    nix shell -f . tf --command tf {{ args }}

# run `cf-terraforming` with `tofu` binary + sops secrets
cf-terraforming *args:
    nix shell -f . opentofu pkgs.cf-terraforming --command \
        sops exec-env ops/secrets.yaml 'cf-terraforming --terraform-binary-path "$(which tofu)" {{ args }}'

# Make sure all sops secrets files are encrypted for all relevant keys.
sops-updatekeys:
    #!/usr/bin/env bash
    set -euo pipefail

    combined_regex=$(
        yq -r '.creation_rules[].path_regex | select(. != null)' .sops.yaml \
            | sort -u \
            | paste -sd'|'
    )

    [ -z "$combined_regex" ] && exit 0

    fd --type file --full-path --regex "(${combined_regex})" \
        --exec bash -c 'sops updatekeys --yes {}'

sops-test-fixtures *args:
    SOPS_AGE_KEY_FILE=./nixos/tests/fixtures/keys.txt sops {{ args }}

sops-test-fixtures-edit:
    just sops-test-fixtures \
        --config nixos/tests/fixtures/.sops.yaml \
        nixos/tests/fixtures/secrets.yaml

# Set one test fixture secret from stdin
sops-test-fixtures-set key:
    jq -Rs . \
        | SOPS_AGE_KEY_FILE=./nixos/tests/fixtures/keys.txt sops set \
            --value-stdin nixos/tests/fixtures/secrets.yaml  \
            {{ quote('["' + key + '"]') }}

# Refresh phlip9's GitHub SSH auth keys with their titles and fingerprints.
ssh-updatekeys:
    ./just/ssh-updatekeys.sh

# Export phlip9's GitHub GPG public keys into labeled .asc files.
gpg-updatekeys:
    ./just/gpg-updatekeys.sh

# --- observability --- #

# Read metrics, logs and profiles or triage a time window (see --help)
[positional-arguments]
o11y *args:
    @python3 .agents/skills/o11y/scripts/o11y.py "$@"

# Refresh triage's expected targets when a scrape job or probe changes
o11y-inventory:
    @nix eval --json -f .agents/skills/o11y/scripts/inventory.nix | jq

# Offline fixtures and inventory drift. No credentials or live queries.
o11y-test:
    just o11y-inventory | diff -u .agents/skills/o11y/scripts/inventory.json -
    nix shell -f . pythonDev --command python3 -m unittest discover \
        --start-directory .agents/skills/o11y/scripts --pattern '*_test.py'

# --- grafana --- #

# Dry-run save Grafana dashboard manifests (default: nixos/sauna/grafana/*.json)
[positional-arguments]
grafana-check *files:
    nix shell -f . pkgs.curl pkgs.jq --command ./just/grafana-check.sh "$@"

# Print a dashboard's (file or uid) rows + panels; --queries adds exprs
[positional-arguments]
grafana-outline *args:
    nix shell -f . pkgs.curl pkgs.jq --command ./just/grafana-outline.sh "$@"

# Write a Grafana dashboard (ex: scratch-nginx) to a Git Sync manifest file
[positional-arguments]
grafana-promote scratch-uid file uid="":
    nix shell -f . pkgs.curl pkgs.jq --command ./just/grafana-promote.sh "$@"

grafana-ci: grafana-test

# Unit test the shared jq defs (just/grafana.jq) w/ jq --run-tests, the
# grafana-dashboard skill's dash.py, and grafana-resave's route guard
grafana-test:
    nix shell -f . pkgs.jq --command jq -L just --run-tests just/grafana.jq.test
    nix shell -f . pythonDev --command python3 -m unittest discover \
        --start-directory .agents/skills/grafana-dashboard/scripts \
        --top-level-directory .agents/skills/grafana-dashboard/scripts \
        --pattern '*_test.py'
    nix shell -f . pythonDev --command python3 -m unittest discover \
        --start-directory pkgs/grafana-screenshot --pattern '*_test.py'

# Upload a dashboard file to its Scratch copy (scratch-<stem>); see --help
[positional-arguments]
grafana-push *args:
    nix shell -f . pkgs.curl pkgs.jq --command ./just/grafana-push.sh "$@"

# Run every panel query of dashboards (files or uids) via Grafana
[positional-arguments]
grafana-queries *args:
    nix shell -f . pkgs.curl pkgs.jq --command ./just/grafana-queries.sh "$@"

# Save a Scratch copy through the Grafana UI (fills in UI panel defaults)
[positional-arguments]
grafana-resave *args:
    nix shell -f . grafana-screenshot --command grafana-resave "$@"

# Screenshot a Grafana dashboard or panel to PNG (see --help)
[positional-arguments]
grafana-screenshot *args:
    nix shell -f . grafana-screenshot --command grafana-screenshot "$@"

# --- alerting --- #

alerting-ci: alerting-test

# Unit test sauna's alert rules + Alertmanager routing, offline, in the nix
# sandbox (vmalert-tool, amtool). See nixos/tests/o11y-alerting-unit.nix.
alerting-test:
    nix build -f . nixosTests.o11y-alerting-unit --no-link --print-build-logs

# --- github-agent --- #

# Set GitHub repo ruleset to deny agents access to non-`agents/**` branches.
github-agent-post-repo-ruleset repo:
    ./just/github-agent-post-repo-ruleset.sh {{ repo }}
