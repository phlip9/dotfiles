# o11y server: VictoriaLogs log storage and read-only Grafana query proxy.
#
#   local writers ----> VictoriaLogs 127.0.0.1:9428 (insert, admin, read)
#                            ^
#                            | allowlisted /select/logsql/* reads, tenant 0:0
#   Grafana datasource --> nginx 127.0.0.1:9429 (read-only query listener)
#
# VictoriaLogs has no authentication and binds loopback only (same local trust
# model as VictoriaMetrics and Pyroscope). Grafana connects through the nginx
# query listener, which restricts it to allowlisted read endpoints on tenant
# 0:0. Self-metrics are scraped as job `victorialogs`.
#
# see: ./grafana.nix
# see: ./ingest.nix
# see: doc/o11y/README.md
{
  config,
  lib,
  ...
}:

let
  cfg = config.services.phlip9-o11y.server;
  cfgL = cfg.logs;
  cfgVl = config.services.victorialogs;
  cfgGfSec = config.services.grafana.settings.security;
  vlAddr = cfgVl.listenAddress;

  inherit (import ../collector/lib.nix { inherit config; }) hostTargets;

  # --- limits --- #

  # Measured on sauna (2026-12-02, 2 hosts): steady 50 MB RSS, 64 MB cgroup,
  # 0.006 cores; 179 MB RSS peak ingesting both hosts' 12h backlog (75k rows).
  # Disk ~36x compressed, 0.4-0.6 GB per 90d. The memory caps bound query blast
  # radius (policy), not ingest RSS.

  # Hard OOM cap; omit MemoryHigh so runaway queries OOM-kill fast instead of
  # thrashing.
  #
  # Keep in sync: nixos/sauna/grafana/logs.json "Memory:
  # victorialogs.service" description.
  memoryMax = "2G";
  # Soft Go GC target at 75% of `memoryMax`.
  goMemLimit = "1536MiB";
  # Caps VL caches, in-memory parts, and query state (sort/stats pipes) below
  # `goMemLimit` instead of relying on cgroup RAM detection (default 60%).
  memoryAllowed = "1GiB";

  # Best-effort disk cap. VL checks every ~10s and drops the oldest day
  # partitions, but always keeps the newest two days, so a log flood can exceed
  # this. `minFreeDiskSpace` is the hard disk backstop.
  #
  # Keep in sync: nixos/sauna/grafana/logs.json "Stored size" + "VictoriaLogs
  # disk" descriptions.
  maxDiskSpaceUsage = "20GiB";

  # Max decoded OTLP push size (default 64 MiB). Alloy caps post-transform
  # exporter batches at 1 MiB (../collector/logs.nix), so 4 MiB leaves generous
  # framing headroom while bounding per-insert decode buffers.
  # see: <VictoriaLogs>/app/vlinsert/opentelemetry/opentelemetry.go
  # see: ./ingest.nix
  otlpMaxRequestSize = "4MiB";

  # --- query listener --- #

  # Grafana's datasource proxy forwards any path and method for third-party
  # plugins (it only blocks mutating methods for Prometheus, Loki, and ES).
  # Pointing Grafana at raw VL would let any user with query permission insert
  # logs (bypassing ingest host pinning) or hit admin routes (`/internal/*`,
  # `/metrics`, `/flags`, pprof).
  #
  # This loopback nginx listener exposes only allowlisted read endpoints on
  # tenant 0:0 (GET/HEAD/POST, capped live tails, 404 for everything else).
  # Each exact-match location proxies to a literal upstream URI so path tricks
  # (`//`, `..`, `%2F`) cannot change the route. Raw VL must never be the
  # datasource URL or in `data_source_proxy_whitelist` (asserted below).
  queryAddr = cfgL.queryListenAddress;
  queryHost = lib.head (lib.splitString ":" queryAddr);
  queryPort = lib.toInt (lib.last (lib.splitString ":" queryAddr));

  # VL read endpoints for the Grafana plugin (0.34.0), mcp-grafana and
  # local agents. Keep the query client on this listener, even on sauna.
  # see: .agents/skills/o11y/scripts/clients.py
  #
  # Excludes `/select/tenant_ids` (datasource is provisioned),
  # `/select/vmui/*`, and `/select/vmalert/*`.
  #
  # Unreleased plugin main (after 0.34.0) also needs `/select/buildinfo`.
  #
  # see: <VictoriaLogs>/app/vlselect/main.go `processSelectRequest`
  # see: <victorialogs-datasource>/pkg/plugin/{query,datasource}.go
  # see: <mcp-grafana>/tools/loki_backend_victorialogs.go
  readPaths = [
    "/select/logsql/facets"
    "/select/logsql/field_names"
    "/select/logsql/field_values"
    "/select/logsql/hits"
    "/select/logsql/query"
    "/select/logsql/stats_query"
    "/select/logsql/stats_query_range"
    "/select/logsql/stream_field_names"
    "/select/logsql/stream_field_values"
    "/select/logsql/streams"
  ];
  # Long-lived streaming endpoint for Grafana Live tail.
  tailPath = "/select/logsql/tail";

  # VL's tail handler bypasses `-search.maxConcurrentRequests` and query
  # timeouts, so nginx enforces a shared connection cap (excess gets 429).
  tailZone = "victorialogs_tail";
  maxTails = 4;

  readLocationConfig = ''
    # GET implies HEAD in nginx.
    limit_except GET POST {
      deny all;
    }

    # Pin tenant to default 0:0.
    proxy_set_header AccountID "0";
    proxy_set_header ProjectID "0";

    # Stream large responses directly instead of spooling to temp files on `/`.
    proxy_max_temp_file_size 0;
  '';

  readLocation = path: extraConfig: {
    name = "= ${path}";
    value = {
      # Literal upstream URI forwards only this path plus client query args.
      proxyPass = "http://${vlAddr}${path}";
      extraConfig = readLocationConfig + extraConfig;
    };
  };

  # Grafana skips the proxy whitelist when empty and splits entries on spaces
  # and commas. Require single-token entries that include the query listener
  # (./grafana.nix) and exclude raw VL.
  # see: <grafana>/pkg/api/pluginproxy/ds_proxy.go `checkWhiteList`
  gfWhitelist = cfgGfSec.data_source_proxy_whitelist;
  gfWhitelistOk =
    lib.isList gfWhitelist
    && lib.all (entry: builtins.match "[^ ,]+" entry != null) gfWhitelist
    && lib.elem queryAddr gfWhitelist
    && !lib.elem vlAddr gfWhitelist;
in
{
  options.services.phlip9-o11y.server.logs = {
    enable = lib.mkEnableOption "log storage (VictoriaLogs)";

    retentionPeriod = lib.mkOption {
      type = lib.types.str;
      # Keep in sync: nixos/sauna/grafana/logs.json "Stored size"
      # description.
      default = "90d";
      example = "30d";
      description = ''
        Log retention period (`h`, `d`, `w`, `y`, `M` = 31d; bare int = months;
        minimum 1d). Rows older than this are dropped at ingest and expired day
        partitions are deleted hourly.
      '';
    };

    minFreeDiskSpace = lib.mkOption {
      type = lib.types.str;
      # Keep in sync: nixos/sauna/grafana/logs.json "Storage" + "Free disk"
      # descriptions.
      default = "10GiB";
      internal = true;
      description = ''
        Free disk reserve below which VictoriaLogs switches to read-only:
        inserts return 429 (shippers retry from the journal) while queries keep
        working. Raised from VL's 10 MB default to avoid filling the shared
        root filesystem; tests lower it.
      '';
    };

    queryListenAddress = lib.mkOption {
      type = lib.types.strMatching "^127\\.0\\.0\\.1:[0-9]+$";
      default = "127.0.0.1:9429";
      internal = true;
      description = ''
        Loopback `ip:port` for the read-only VictoriaLogs query proxy used as
        Grafana's datasource URL.
      '';
    };
  };

  config = lib.mkIf (cfg.enable && cfgL.enable) {
    assertions = [
      {
        assertion = gfWhitelistOk;
        message = ''
          phlip9-o11y: Grafana's data_source_proxy_whitelist must be a list of
          single host:port tokens including the VictoriaLogs query listener
          (${queryAddr}) and excluding raw VictoriaLogs (${vlAddr}).
        '';
      }
    ];

    services.phlip9-o11y.collector.scrapeConfigs.victorialogs = {
      static_configs = hostTargets vlAddr;
    };

    # --- VictoriaLogs --- #

    # Delete APIs (`-delete.enable`, `-internaldelete.enable`) remain off by
    # default.
    services.victorialogs = {
      enable = true;
      # Upstream default ":9428" binds all interfaces.
      listenAddress = "127.0.0.1:9428";
      extraOptions = [
        # Upstream default is 7d.
        "-retentionPeriod=${cfgL.retentionPeriod}"
        "-storage.minFreeDiskSpaceBytes=${cfgL.minFreeDiskSpace}"
        "-retention.maxDiskSpaceUsageBytes=${maxDiskSpaceUsage}"
        "-memory.allowedBytes=${memoryAllowed}"
        "-opentelemetry.maxRequestSize=${otlpMaxRequestSize}"
        # Single-node deployment; disable cluster RPC endpoints.
        "-internalinsert.disable"
        "-internalselect.disable"
        # Structured JSON logs (also prevents multiline error splitting).
        "-loggerFormat=json"
      ];
    };

    systemd.services.victorialogs.environment.GOMEMLIMIT = goMemLimit;

    # Loopback-only hardening on top of nixpkgs defaults (DynamicUser,
    # DevicePolicy, PrivateUsers, ProtectProc, RestrictAddressFamilies,
    # SystemCallFilter, and most Protect* options).
    systemd.services.victorialogs.serviceConfig = {
      CapabilityBoundingSet = [ "" ];
      IPAddressAllow = [ "localhost" ];
      IPAddressDeny = [ "any" ];
      MemoryMax = memoryMax;
      MemorySwapMax = "512M";
      # Upstream sets "full".
      ProtectSystem = lib.mkForce "strict";
      UMask = "0077";
    };

    # --- query listener --- #

    services.nginx = {
      enable = true;
      # Shared tail cap across the whole listener (constant key; 8-page min).
      appendHttpConfig = ''
        limit_conn_zone $server_name zone=${tailZone}:64k;
      '';
      virtualHosts.victorialogs-query = {
        listen = [
          {
            addr = queryHost;
            port = queryPort;
          }
        ];
        locations = {
          "/".return = "404";
        }
        // lib.listToAttrs (
          map (path: readLocation path "") readPaths
          ++ [
            (readLocation tailPath ''
              limit_conn ${tailZone} ${toString maxTails};
              limit_conn_status 429;
              # Stream rows as VL flushes them.
              proxy_buffering off;
              # VL sends nothing while idle; the 60s default would drop quiet
              # tails.
              proxy_read_timeout 1h;
            '')
          ]
        );
      };
    };
  };
}
