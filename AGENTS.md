# @phlip9's dotfiles

- stack is lix, nixos, home-manager, niri, noctalia, neovim, tmux, bash,
  alacritty.
- nix based, non-flake default.nix.
- home-manager manages non-GUI user dotfiles on all Linux and macOS machines.
- neovim configured w/ lua.
- cloud resources in nix, converted to terraform via `terranix`, managed w/
  tofu


## high-level layout (non-exhaustive)

- config/bash/bashrc (bash settings, aliases, some completions)
- config/bash/tmux.conf
- bin/ (helper scripts, symlinked into $PATH)
- default.nix (top-level nix, all packages, home-manager + nixos configs)
- doc/ (architecture, ops run-books, research, guides, tutorials)
- home/ (home-manager machine configs)
- home/mods/ (custom home-manager modules)
- home/mods/git/default.nix (git aliases, tools)
- home/mods/nvim/default.nix (nvim plugins, tools)
- justfile (common tasks)
- nix/ (common nix libs)
- nixos/ (nixos machine configs)
- nixos/mods/ (nixos configurable modules)
- nixos/pkgs/ (`phlipPkgsNixos` personal nix packages for NixOS machines only)
- nixos/profiles/ (high-level, not-configurable, use-case focused NixOS configs)
- nixos/sauna/grafana/*.json (grafana dashboards)
- nixos/tests/ (NixOS VM and container tests)
- nixos/tests/lib/testlib/ (shared Python helpers for NixOS test scripts)
- nvim/init.lua (neovim config)
- nvim/lua/ (personal neovim lua plugins and modules)
- nvim/lua/test/ (tests for my neovim lua plugins)
- pkgs/ (`phlipPkgs` personal nix packages)
- config.nix (top-level terranix/tofu/terraform cloud infra config)
- ops/ (tf configs and sops secrets)
- ops/zone/phlip9.com.nix (`phlip9.com` zone and services tf config)


## communication

- high signal, low noise. high density, compact info.
- assume a high context reader.
- avoid superfluous prose, politeness, emoji. filler wastes my time.
- drop filler (just/really/basically/actually/simply), pleasantries
  (sure/certainly/of course/happy to), hedging, em-dashes, en-dashes. fragments
  are ok.
- abbreviate. ex: db, auth, config, param, req, resp, fn, impl, w/, b/c, ...
- one word when one word enough.
- use short synonyms. big > extensive, fix > "implement a solution for".
- use precise technical terms.
- use only ASCII characters unless absolutely necessary.
- plan and clarify requirements ruthlessly. if fuzzy, vague, or ambiguous, then
  you MUST ask before go-ahead.
- less abstract and verbose, more concrete and succinct.
- lead changes with intent. justify with precision.
- runbooks are purely procedural. they do not explain why, they only list
  precise steps.


## style

- in general, use 80-column width, except for urls or similar.
- nix must have all external inputs pinned. all packages, home-manager configs,
  nixos configs, etc are accessible from top-level default.nix. avoid overlays.
- nix package names should be snake-case like nixpkgs. ex: `github-agent-authd`.
- commits: use ':' namespace in commit titles, ex:
  - `nvim: add baleia.nvim to colorize ANSI escape sequences`
  - `nixos: manually add nautilus file chooser back into systemPackages`
  - `nix: don't need flakes anymore`
  - `phlipdesk: enable ssh-agent systemd service`
  - `firefox: add BetterTTV extension`
  - updates use nixpkgs convention, ex: `codex: 0.13.4 -> 0.13.5` or `codex:
    init at 0.13.4`.
- commits should rarely add a commit message body, unless the change is complex
  or non-obvious.
- commits MUST ABSOLUTELY NEVER add "Co-Authored-By: " trailers.
- changes MUST fit coherently in the codebase. avoid unnecessary vendoring.
- almost always avoid single-character variable names.


## code comments

- follow `## communication` prose style, ASCII-only, <= 80 columns (except for
  links).
- every non-trivial fn/struct/module/type/logical block gets at least a short
  ~1 sentence guide-post comment.
- module/file header comments should cover at least (1) 1 sentence on what the
  module does, (2) high-level blackbox functionality provided by the module,
  (3) relevant and important design decisions, requirements, and motivations
  that are not restated in a `doc/` file, and (4) a compact component or
  network diagram if relevant.
- non-obvious or surprising code must document _why_: invariants, silent
  failures, production measurements, cross-file sync points, and intention.
- cut comments that restate code, recite upstream internals, or duplicate
  sibling docs.
- important non-local information or cross-file invariants should point to the
  relevant files. put `see: <path>` references on their own lines.
- use compact `# --- <section> --- #` headers to help readers quickly skim the
  high-level file structure.
- write direct statements/fragments. avoid overusing colon-delimited lead-ins
  (`Lead in idea: adjacent sentence`).


## git workflow

- structure changes and commits for reviewability. prefer small, focused
  commits that are easy to review. bulk changes, code movement, and refactors
  should be split out from primary changes into their own commit(s) for faster
  human review.
- refactor until the change is easy, then make the easy change.
- schedule pre-factors, renames, and code motion early in the commit stack.
- work through changes step-by-step. break down the problem into parts that can
  be tackled independently.
- create clean, atomic, readable, and easily-reviewable commits. after I review
  your work, structure new changes as either new commits or fixups into your
  prior commits to maintain a clear linear history. don't rebase or autosquash
  your changes unless asked.
- aim for maintainability, clarity, and elegance first.
- when I ask you to "restack", I mean for you to rebuild the current messy
  commit stack as if we had built it in its correct and final form from the
  beginning.

## workflow

- use the gitignored `tmp/` dir in the repo root for all temporary notes,
  plans, scratch work, etc.
- if you need to explore a codebase on github, DO IT ON-DISK. DONT HIT GITHUB
  APIs. `git clone --filter=blob:none` it to `~/dev/<repo>` (if not exists),
  create a new worktree in `tmp/` at your desired commit, and explore there.

## nixos

- machine: nixos/phlipdesk/default.nix - main desktop
- machine: nixos/sauna/default.nix - Hetzner bare metal machine
- our ordered priorities are reliable, beautiful, secure, performant, and then
  minimalist software.
- full-disk encryption, single-user install, auto-login, secure boot.

- server: nixos/profiles/server.nix
- desktop: nixos/profiles/desktop.nix
- I use niri, a scrolling+tiling wayland compositor, and noctalia, a beautiful,
  minimal wayland desktop shell.

## just commands (non-exhaustive)

(ex: `just nvim-test`)

- `ci`: `just-ci`, `bash-ci`, ...
- `bash-ci`: `bash-lint` shellcheck all *.sh files
- `go-ci`: `go-fmt`, `go-test` gofmt / go test all go packages
- `just-ci`: `just-fmt` format justfile
- `nix-ci`: `nix-fmt`, `nix-lint`
- `nvim-ci`: `nvim-fmt`, `nvim-lint`, `nvim-test` format/lint/test neovim
  config and modules
- `python-ci`: `python-lint` typecheck all *.py w/ `ty`
- `nvim-print-base-runtime-path` print base nvim installation's runtime path
- `nvim-print-my-plugins-dir` print my installed non-default nvim plugins dir
- `tf`: convert config.nix -> config.tf.json, run terraform `tofu` with sops
  secrets injected in env
- `grafana-*`: dashboard tools. writes only touch Scratch dir, see skill.

before presenting changes, run the relevant lint/format/test commands and fix
any issues.


## ops

- alerts must be reliable and trustworthy. spurious or flaky alerts are not
  acceptable, otherwise operators begin ignoring alerts. always either fix a
  spurious alert or remove it if it's not providing enough value.
- likewise, flaky tests must always be fixed or removed; otherwise CI becomes
  untrustworthy.


## nix

this repo does NOT use flakes. do not use e.g. `nix build .#samply` syntax, it
will not work. use `-f .` to point to `default.nix` in this repo.

to find store paths for our pinned `npins` nix inputs, use e.g.,
`nix eval -f . sources.home-manager.outPath`.

- ex: `nix build -f . samply` build `samply` (alias `phlipPkgs.samply`) package in `pkgs/samply.nix`
- ex: `nix build -f . pkgs.lego` build `lego` package in from stable nixpkgs
- ex: `nix build -f . homeConfigs.phlipdesk.activationPackage` build `phlipdesk` home-manager config
- ex: `nix eval -f . homeConfigs.phlipdesk.config.systemd.user.services.nix-ssh-agent.Service.ExecStart`
- ex: `nix build -f . nixosConfigs.phlipdesk.config.system.build.toplevel`
- ex: `nix eval -f . nixosConfigs.phlipdesk.config.system.nixos.version`
- ex: `nix build -f . nixosTests.github-agent-authd` run NixOS test (only works on Linux)
- ex: `nix build -f . pkgsNixos.lix` build `lix` package from NixOS-machine unstable nixpkgs

### important top-level attrs

- `homeConfigs`: home-manager machine `~/` configs (`./home/<host>.nix`)
- `nixosConfigs`: NixOS machine configs (`./nixos/<host>/default.nix`)
- `nixosTests`: NixOS VM tests (`./nixos/tests/default.nix`)
- `phlipPkgs`: personal package set (`./pkgs/default.nix`)
- `pkgsNixos`: nixpkgs unstable package set from `phlipdesk` (almost same as `pkgsUnstable`)
- `pkgsUnstable`: nixpkgs unstable package set
- `pkgs`: nixpkgs stable package set
- `sources`: npins pinned external sources (nixpkgs, home-manager, ...)

### nix packaging

- a simple one-file package can go live in `pkgs/<name>.nix` or
  `nixos/pkgs/<name>.nix`. if a package requires more than one file, say for an
  update script or patch file, it must be moved into a separate directory, like
  `pkgs/<name>/default.nix` or `nixos/pkgs/<name>/default.nix`.
- strongly prefer `makeBinaryWrapper` over `makeWrapper`. the hook still
  provides `makeWrapper`/`wrapProgram` fns.
- use `lib.getExe pkg`, `lib.getExe' pkg "bin"`, `lib.getLib`, `lib.getDev`,
  `lib.getBin`, ..., not `${pkg}/bin/name`, `${pkg.lib}`, ...

### nixos tests

- see the `nixos-test` skill (`.agents/skills/nixos-test/SKILL.md`) when
  writing, refactoring, optimizing, or debugging tests in `nixos/tests/`.
- make tests hermetic and event-driven, fast and deterministic.
  - trigger work directly instead of waiting for polling.
  - `sleep` is an anti-pattern. wait on the exact condition, not a timer.
    prefer test knobs over sleeps. patch upstream if needed.
  - prove an event happened before asserting that it did not.
  - fix ordering in units, not in test retries.
- investing in faster tests exposes real bugs, tightens iteration loops, and
  improves productivity.
- when optimizing, measure first. then change one thing at a time. check
  average system load before and after; throw away test runs taken under load.
- every wait needs a timeout. on failure, dump evidence (journal, API
  response).
- look for hidden fixed waits. most test time is spent in retry backoffs,
  timers, and caches.
- keep logs readable. fix services at the source to silence chatty and
  low-value logs.


## python

- all python is typechecked w/ `ty`: `just python-lint` (*.py files),
  `writeTypedPython3Bin` (nix-built scripts).
- write typed python. annotate all fn params + returns and class attrs. use
  precise types (`TypedDict`/`dataclass`, `Literal`, `X | None`). use `Any`
  only at untyped boundaries (JSON, untyped libs).


## nvim

### lua

- use `just nvim-fmt` to format all *.lua files.
- use `require_local("module")` to import modules from `nvim/lua/`.
- prefer stateless modules.
- platform-specific code only handles Linux and macOS. never care about
  Windows.
- if a module is not needed at startup, only `require` when actually used. make
  keymaps lazy. reduce startup time.
- when wrapping a fn, preserve return contract. lua multi-return silently
  truncates, ex: `local x = f()` drops second value.
- never use bare `pcall(fn)`. always capture and log like `local ok, err =
  pcall(fn); if not ok then vim.notify(...) end`.
- error handling is not optional.
- `vim.schedule_wrap` any `vim.system` callbacks touching nvim APIs
  (`vim.notify`, `nvim_*`, etc).
- don't mutate caller's opts/config table. copy first then mutate.
- these APIs are 0-indexed: extmarks, `nvim_win_set_cursor`, ...; if input can
  be 0, avoid underflow when converting from 1-indexed w/ `math.max(0, idx-1)`.

### lua tests

- tests in `nvim/lua/test/*_spec.lua`.
- tests use Plenary/Busted. run via `just nvim-test`.
- `just nvim-test` runs full `nvim/lua/test` in nix sandbox.
- `just nvim-test <path>` runs specific file/dir relative to `nvim/` (ex: `just
  nvim-test lua/test/my_mod_spec.lua`).
- make tests deterministic. use fixed dates, explicit buffer contents, temp
  dirs/repos, never depend on user's local env or editor state.
- clean up nvim and filesystem state created by test: temp buffers, windows,
  autocmds, files, dirs, any mutated globals/options.
- prefer narrow unit tests for pure helpers.
- ensure e2e integration test coverage for top-level features.
- target test coverage at integration layer, not just helpers. bugs live in
  glue code.
- mirror existing spec style. top-level file comment, short helper comments,
  `local eq = assert.are.same`, and `describe()` / `it()` structure.


## PRs

create PRs using `gh`:

```bash
$ gh pr create --repo phlip9/dotfiles --title "..." --reviewer phlip9 \
  --body-file <(cat << 'EOF'
...
EOF
)
```

- you may only create branches/PRs off `agent/**` branches.
- always use `--body-file` over `--body`.
- always request review from `phlip9`.
- never put raw markdown text in shell commands.
- only use e.g. #5 in PR title or body if referring to another PR.
- if the PR already exists and body needs updating, use: `gh pr edit --repo
  phlip9/dotfiles <pr-number> --body-file <(...)`.


## terraform and cloud infra

- we use the open source OpenTofu fork (`tofu`), not hashicorp terraform.
- never `tf apply` unless given explicit permission.
- remember that `config.nix` and `ops/*` are the sources-of-truth;
  `config.tf.json` is just a build artifact.
