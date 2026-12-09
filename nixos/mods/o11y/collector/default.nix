# o11y collector: host exporters, vmagent scraper, and Alloy pipelines
# (profiling, logs). Pushes to a local server over loopback or to `remote`
# over HTTPS with basic auth.
#
# see: doc/o11y/README.md
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.phlip9-o11y;
  cfgC = cfg.collector;

  inherit (import ./lib.nix { inherit config; })
    exporterTargets
    hostTargets
    ingest
    ;

  cfgVm = config.services.victoriametrics;
  cfgExporters = config.services.prometheus.exporters;
  cfgNixbot = config.services.nixbot;

  cfgRbitcoin = config.services.rbitcoin;
  rbitcoinHealthAddr =
    let
      inherit (cfgRbitcoin.health) address port;
      host = if lib.hasInfix ":" address then "[${address}]" else address;
    in
    "${host}:${toString port}";

  # Loopback only: no auth on /metrics, /targets, or push endpoints.
  vmagentAddr = "127.0.0.1:8429";

  cfgRemote = cfgC.remote;
  isLocal = cfgRemote == null;

  remoteWriteUrl =
    if isLocal then
      "http://${cfgVm.listenAddress}/api/v1/write"
    else
      "${cfgRemote.url}${ingest.metricsPath}";
in
{
  imports = [
    ./nixos-exporter.nix
    ./alloy.nix
    ./profiling.nix
    ./logs.nix
  ];

  options.services.phlip9-o11y.collector = {
    enable = lib.mkEnableOption "o11y collector (exporters, vmagent, Alloy)";

    remote = lib.mkOption {
      default = null;
      description = ''
        Remote ingest target (`server.ingest`). Overrides local `server.enable`
        when both are set. Pushes are best-effort (dropped on failure or queue
        overflow) and do not require network at startup.
      '';
      type = lib.types.nullOr (
        lib.types.submodule {
          options = {
            url = lib.mkOption {
              # HTTPS only since basic auth credentials are sent.
              type = lib.types.strMatching "^https://[^?#]*[^/?#]$";
              example = "https://sauna.phlip9.com/o11y";
              description = ''
                Ingest base URL (`https://<vhost>/o11y`), without a trailing
                slash.
              '';
            };

            username = lib.mkOption {
              type = lib.types.strMatching ingest.usernameRegex;
              default = config.networking.hostName;
              defaultText = lib.literalExpression "config.networking.hostName";
              description = ''
                Basic auth user in the server's `htpasswdFile`. The server
                stamps metrics with `instance=<username>` and logs with
                `host_name=<username>`; keep this equal to
                `collector.profiling.hostLabel`.
              '';
            };

            passwordFile = lib.mkOption {
              type = lib.types.path;
              example = lib.literalExpression (
                "config.sops.secrets.o11y-ingest-password.path"
              );
              description = ''
                Path to the basic auth password secret (trailing whitespace
                trimmed). Root-only permissions are fine; passed via systemd
                credentials (restart vmagent and Alloy on rotation via sops
                `restartUnits`).
              '';
            };
          };
        }
      );
    };

    # Keep job names in sync with Grafana dashboards.
    # see: nixos/sauna/grafana/*.json
    scrapeConfigs = lib.mkOption {
      type = lib.types.attrsOf (pkgs.formats.yaml { }).type;
      default = { };
      internal = true;
      description = ''
        Prometheus `scrape_configs` keyed by `job_name` (use `hostTargets`
        from ./lib.nix). Keyed as an attrset for deterministic ordering.
      '';
    };
  };

  config = lib.mkIf cfgC.enable {
    assertions = [
      {
        assertion = cfg.server.enable || !isLocal;
        message = ''
          phlip9-o11y: collector.enable needs a sink: server.enable on the
          same host, or collector.remote.
        '';
      }
    ];

    # --- vmagent --- #

    services.vmagent = {
      enable = true;
      # Match the server VictoriaMetrics package instead of pkgs.vmagent.
      package = cfgVm.package;
      remoteWrite = {
        url = remoteWriteUrl;
      }
      // lib.optionalAttrs (!isLocal) {
        basicAuthUsername = cfgRemote.username;
        # `toString` prevents Nix from copying the secret into the store.
        basicAuthPasswordFile = toString cfgRemote.passwordFile;
      };
      prometheusConfig.scrape_configs = lib.mapAttrsToList (
        job_name: job: { inherit job_name; } // job
      ) cfgC.scrapeConfigs;
      extraArgs = [
        "-httpListenAddr=${vmagentAddr}"
        # niks3 binds IPv6 loopback; vmagent defaults to IPv4 only.
        "-enableTCP6"
        # Best-effort: skip disk spooling while running and drop new samples
        # when the memory queue fills (clean stop still flushes to
        # CacheDirectory).
        "-remoteWrite.disableOnDiskQueue"
        # Cap the in-memory queue at 100 blocks (100 * queues, vs default
        # 2 * CPUs). One sender suffices per host and absorbs <1s VM restarts.
        "-remoteWrite.queues=1"
        "-loggerFormat=json"
      ];
    };

    systemd.services.vmagent = {
      # Start after VictoriaMetrics locally to avoid initial retry backoff.
      # Remote mode skips network-online.target; vmagent retries (<= 1m
      # backoff).
      after = lib.mkIf isLocal [ "victoriametrics.service" ];

      # Baseline hardening (upstream module only sets DynamicUser).
      serviceConfig = {
        CapabilityBoundingSet = [ "" ];
        DevicePolicy = "closed";
        # Remote mode allows any IP (resolved via DNS).
        IPAddressAllow = lib.mkIf isLocal [ "localhost" ];
        IPAddressDeny = lib.mkIf isLocal [ "any" ];
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        NoNewPrivileges = true;
        PrivateDevices = true;
        PrivateTmp = true;
        PrivateUsers = true;
        ProtectClock = true;
        ProtectControlGroups = true;
        ProtectHome = true;
        ProtectHostname = true;
        ProtectKernelLogs = true;
        ProtectKernelModules = true;
        ProtectKernelTunables = true;
        ProtectProc = "invisible";
        ProtectSystem = "strict";
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
        ]
        # Remote DNS: cgo vmagent resolves via glibc NSS over the nscd socket.
        ++ lib.optional (!isLocal) "AF_UNIX";
        RestrictNamespaces = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        SystemCallArchitectures = "native";
        SystemCallFilter = [
          "@system-service"
          "~@privileged"
        ];
        UMask = "0077";
      };
    };

    services.phlip9-o11y.collector.scrapeConfigs = {
      vmagent.static_configs = hostTargets vmagentAddr;
      node-exporter = lib.mkIf cfgExporters.node.enable {
        static_configs = exporterTargets cfgExporters.node;
      };
      nginx-exporter = lib.mkIf cfgExporters.nginx.enable {
        static_configs = exporterTargets cfgExporters.nginx;
      };
      postgres-exporter = lib.mkIf cfgExporters.postgres.enable {
        static_configs = exporterTargets cfgExporters.postgres;
      };
      nixbot = lib.mkIf cfgNixbot.enable (
        let
          useTLS = config.services.nginx.virtualHosts.${cfgNixbot.domain}.forceSSL;
          port = if useTLS then "443" else "80";
        in
        {
          scheme = if useTLS then "https" else "http";
          # Sets both TLS SNI/verification and the HTTP Host header.
          tls_config.server_name = cfgNixbot.domain;
          static_configs = hostTargets "127.0.0.1:${port}";
        }
      );
      niks3 = lib.mkIf config.services.niks3.enable {
        static_configs = hostTargets config.services.niks3.httpAddr;
      };
      rbitcoin = lib.mkIf (cfgRbitcoin.enable && cfgRbitcoin.metrics) {
        static_configs = hostTargets rbitcoinHealthAddr;
      };
    };

    # --- prometheus-node-exporter --- #

    services.prometheus.exporters.node = {
      enable = true;
      listenAddress = "127.0.0.1";
      port = 9100;
      enabledCollectors = [
        "systemd"
        "processes"
      ];
      extraFlags = [ "--log.format=json" ];
    };

    # --- prometheus-nginx-exporter --- #

    services.prometheus.exporters.nginx = lib.mkIf config.services.nginx.enable {
      enable = true;
      listenAddress = "127.0.0.1";
      port = 9113;
      extraFlags = [ "--log.format=json" ];
    };
    # Expose stub_status for nginx-exporter (bound to loopback below).
    services.nginx.statusPage = lib.mkIf config.services.nginx.enable true;

    # --- prometheus-postgres-exporter --- #

    services.prometheus.exporters.postgres =
      lib.mkIf config.services.postgresql.enable
        {
          enable = true;
          listenAddress = "127.0.0.1";
          port = 9187;
          runAsLocalSuperUser = true;
          # PG 17 moved checkpoints out of pg_stat_bgwriter; required by the
          # "Buffers" panel in Grafana.
          # see: nixos/sauna/grafana/postgres-overview.json
          extraFlags = [
            "--collector.stat_checkpointer"
            "--log.format=json"
          ];
        };

    # --- rbitcoin --- #

    # Serve /metrics on the health listener.
    services.rbitcoin = lib.mkIf cfgRbitcoin.enable {
      health.enable = lib.mkDefault true;
      metrics = lib.mkDefault true;
    };

    # --- nginx stub_status --- #

    # Upstream binds stub_status to all interfaces, which draws bot log spam
    # even with IP allowlisting; bind to loopback instead.
    services.nginx.virtualHosts = lib.mkIf config.services.nginx.enable {
      localhost.listenAddresses = [
        "127.0.0.1"
        "[::1]"
      ];
    };
  };
}
