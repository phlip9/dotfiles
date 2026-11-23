# o11y collector: the shared Grafana Alloy unit that runs every Alloy
# pipeline on this host.
#
#   ./profiling.nix (eBPF profiler) --+
#                                     +--> one Alloy process --push--> sinks
#   ./logs.nix (journal shipper) -----+
#
# Pipelines contribute config fragments (`collector.alloy.pipelines`) plus
# their own unit deltas (caps, sandbox exceptions). This file owns what they
# share: package, config assembly + build-time validation, static `alloy`
# user, memory caps, baseline hardening, remote credential, and the `alloy`
# self-metrics scrape job (incl. `pyroscope_*` / `loki_*` pipeline metrics).
# Alloy runs iff some pipeline is enabled; each works alone.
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

  # Explicit list, not `pipelines != { }`: fragments read `users.users`,
  # which this module defines (infinite recursion).
  anyPipeline = cfgC.profiling.enable || cfgC.logs.enable;

  passwordCredential = "o11y-remote-password";
  passwordPath = alloyLit "/${passwordCredential}";

  # Alloy string/number literals follow JSON escaping.
  alloyLit = builtins.toJSON;

  # Format + build-time validate w/ same Alloy binary (no BPF loaded).
  alloyConfigFile =
    pkgs.runCommand "config.alloy"
      {
        nativeBuildInputs = [ cfgAlloy.package ];
        configFile = pkgs.writeText "config.alloy.unformatted" (
          lib.concatStrings (lib.attrValues cfgA.pipelines)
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
      description = "Loopback HTTP addr (/metrics, /-/ready, UI; no auth).";
    };

    pipelines = lib.mkOption {
      type = lib.types.attrsOf lib.types.lines;
      default = { };
      internal = true;
      description = ''
        Alloy config fragments keyed by pipeline, concatenated in name order
        into one config file.
      '';
    };

    remoteAuth = lib.mkOption {
      type = lib.types.lines;
      default = lib.optionalString (!isLocal) ''
        // Systemd credential (re-read per req, trimmed). 401 isn't retried.
        basic_auth {
          username      = ${alloyLit cfgRemote.username}
          password_file = sys.env("CREDENTIALS_DIRECTORY") + ${passwordPath}
        }
      '';
      readOnly = true;
      internal = true;
      description = ''
        Alloy `basic_auth` block for remote push endpoints ("" if local).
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
        # No telemetry to grafana.com.
        "--disable-reporting"
      ];
    };

    # Default configPath loads /etc/alloy/*.alloy.
    environment.etc."alloy/config.alloy" = {
      source = alloyConfigFile;
    };

    # Static user instead of DynamicUser: stable ownership of the symb-cache
    # + journal cursor (state dir).
    users.users.alloy = {
      isSystemUser = true;
      group = "alloy";
    };
    users.groups.alloy = { };

    systemd.services.alloy = {
      # Restart rather than SIGHUP on config change; pyroscope.ebpf only
      # reloads targets + forward_to, all other args are startup-only.
      restartTriggers = [ alloyConfigFile ];
      reloadTriggers = lib.mkForce [ ];

      # Runaway guard (system.slice has no oomd/cap). Peaked at 1.4 GB on
      # sauna CI bursts (+ BPF maps). Omit MemoryHigh to OOM-kill fast rather
      # than crawl. Soft GC limit at 75% of MemoryMax (overrides Alloy's 90%).
      environment.GOMEMLIMIT = "1500MiB";

      serviceConfig = {
        DynamicUser = lib.mkForce false;
        User = "alloy";
        Group = "alloy";
        # Drop module's systemd-journal group; ./logs.nix re-adds it.
        SupplementaryGroups = lib.mkForce [ ];

        # No caps unless a pipeline needs them (./profiling.nix).
        CapabilityBoundingSet = lib.mkDefault [ "" ];

        # Remote basic auth password (toString prevents store copy).
        LoadCredential = lib.mkIf (!isLocal) [
          "${passwordCredential}:${toString cfgRemote.passwordFile}"
        ];

        # Hardening (VM-tested w/ eBPF profiling). Pipelines relax it.
        DevicePolicy = "closed";
        # Allow any IP for remote DNS; next push retries w/o network-online.
        IPAddressAllow = lib.mkIf isLocal [ "localhost" ];
        IPAddressDeny = lib.mkIf isLocal [ "any" ];
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        # See GOMEMLIMIT note above.
        MemoryMax = "2G";
        MemorySwapMax = "512M";
        # Ambient caps still apply after exec.
        NoNewPrivileges = true;
        PrivateDevices = true;
        PrivateTmp = true;
        ProtectClock = true;
        # cgroup paths come from /proc/<pid>/cgroup.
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
