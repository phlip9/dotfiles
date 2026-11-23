# o11y server: VictoriaLogs (log storage + queries).
#
#   local writers ----> VictoriaLogs 127.0.0.1:9428 (raw: insert, admin, read,
#   (loopback, trusted)      ^                    all tenants)
#                            | allowlisted /select/logsql/* reads, tenant 0:0
#   Grafana datasource --> nginx 127.0.0.1:9429 (read-only query listener)
#   (plugin backend +
#    datasource proxy)
#
# - VictoriaLogs (127.0.0.1:9428) stores logs on local disk (time + size
#   retention, free-space reserve) and serves the LogsQL query API.
# - The read-only query listener (127.0.0.1:9429) is Grafana's datasource
#   URL. See "query listener" below for why it exists.
# - Grafana gets a VictoriaLogs datasource (see ./grafana.nix).
# - VictoriaLogs' own `/metrics` are scraped as job `victorialogs`.
#
# VictoriaLogs has no authn, so it only listens on loopback. Every local
# process can insert, read, and reach its admin routes (same trust as VM +
# Pyroscope). Grafana principals only get the allowlisted read API of the
# default tenant.
#
# See: doc/o11y/README.md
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

  # --- limits (provisional, measure in prod) --- #

  # Measured w/ a throwaway VL on sauna (2026-11-23): ~3.3 MB/day on disk
  # (~300 MB per 90d), 314-409 MB burst RSS while ingesting 24h of journal
  # (123 MB) in one request. Steady-state RSS not measured yet.

  # Hard runaway cap. Omit MemoryHigh to OOM-kill fast rather than crawl.
  memoryMax = "2G";
  # Soft Go GC limit at 75% of `memoryMax`.
  goMemLimit = "1536MiB";
  # VL sizes caches, in-memory parts, and per-query state (sort/stats pipes)
  # from this. Default is 60% of the host (or cgroup) RAM; pin it below
  # `goMemLimit` so it never depends on cgroup detection.
  memoryAllowed = "1GiB";

  # Free-disk reserve: `minFreeDiskSpace` option below.
  # Best-effort runaway guard (~65x sauna's 90d volume). VL checks every
  # ~10s and drops the oldest day partitions until under the limit, but it
  # always keeps the newest two day partitions, so a log flood inside those
  # can still grow past it. `minFreeDiskSpace` is the real disk backstop.
  maxDiskSpaceUsage = "20GiB";

  # Max decoded Loki push (default 64 MiB). VL reads the snappy header
  # first and refuses larger pushes before allocating, so this caps the
  # per-insert buffer too. A full Alloy batch decodes to <= ~1.2 MiB
  # (`batch_size` 1 MiB + first-entry labels + protobuf framing; lines
  # > 1 MiB dropped in ../collector/logs.nix), local or remote.
  # see: <VictoriaMetrics>/lib/protoparser/protoparserutil/compress_reader.go
  # see: ./ingest.nix (wire size)
  lokiMaxRequestSize = "4MiB";

  # --- query listener --- #

  # Grafana's datasource proxy (`/api/datasources/proxy/uid/<uid>/<path>`)
  # forwards any path + method to the datasource URL for this plugin (only
  # Prometheus/Loki/ES types get a POST/PUT/DELETE block). Pointing the
  # datasource at raw VL would let any Grafana principal w/ query permission
  # insert logs (bypassing the ingest host pinning) or hit `/internal/*`
  # partition/flush/merge admin routes, `/metrics`, `/flags`, pprof, ...
  #
  # So Grafana gets this nginx listener instead: exact-match locations for
  # VL's read endpoints, each proxied to a literal upstream URI (the client
  # path never reaches VL, so `//`, `..`, and `%2F` tricks can't change the
  # route), GET/HEAD/POST only, tenant pinned to the default 0:0, live tails
  # capped. Everything else is 404. No auth: loopback, like raw VL.
  #
  # Raw VL must never be the datasource URL nor be in Grafana's
  # `data_source_proxy_whitelist` (asserted below).
  queryAddr = cfgL.queryListenAddress;
  queryHost = lib.head (lib.splitString ":" queryAddr);
  queryPort = lib.toInt (lib.last (lib.splitString ":" queryAddr));

  # Only VL read endpoints w/ a current caller: the Grafana plugin (0.33.1)
  # and mcp-grafana (2.3.0). Agents on this host use raw VL over loopback.
  # Excludes tenant discovery (`/select/tenant_ids`; the datasource is
  # provisioned + immutable), `/select/vmui/*`, `/select/vmalert/*`.
  # Plugin >= 0.35 also needs `/select/buildinfo`: add it w/ that bump.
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
  # Live tailing: long-lived streaming response (Grafana Live tail).
  tailPath = "/select/logsql/tail";

  # VL's tail handler skips `-search.maxConcurrentRequests` and the query
  # deadline, so the concurrency cap lives here: one shared budget for the
  # whole listener (constant key), excess tails get 429.
  tailZone = "victorialogs_tail";
  maxTails = 4;

  readLocationConfig = ''
    # Also admits HEAD (nginx: GET implies HEAD).
    limit_except GET POST {
      deny all;
    }

    # Pin the default tenant 0:0 (VL selects tenant by these headers).
    proxy_set_header AccountID "0";
    proxy_set_header ProjectID "0";

    # Stream large responses at client speed; never spool them to nginx
    # temp files on the root fs.
    proxy_max_temp_file_size 0;
  '';

  readLocation = path: extraConfig: {
    name = "= ${path}";
    value = {
      # Literal upstream URI: nginx sends exactly this path + client args.
      proxyPass = "http://${vlAddr}${path}";
      extraConfig = readLocationConfig + extraConfig;
    };
  };

  # Grafana's datasource proxy skips the whitelist check when it's empty and
  # splits entries on spaces + commas. Require a list of single tokens that
  # has the query listener (./grafana.nix) and lacks raw VL.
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
      default = "90d";
      example = "30d";
      description = ''
        Log retention period (`h`, `d`, `w`, `y`, `M` = 31d; bare int =
        months; min 1d). Rows older than this are dropped at ingest and
        whole day partitions are deleted hourly.
      '';
    };

    minFreeDiskSpace = lib.mkOption {
      type = lib.types.str;
      default = "10GiB";
      internal = true;
      description = ''
        Below this much free disk, VL goes read-only: inserts get 429
        (shippers retry from their journal) while queries keep working.
        Default (VL: 10 MB) raised to stop VL well before the shared root fs
        hits ENOSPC. Tests lower it (free space is the build host's).
      '';
    };

    queryListenAddress = lib.mkOption {
      type = lib.types.strMatching "^127\\.0\\.0\\.1:[0-9]+$";
      default = "127.0.0.1:9429";
      internal = true;
      description = ''
        Loopback `ip:port` of the read-only VictoriaLogs query listener
        (Grafana datasource URL).
      '';
    };
  };

  config = lib.mkIf (cfg.enable && cfgL.enable) {
    assertions = [
      {
        assertion = gfWhitelistOk;
        message = ''
          phlip9-o11y: Grafana's data_source_proxy_whitelist must be a list of
          single host:port tokens incl. the VictoriaLogs query listener
          (${queryAddr}) and w/o raw VictoriaLogs (${vlAddr}).
        '';
      }
    ];

    services.phlip9-o11y.collector.scrapeConfigs.victorialogs = {
      static_configs = hostTargets vlAddr;
    };

    # --- VictoriaLogs --- #

    # Delete API (`-delete.enable`, `-internaldelete.enable`) stays at its
    # default: off.
    services.victorialogs = {
      enable = true;
      # Default ":9428" binds all interfaces.
      listenAddress = "127.0.0.1:9428";
      extraOptions = [
        # Default 7d.
        "-retentionPeriod=${cfgL.retentionPeriod}"
        "-storage.minFreeDiskSpaceBytes=${cfgL.minFreeDiskSpace}"
        "-retention.maxDiskSpaceUsageBytes=${maxDiskSpaceUsage}"
        "-memory.allowedBytes=${memoryAllowed}"
        "-loki.maxRequestSize=${lokiMaxRequestSize}"
        # Single node: no cluster RPC endpoints.
        "-internalinsert.disable"
        "-internalselect.disable"
      ];
    };

    # See `memoryMax` note above.
    systemd.services.victorialogs.environment.GOMEMLIMIT = goMemLimit;

    # Hardening (loopback only). nixpkgs already sets DynamicUser,
    # DevicePolicy, PrivateUsers, ProtectProc, RestrictAddressFamilies,
    # SystemCallFilter, and most Protect* knobs.
    systemd.services.victorialogs.serviceConfig = {
      CapabilityBoundingSet = [ "" ];
      IPAddressAllow = [ "localhost" ];
      IPAddressDeny = [ "any" ];
      MemoryMax = memoryMax;
      MemorySwapMax = "512M";
      # nixpkgs: "full".
      ProtectSystem = lib.mkForce "strict";
      UMask = "0077";
    };

    # --- query listener --- #

    services.nginx = {
      enable = true;
      # Shared tail budget (`tailZone`). Key = this listener's constant
      # server_name. Min zone size is 8 pages.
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
              # Pass rows through as VL flushes them.
              proxy_buffering off;
              # VL sends nothing while no new rows match; the default 60s
              # read timeout would cut idle tails.
              proxy_read_timeout 1h;
            '')
          ]
        );
      };
    };
  };
}
