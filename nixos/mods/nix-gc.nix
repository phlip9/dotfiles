# Configure `nix-gc` and `nix-optimise` background services to periodically
# cleanup and optimize our `/nix/store`.
{
  lib,
  config,
  ...
}:

{
  options = {
    phlip9.nix-gc.enable = lib.mkEnableOption "nix gc + optimize service";
  };

  config = lib.mkIf config.phlip9.nix-gc.enable {
    nix = {
      # Collect garbage weekly. deletes unused items in the `/nix/store`.
      gc = {
        automatic = true;
        dates = "weekly";
        # args passed to `nix-collect-garbage`
        #   --delete-old           : deletes all older profiles
        #   --delete-older-than Xd : deletes profiles older than X days
        options = "--delete-older-than 7d";
      };

      # Optimise the nix store periodically
      optimise = {
        # Nix will detect files in the store with identical contents and replace
        # them with hard links to a single copy. Can save some disk space.
        automatic = true;
        dates = "weekly";
      };

      settings = {
        # We'll optimise on a schedule, see above.
        auto-optimise-store = false;

        # When free space available drops below `min-free` during a build/deploy
        # trigger a GC until `max-free` bytes are available or there is no more
        # garbage.
        max-free = lib.mkDefault (5 * 1024 * 1024 * 1024); # 5 GiB
        min-free = lib.mkDefault (512 * 1024 * 1024); # 0.5 GiB
      };
    };

    # Reduce priority of nix-gc service (nix-optimise already `idle` class)
    systemd.services.nix-gc.serviceConfig = {
      Nice = 10;
      CPUSchedulingPolicy = "batch";
      IOSchedulingClass = "idle";
      IOSchedulingPriority = 7;
    };
  };
}
