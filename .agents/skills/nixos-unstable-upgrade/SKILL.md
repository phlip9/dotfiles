---
name: nixos-unstable-upgrade
description: Use to upgrade nixos-unstable to latest
---

# nixos-unstable upgrade

Upgrade `npins/sources.json` `nixos-unstable` from OLD to NEW (default: latest
channel release). Flow:

1. research -> gate: report breaking/non-trivial changes and STOP
2. apply: final commit structure
3. verify: machines, NixOS tests, CI job set
4. lockstep: bump nixbot, niks3, disko, Grafana plugins on top of NEW
5. final report, then improve this skill

Work in the current workspace (the worktree you start in). Rename its
branch in place: `git branch -m agent/nixos-unstable-<yyyy-mm-dd>` (add a
suffix if taken). Don't switch to another branch or create other
worktrees, except short-lived detached verify worktrees under `$art`.
Edit, bump pins, and commit freely at any point. Only the final history
matters. After reordering commits (`git reset` + `git cherry-pick`), check
`git branch --show-current`: a detached HEAD leaves the branch behind.

Release notes are incomplete: option removals and default changes often
land without an entry. Module diffs, the eval probe, and system diffs are
mandatory, not optional.

Use dumber and cheaper subagents for bulk information retrieval, search, and
package + release notes scanning and summarization.

## Blast radius

`nixos-unstable` feeds (see `default.nix`, `nixos/default.nix`):

- `nixosConfigs`: `phlipdesk` (desktop), `sauna` (remote Hetzner bare metal),
  `nixos-iso`, `nixos-iso-headless`
- `nixosTests` (`nixos/tests/default.nix`), built from `pkgsUnstable`
- `phlipPkgsNixos` (`nixos/pkgs/`), built from `pkgsUnstable`
- `config.phlipPkgs` inside NixOS (`nixos/mods/phlippkgs.nix`) rebuilds `pkgs/`
  against unstable, e.g. `phlipPkgs.writeTypedPython3Bin` in grafana and tests
- external NixOS modules pinned separately in npins, imported in
  `nixos/mods/default.nix`: sops-nix, disko, nixbot, niks3, paseo, rbitcoin.
  They can break against new nixpkgs (removed options, removed toolchain
  builders like `buildGo1XXModule`). So can packages built from them, e.g.
  `phlipPkgsNixos.nixbot-cli` and `nixbot-eval-jobs` (patched nix).
  - lockstep (Phase 4, every upgrade): nixbot, niks3, disko.
  - out of scope, own upgrade process: rbitcoin + crane, paseo. sops-nix only
    when broken (1d).
- `phlipPkgsNixos.{grafana-canvas-panel,grafana-pyroscope-datasource}`: Grafana
  plugins. Lockstep (Phase 4).

Package evaluation is unaffected for `homeConfigs` and top-level
`phlipPkgs` (stable `nixpkgs` pin). Their runtime configs can still need
migration when consumed by NixOS packages, including out-of-store symlinks.

## Temporary pins + workarounds

Check each on every upgrade. Drop once obsolete.

- `electron_43` in `nixos/pkgs/{awakened-poe-trade,exiled-exchange-2}.nix`:
  upstream targets Electron 40 and calls main-process `clipboard.readText()`
  synchronously; Electron 44 made it async. Drop once upstream's
  `main/package.json` targets Electron >= 44.
- `ebpf-keep-probes-alive.patch` in `nixos/pkgs/grafana-alloy/`: off-CPU
  BPF links get GC'd after startup (grafana/alloy#7675). Fixed upstream in
  grafana/alloy#7688, not backported to 1.22.x. Drop once nixpkgs'
  `grafana-alloy` >= 1.23.0, then run `nixosTests.o11y-profiling-ebpf`.
- `ebpf-release-failed-mappings.patch` in `nixos/pkgs/grafana-alloy/`
  fixes leaked executable refs on partial `/proc/PID/maps` reads. Check
  Alloy's `go.mod` replacement for `go.opentelemetry.io/ebpf-profiler`.
  Drop the patch and its `preBuild` hook once the pinned fork includes
  open-telemetry/opentelemetry-ebpf-profiler#2221 (`21056b17cbde`) or
  equivalent.

## Version mentions

Update in the `nixos-unstable` commit when NEW changes the version.

- `.agents/skills/grafana-dashboard/SKILL.md` the overview states the Grafana
  major version (ex: "Grafana 13 OSS")

## Setup

```bash
np=~/dev/nixpkgs   # local nixpkgs checkout, `nixos-unstable` branch

# OLD: channel release in the current pin url,
#   e.g. .../nixos-26.11pre1057119.ec2d622de077/nixexprs.tar.xz
jq -r '.pins["nixos-unstable"].url' npins/sources.json

art="$PWD/tmp/nixos-upgrade-<old-rev12>"   # logs, out-links, diffs
mkdir -p "$art"
export TMPDIR="$art"

# baseline builds (OLD pin), before bumping. skip `nixos-iso`. Usually
# cached by CI. Out-links keep GC roots.
for m in phlipdesk sauna; do
  nix build -f . nixosConfigs.$m.config.system.build.toplevel \
    -o "$art/old-$m"
done

# NEW: bump to the latest channel release, then read NEW from the pin url.
# (`--dry-run` doesn't print the new rev.)
npins update nixos-unstable --frozen
jq -r '.pins["nixos-unstable"].url' npins/sources.json

# fast-forward the local nixos-unstable branch to NEW (checkout must be clean)
git -C "$np" status --porcelain
git -C "$np" fetch origin nixos-unstable
git -C "$np" switch nixos-unstable
git -C "$np" merge --ff-only <new-rev>

# full revs + committer dates (for the commit title)
git -C "$np" log -1 --format='%H %cs %s' <old-rev>
git -C "$np" log -1 --format='%H %cs %s' <new-rev>
```

If the user named a rev that differs from the bumped pin, ask first.

## Phase 1: research

### 1a. Inventory what we use

Read, don't guess: `nixos/default.nix`, `nixos/mods/*.nix`,
`nixos/profiles/*.nix`, `nixos/phlipdesk/*.nix`, `nixos/sauna/*.nix`,
`nixos/tests/*.nix`. List enabled services, boot loaders, hardware, kernel,
networking/firewall, security (acme, sudo-rs, tpm2), nix settings, DB version
pins (e.g. `postgresql_18`), assertions (e.g. phlipdesk's nvidia driver
version check). Include implicit modules from profiles (`minimal.nix`,
`headless.nix`, niri, greetd, pipewire, xdg portal).

Trace user config files consumed by those packages (`config/`, `home/`),
not just NixOS options. Use the NEW package's config validator when available;
Nix eval does not catch application schema or palette-token changes. E.g.
`noctalia config validate <file>`, `xremap --validate-config <file>`. Diff
`noctalia config export full` (isolated `XDG_*_HOME`) old vs new to surface
new defaults.

List our patched packages (`grep -lE 'patches|patchPhase' nixos/pkgs/*.nix
nixos/pkgs/*/default.nix`). If NEW bumps a base version, check upstream for
the fix first and review upstream diffs around patched call sites even when
hunks apply cleanly (refactors can silently bypass new upstream logic). Keep
patched-package unit tests inside the derivation (`postCheck`) rather than a
separate build derivation.

### 1b. Release notes

```bash
git -C "$np" diff <old>..<new> -- \
  nixos/doc/manual/release-notes/ doc/release-notes/
```

Pathspecs cover ranges that cross a release branch-off (two `rl-*` files).
Flag every entry touching the inventory, esp. "Backward Incompatibilities".

### 1c. NixOS module diffs

```bash
git -C "$np" diff --stat=200 <old>..<new> -- nixos/modules nixos/lib
git -C "$np" diff <old>..<new> -- <module files from inventory>
git -C "$np" log --oneline <old>..<new> -- <path>   # why it changed
```

Always read core modules too: `system/boot/systemd/`,
`services/hardware/udev.nix`, `system/boot/stage-{1,2}.nix`,
`services/networking/firewall*.nix`, `config/users-groups.nix`,
`config/nix.nix`, `security/pam.nix`, `security/polkit.nix`. Look for:
removed/renamed options, changed defaults, unit ordering/hardening, new
files, runtime migrations.

When a module stops setting a value explicitly, check the upstream default
actually in use (e.g. compile-time defaults in the package's man pages).

Review relevant builder changes under `pkgs/build-support/` and
`pkgs/stdenv/` too. If Rust hooks start forcing system libraries, inspect
affected Cargo.lock files for all matching native `*-sys` crates before
rebuilding; fixing only the first missing library wastes a full rebuild.

### 1d. Eval probe (NEW pin)

Eval every machine and every test; tests set options machines don't.

```bash
attrs=$(
  nix eval --raw -f . nixosConfigs \
    --apply 'cs: toString (map (m: "nixosConfigs.${m}.config.system.build.toplevel") (builtins.attrNames cs))'
  echo
  nix eval --raw -f . nixosTests \
    --apply 'ts: toString (map (t: "nixosTests.${t}") (builtins.attrNames ts))'
)
# Preserve exit status and complete diagnostics independently for each attr.
failed=0
for attr in $attrs; do
  if nix eval --raw -f . "$attr.drvPath" \
    >/dev/null 2>"$art/$attr.eval.log"; then
    echo "$attr exit=0"
  else
    echo "$attr exit=$?"
    failed=1
  fi
  cat "$art/$attr.eval.log"
done
test "$failed" -eq 0
```

- `mkRemovedOptionModule` assertions stop eval early and hide later errors.
  Fix each one and re-eval until clean. For each removed option, grep the
  whole repo (`nixos/`, incl. `nixos/tests/` and the ISO configs in
  `nixos/default.nix`), not just the attr that failed.
- External pin failures: `npins update <pin>`, then review upstream commits
  in range for behavior changes and check each against our config, e.g.
  `curl -s https://api.github.com/repos/<owner>/<repo>/compare/<old>...<new>`.
  Lockstep pins wait for Phase 4 unless they block eval/build here.

### 1e. New builds + diffs

```bash
nix build -f . nixosConfigs.<machine>.config.system.build.toplevel \
  -o "$art/new-<machine>"
nix store diff-closures "$art/old-<machine>" "$art/new-<machine>"
.agents/skills/nixos-unstable-upgrade/scripts/system-diff.sh \
  "$art/old-<machine>" "$art/new-<machine>" > "$art/<machine>.system.diff"
nix shell -f . pkgs.cpio pkgs.zstd pkgs.xz pkgs.gzip --command \
  .agents/skills/nixos-unstable-upgrade/scripts/initrd-diff.sh \
  "$art/old-<machine>" "$art/new-<machine>" > "$art/<machine>.initrd.diff"
```

- `diff-closures`: every package version change. Verify unexpected
  appearances/disappearances against the built artifact (e.g. `--version`,
  `-V`, generated config) before reporting.
- Shared runtime major bumps (`electron`, `jdk`, ...): find every consumer
  (`nix why-depends --all`). Prebuilt apps wrapped w/ nixpkgs' runtime
  (`nixos/pkgs/*` AppImages) run on a version upstream never tested.
  Compare upstream's target version against the runtime's breaking-changes
  doc and grep upstream source for affected APIs; pin the old major if hit.
- `system-diff.sh`: generated-config changes with store hashes and versions
  masked: `etc/` files, unit files, and small generated scripts they
  reference (`refs/`). `Only in` = file added/removed. Shows the concrete
  effect of module changes: dropped/changed config lines, unit ordering and
  hardening, script flags. tzdata and CA bundle dirs show as one digest
  line each. ~30s per machine; run it in the background.
  Colliding masked names (e.g. per-cert `acme-postrun`) retain every
  distinct masked file, sorted by content.
- `initrd-diff.sh`: masked file names, symlink targets and small text files
  (initrd units, udev rules, generated config). Run it
  whenever `diff-closures` shows `initrd-linux` changed. Kernel module
  sizes and version-only module directory changes are ignored; they churn
  on every kernel rebuild. Colliding masked names retain every distinct
  text file. ~10s per machine.
- External pin build failures (builder default changes like
  structuredAttrs, nix bumps breaking carried patches): check upstream HEAD
  for a fix before patching locally, e.g.
  `curl -s "https://api.github.com/repos/<owner>/<repo>/commits?path=<file>"`.
  Then bump and review the range as in 1d.
- systemd major bump: parse the generated tmpfiles with the new
  `systemd-tmpfiles`; new versions tighten parsing. Diff old vs new output:
  `"$art/<v>-<m>/systemd/bin/systemd-tmpfiles" --dry-run --create --remove
  "$art/<v>-<m>"/etc/tmpfiles.d/*.conf 2>&1 | grep -v '^Would'`.
- Once machines build, start the Phase 3 NixOS test build in the
  background; failures are research findings.
- Bootloader installer changes (`limine-install-ng`, `limine.nix`,
  systemd-boot builder): run the upstream VM tests matching our config, e.g.
  `nix build -f . pkgsUnstable.nixosTests.limine.ng.{uefi,secureBoot}`.
- Upstream changelogs for bumps of stateful or public-facing services (DBs,
  web/metrics services), boot-critical packages (kernel, grub, limine,
  nvidia), and anything security-relevant. Cover the entire version range,
  including intervening patch releases; fixes already in OLD are not new
  upgrade benefits. Source changelogs:
  `nix build -f "$np" <pkg>.src`, or GitHub releases.
  - Prioritize hazards on the OLD -> NEW path. Flag breaking API changes
    and changes to on-disk DB schemas, state formats, and indexes. If there
    is reason to believe that there may be a breaking change, then check
    whether NEW can read existing data and whether we need a manual migration.
  - Briefly flag downgrade or rollback warnings in upstream changelogs.
    Skip rollback research and downgrade tests unless requested.
- Metrics exporter bumps (`node_exporter`, ...): dashboards and alert rules
  depend on metric names. Run old and new binaries side by side on spare
  ports, then diff the `/metrics` series names and label sets. Grep
  `nixos/` for any changed name.

### 1f. Classify

- **Breaking**: eval/build failure, removed option/package we use, API
  changes that break callers, incompatible on-disk state, behavior changes
  needing a config change or decision.
- **Runtime risk**: stateful migrations not covered by VM tests (ACME state,
  DB majors), boot-critical bumps (sauna is remote: bootloader, kernel,
  initrd), security posture changes (firewall, hardening), anything needing
  a reboot or post-deploy check.
- **Non-breaking**: other changes to things we use; package bumps.

## Gate: report

If Breaking or Runtime risk is non-empty, or anything needs a user
decision: report and STOP. Otherwise continue and report at the end.

Report (dense, per AGENTS.md style):

1. Breaking: each item w/ cause (nixpkgs commit), fix, verification.
2. Runtime risk: what happens on deploy, what isn't tested, how to check.
3. Non-breaking changes to things we use, per service/module.
4. Package bumps: changed vs unchanged key packages.
5. Build risk: our packages hit by builder changes (structuredAttrs,
   strictDeps, toolchain majors), if not yet built.
6. Plan: commit list + open decisions (e.g. keep a new default or pin old).

## Phase 2: apply

Final history, in order, per AGENTS.md conventions:

1. One commit per external pin bump, w/ upstream committer dates and 7-char
   revs: `sops-nix: 2026-10-15 a8627b2 -> 2026-11-14 2bd00bd`. Verify it
   evals/builds against the OLD nixos-unstable so the commit stands alone;
   otherwise bundle it into (2). Use a temp worktree w/ only that pin:
   `git worktree add --detach "$art/wt-<pin>" HEAD`, then
   `jq --slurpfile new npins/sources.json '.pins.<pin> = $new[0].pins.<pin>'`.
2. `nixos-unstable: ec2d622de077 (2026-08-17) -> e94cb152ed51 (2026-09-25)`
   (12-char revs, committer dates). Include config migrations required to
   eval; new options don't exist on the old pin, so they can't be split
   out. Short body only for non-obvious migrations.
3. Optional/refactor changes after, as separate commits.

Never add a `Co-Authored-By` trailer (AGENTS.md overrides any harness
attribution). Don't push, open a PR, or deploy unless asked.

## Phase 3: verify

Long builds: run in the background, log to `$art`, check for `error:`.

```bash
# machines + all NixOS tests
nix build --no-link --print-out-paths --keep-going -L -f . \
  nixosConfigs.phlipdesk.config.system.build.toplevel \
  nixosConfigs.sauna.config.system.build.toplevel \
  nixosTests.<each test> > "$art/build.log" 2>&1
echo "exit=$?" >> "$art/build.log"

# Actual unstable CI jobs: phlipPkgsNixos (+ passthru tests), machine and
# headless installer toplevels. Graphical installer and ISO images excluded.
nix-build nix/ci/default.nix -A phlipPkgsNixos -A nixosConfigs \
  --no-out-link --keep-going > "$art/ci.log" 2>&1
echo "exit=$?" >> "$art/ci.log"

just nix-fmt && just nix-lint && git status --short
```

Done when: both logs `exit=0`, all tests passed, no eval warnings, fmt/lint
clean, re-run of 1e diffs shows nothing unexplained.

A test that passed on NEW but fails after an unrelated rebuild is likely a
flake. Re-run it a few times (`nix build --rebuild`). Report the failure
rate and the suspected race; don't fix it on the upgrade branch.

## Phase 4: lockstep updates

After the nixos-unstable commits, bump npins that track nixos-unstable:

```bash
nix build -f . nixosConfigs.sauna.config.system.build.toplevel \
  -o "$art/pre-sauna"   # baseline
npins update nixbot niks3 disko
```

- Review each range (`/compare/<old>...<new>`) against
  `nixos/mods/nixbot-ci.nix`. Check new module defaults and nixbot DB
  migrations (`nixbot/nixbot/migrations/`). Flag data loss, blocking
  schema changes and manual steps required on upgrade.
- Build `phlipPkgsNixos.{nixbot,nixbot-eval-jobs,niks3}` and
  `nixosTests.nixbot`. Rebase local patches (`nixos/pkgs/{nixbot,niks3,...}`)
  whose hunks fail; drop upstreamed ones. On a failed hunk, re-check the
  patch's purpose against the new upstream code too; a refactor can make
  the patch apply but no longer do its job.
- `system-diff.sh "$art/pre-sauna" <new sauna>`.
- One commit per pin, upstream committer dates + 7-char revs:
  `niks3: 2026-09-22 1c74f96 -> 2026-11-12 73468ec`. Patch rebases go in
  the pin's commit. Split `npins/sources.json` per pin from HEAD:
  `git show HEAD:npins/sources.json | jq --indent 2 --slurpfile new
  "$art/sources.full.json" '.pins.<pin> = $new[0].pins.<pin>'`. Stage
  deletions w/ `git add -A <paths>`.

Then the Grafana plugins, one commit each
(`grafana-canvas-panel: 13.4.0 -> 13.5.0`). A plugin that needs a newer
Grafana fails the sauna build (`gfPluginsCheck`). `nixosTests.o11y` loads
canvas; the pyroscope datasource loads only w/ profiling enabled
(`nixosTests.o11y-profiling`, `o11y-ingest`).

```bash
just phlippkgs-update grafana-canvas-panel grafana-pyroscope-datasource
```

## Final report

Commits, what was verified (commands + results), deviations from plan, and a
post-deploy checklist per machine:

- sauna (remote): `systemctl --failed`; journals of services with stateful
  migrations (e.g. `acme-*` renewals, postgresql, nixbot DB migrations);
  `journalctl -u niks3 -u nixbot` for new startup warnings; Hetzner rescue
  ready before rebooting if bootloader/kernel/initrd changed.
- phlipdesk: reboot if kernel, nvidia, bootloader, or initrd changed.

## Improve this skill

After a successful run, improve this skill (`SKILL.md`, `scripts/`) in a
separate commit, `ai: nixos-unstable-upgrade: <what>`, and list the changes
in the final report. Review the run for:

- friction: commands that failed, were slow, or needed workarounds
- misses: anything found late (in verify, or by the user) that research
  should have caught -> add a step or check
- noise: steps or script output that only produced false positives ->
  tighten or drop
- drift: machines, tests, external pins, CI jobs, or paths that changed ->
  update blast radius and commands

Keep it generic. Add a pitfall only if it will likely recur; delete
one-off or stale notes. The run's findings belong in the report and commit
messages, not here. After editing `scripts/`, shellcheck manually
(`just bash-lint` skips hidden dirs):

```bash
nix shell -f . pkgs.shellcheck --command \
  shellcheck .agents/skills/nixos-unstable-upgrade/scripts/*.sh
```
