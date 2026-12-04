# configure nix/lix so we can run NixOS container tests
{ config, lib, ... }:
{
  options.phlip9.nix-container-tests.enable = lib.mkEnableOption "nix-container-tests";

  config.nix.settings = lib.mkIf config.phlip9.nix-container-tests.enable {
    auto-allocate-uids = true;
    use-cgroups = true; # optional for CppNix
    extra-system-features = [ "uid-range" ];

    experimental-features = [
      # needed for NixOS container tests
      "auto-allocate-uids"
      "cgroups"
    ];
  };
}
