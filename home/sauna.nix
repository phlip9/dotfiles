# sauna - Hetzner bare metal server home-manager config
{
  config,
  pkgs,
  phlipPkgs,
  ...
}:
let
  # Agent Center's skill, from the checkout `agent-center-install` builds.
  # see: nixos/mods/agent-center.nix
  agentCenterSkill = config.lib.file.mkOutOfStoreSymlink "${config.home.homeDirectory}/dev/lexe-projects/.agents/skills/agent-center";
in
{
  home.username = "phlip9";
  home.homeDirectory = "/home/phlip9";

  # Preserve state compatibility across Home Manager upgrades.
  home.stateVersion = "25.11";

  imports = [
    ./mods/core.nix

    ./mods/agents.nix
    # ./mods/alacritty.nix
    ./mods/bash.nix
    # ./mods/ctags.nix
    # ./mods/direnv.nix
    # ./mods/fonts.nix
    ./mods/fzf.nix
    ./mods/gdb.nix
    ./mods/gh.nix
    ./mods/git/default.nix
    ./mods/github-agent.nix
    ./mods/gpg-agent.nix
    ./mods/gpg.nix
    # ./mods/hol-light-dev.nix
    ./mods/inputrc.nix
    # ./mods/jdk.nix
    ./mods/jujutsu.nix
    ./mods/lexe.nix
    ./mods/local-bin.nix
    # ./mods/lsyncd.nix
    # ./mods/mpv.nix
    # ./mods/nethack.nix
    # ./mods/niri.nix
    # ./mods/nix-sources.nix
    # ./mods/noctalia.nix
    ./mods/nvim/default.nix
    ./mods/postgres.nix
    ./mods/python.nix
    ./mods/ssh.nix
    ./mods/ssh-agent.nix
    ./mods/tmux.nix
  ];

  home.packages = [
    pkgs.htop
    pkgs.lm_sensors

    pkgs.clangStdenv.cc
    pkgs.go
    pkgs.htmlq
    pkgs.llvmPackages_latest.llvm
    pkgs.openssl
    pkgs.openssl.dev
    pkgs.pkg-config
    pkgs.protobuf
    pkgs.rustup
    pkgs.uv
    pkgs.valgrind
    pkgs.valgrind.dev

    phlipPkgs.antigravity-cli
    phlipPkgs.claude-code
    phlipPkgs.codex
  ];

  # Export the profile's pkg-config path in session and Bash setup.
  home.sessionVariablesExtra = ''
    export PKG_CONFIG_PATH="${config.home.profileDirectory}/lib/pkgconfig"
    export LIBCLANG_PATH="${pkgs.lib.getLib pkgs.clangStdenv.cc.cc}/lib"
  '';
  programs.bash.initExtra = ''
    export PKG_CONFIG_PATH="${config.home.profileDirectory}/lib/pkgconfig"
    export LIBCLANG_PATH="${pkgs.lib.getLib pkgs.clangStdenv.cc.cc}/lib"
  '';

  programs.home-manager.enable = true;

  # Teach Claude Code + Codex agents to raise threads in Agent Center.
  home.file.".claude/skills/agent-center".source = agentCenterSkill;
  home.file.".codex/skills/agent-center".source = agentCenterSkill;

  # --- Services --- #

  # Disable the GUI password prompt on the headless server.
  services.nix-ssh-agent.ssh-askpass = null;

  services.postgres = {
    enable = true;
    ensureDatabases = [
      "lexe-dev"
      "ldk-vss-server-dev"
    ];
  };
}
