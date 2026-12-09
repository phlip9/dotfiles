# o11y collector: shared Grafana Alloy unit for all Alloy pipelines on a host.
#
#   ./profiling.nix (eBPF profiler) --+
#                                     +--> one Alloy process --push--> sinks
#   ./logs.nix (journal shipper) -----+
#
# Pipelines register config fragments (`collector.alloy.pipelines`) and their
# own unit overrides (caps, sandbox relaxations, groups). This module owns the
# shared unit: package, config assembly and build-time validation, static
# `alloy` user, memory limits, baseline hardening, remote auth credential, and
# the `alloy` self-metrics scrape job. Alloy starts only when at least one
# pipeline is enabled.
#
# see: doc/o11y/README.md
{
  config,
  lib,
  phlipPkgsNixos,
  pkgs,
  ...
}:

let
  cfgC = config.services.phlip9-o11y.collector;
  cfgA = cfgC.alloy;
  cfgAlloy = config.services.alloy;

  inherit (import ./lib.nix { inherit config; }) hostTargets;

  cfgRemote = cfgC.remote;
  isLocal = cfgRemote == null;

  # Check pipeline flags explicitly rather than `pipelines != { }`: fragments
  # read `users.users`, which this module defines (would cause infinite
  # recursion).
  anyPipeline = cfgC.profiling.enable || cfgC.logs.enable;

  passwordCredential = "o11y-remote-password";
  passwordPath = alloyLit "/${passwordCredential}";

  # Alloy string/number literals follow JSON escaping.
  alloyLit = builtins.toJSON;

  # Format and validate at build time with the same Alloy binary (loads no BPF).
  alloyConfigFile =
    pkgs.runCommand "config.alloy"
      {
        nativeBuildInputs = [ cfgAlloy.package ];
        configFile = pkgs.writeText "config.alloy.unformatted" (
          ''
            logging {
              format = "json"
            }

          ''
          + lib.concatStrings (lib.attrValues cfgA.pipelines)
        );
      }
      ''
        alloy fmt "$configFile" > $out
        alloy validate $out
      '';
in
{
  options.services.phlip9-o11y.collector.alloy = {
    listenAddress = lib.mkOption {
      type = lib.types.str;
      default = "127.0.0.1:12345";
      description = ''
        Loopback HTTP address for Alloy (/metrics, /-/ready, UI; no auth).
      '';
    };

    pipelines = lib.mkOption {
      type = lib.types.attrsOf lib.types.lines;
      default = { };
      internal = true;
      description = ''
        Alloy config fragments keyed by pipeline name, concatenated in name
        order into one config file.
      '';
    };

    remoteAuth = lib.mkOption {
      type = lib.types.lines;
      default = lib.optionalString (!isLocal) ''
        // Systemd credential (re-read per request, trimmed); 401 isn't retried.
        basic_auth {
          username      = ${alloyLit cfgRemote.username}
          password_file = sys.env("CREDENTIALS_DIRECTORY") + ${passwordPath}
        }
      '';
      readOnly = true;
      internal = true;
      description = ''
        Alloy `basic_auth` block for remote push endpoints (empty when local).
      '';
    };
  };

  config = lib.mkIf (cfgC.enable && anyPipeline) {
    services.phlip9-o11y.collector.scrapeConfigs.alloy = {
      static_configs = hostTargets cfgA.listenAddress;
    };

    services.alloy = {
      enable = true;
      package = phlipPkgsNixos.grafana-alloy;
      extraFlags = [
        "--server.http.listen-addr=${cfgA.listenAddress}"
        # Disable telemetry to grafana.com.
        "--disable-reporting"
      ];
    };

    # Upstream default configPath loads /etc/alloy/*.alloy.
    environment.etc."alloy/config.alloy" = {
      source = alloyConfigFile;
    };

    # Static user instead of DynamicUser so symbol cache and journal cursor
    # ownership stays stable across restarts.
    users.users.alloy = {
      isSystemUser = true;
      group = "alloy";
    };
    users.groups.alloy = { };

    systemd.services.alloy = {
      # Restart instead of SIGHUP on config changes: pyroscope.ebpf only
      # reloads targets and forward_to; all other args are startup-only.
      restartTriggers = [ alloyConfigFile ];
      reloadTriggers = lib.mkForce [ ];

      # Guard against runaway memory (system.slice has no oomd or cap). Peaked
      # at 1.4 GB during sauna CI bursts (+ BPF maps). Omit MemoryHigh to
      # OOM-kill fast rather than thrash; soft GC limit at 75% of MemoryMax
      # (overrides Alloy's 90% default).
      #
      # Logs pipeline (2026-12-02, sauna + phlipdesk): anon unchanged (median
      # 119-135 MB), RSS +35-50 MB (mapped journal files). The cgroup total
      # reaches MemoryMax at times (before logs too) w/ reclaimable file cache
      # from symbolization and journal reads; 0 OOM kills in the measured 14d.
      environment.GOMEMLIMIT = "1500MiB";

      serviceConfig = {
        DynamicUser = lib.mkForce false;
        User = "alloy";
        Group = "alloy";
        # Drop upstream's systemd-journal group; ./logs.nix re-adds it.
        SupplementaryGroups = lib.mkForce [ ];

        # Drop all caps unless a pipeline (e.g. ./profiling.nix) adds them.
        CapabilityBoundingSet = lib.mkDefault [ "" ];

        # Remote basic auth password (`toString` avoids copying into store).
        LoadCredential = lib.mkIf (!isLocal) [
          "${passwordCredential}:${toString cfgRemote.passwordFile}"
        ];

        # Baseline hardening (VM-tested with eBPF profiling); pipelines relax
        # individual settings as needed.
        DevicePolicy = "closed";
        # Remote mode allows any IP for DNS; pushes retry w/o network-online.
        IPAddressAllow = lib.mkIf isLocal [ "localhost" ];
        IPAddressDeny = lib.mkIf isLocal [ "any" ];
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        # See GOMEMLIMIT above.
        MemoryMax = "2G";
        MemorySwapMax = "512M";
        # Ambient capabilities still apply across exec.
        NoNewPrivileges = true;
        PrivateDevices = true;
        PrivateTmp = true;
        ProtectClock = true;
        # Cgroup paths come from /proc/<pid>/cgroup, not /sys/fs/cgroup.
        ProtectControlGroups = true;
        ProtectHome = true;
        ProtectHostname = true;
        ProtectKernelLogs = lib.mkDefault true;
        ProtectKernelModules = true;
        ProtectKernelTunables = lib.mkDefault true;
        ProtectSystem = "strict";
        RemoveIPC = true;
        RestrictAddressFamilies = [
          "AF_UNIX"
          "AF_INET"
          "AF_INET6"
        ];
        RestrictNamespaces = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        SystemCallArchitectures = "native";
        SystemCallFilter = lib.mkDefault [
          "@system-service"
          "~@privileged"
        ];
        UMask = "0077";
      };
    };
  };
}
