# o11y server: write-only HTTPS ingest endpoints for remote collectors.
#
#   remote collector --HTTPS + basic auth--> nginx (existing vhost)
#     POST /o11y/metrics/api/v1/write                 (vmagent -> VM)
#     POST /o11y/profiles/push.v1.PusherService/Push  (Alloy -> Pyroscope)
#     POST /o11y/logs/insert/loki/api/v1/push         (Alloy -> VictoriaLogs)
#     /o11y/* -> 404
#
# Each remote host gets an htpasswd user (`username = hostname`). Nginx pins
# metric `instance` and log `host_name` to the authenticated username and locks
# logs to tenant 0:0. The local collector still writes directly over loopback.
#
# Accepted risks (any valid credential can):
# - write profiles under any `host_name` label (Pyroscope lacks per-request
#   override)
# - overwrite global metric metadata (VictoriaMetrics ignores `extra_label` on
#   HELP/TYPE/UNIT)
# - set arbitrary non-pinned log fields (`service_name`, `level`, `_time`, etc.)
#   and create streams under its own `host_name`
#
# see: ../collector/default.nix
# see: doc/o11y/README.md
{
  config,
  lib,
  ...
}:

let
  cfg = config.services.phlip9-o11y.server;
  cfgI = cfg.ingest;
  cfgVm = config.services.victoriametrics;
  cfgPyroSrv = config.services.pyroscope.settings.server;
  pyroscopeAddr =
    "${cfgPyroSrv.http_listen_address}:" + toString cfgPyroSrv.http_listen_port;
  vlAddr = config.services.victorialogs.listenAddress;

  inherit (import ../collector/lib.nix { inherit config; }) ingest logsPush;

  vhost = config.services.nginx.virtualHosts.${cfgI.vhost};
  httpsOnly = vhost.forceSSL || vhost.onlySSL;

  # `toString` prevents Nix from copying the secret into the store.
  htpasswdPath = toString cfgI.htpasswdFile;

  # 1 when the basic auth username fails `ingest.usernameRegex` (http map).
  badUserVar = "$phlip9_o11y_ingest_bad_user";
  # Use `\z` instead of `$` so PCRE does not match before a trailing newline.
  nginxUsernameRegex = lib.removeSuffix "$" ingest.usernameRegex + "\\z";

  # Shared POST-only and username guard for every ingest location.
  guardConfig = ''
    limit_except POST {
      deny all;
    }

    # Reject non-hostname usernames in the rewrite phase (before auth) to
    # prevent query injection into upstream URLs.
    if (${badUserVar}) {
      return 403;
    }
  '';

  locationConfig = guardConfig + ''

    # Covers Alloy (~4 MiB split) and vmagent (<= 8 MiB uncompressed) batches.
    client_max_body_size 16m;
    # Buffer typical bodies (~10 KiB - 1 MiB) in memory (allocates <= 1m).
    client_body_buffer_size 1m;

    # Fail fast on loopback backends.
    proxy_connect_timeout 5s;
    # Must exceed Alloy's 15s collectInterval to avoid retrying stored pushes;
    # matches vmagent's 1m send timeout.
    proxy_read_timeout 60s;
    proxy_send_timeout 60s;

    # Strip basic auth credentials before proxying.
    proxy_set_header Authorization "";
  '';

  # --- logs --- #

  # Valid credentials may only append rows for their own `host_name` to tenant
  # 0:0. VictoriaLogs reads parameters from the query string (and form bodies
  # via Go `FormValue`), falling back to `VL-*` headers, and selects tenant via
  # `AccountID`/`ProjectID` (or `X-Scope-OrgID`). To ensure only the raw body
  # reaches VictoriaLogs:
  # - URI: literal path + fixed query with `$remote_user` (`proxy_pass` with a
  #   variable drops client query args).
  # - Headers: client headers are stripped (`proxy_pass_request_headers off`,
  #   `recommendedProxySettings = false`); only literal headers are sent below.
  # - Format: require Alloy's exact Content-Type and Content-Encoding, else 415
  #   (blocks form bodies, Loki JSON, and other encodings).
  #
  # Per-push bounds (only authenticated clients reach body buffering/decoding):
  # - Wire size capped by `logsMaxBody` (buffered in memory for Content-Length
  #   pushes; chunked uploads may spill to a temp file).
  # - Decoded size capped by VL's `-loki.maxRequestSize` (./logs.nix).
  # - No `limit_conn`: nginx counts connections before auth, so unauthenticated
  #   clients could starve collectors while nginx drains rejected bodies.
  #
  # see: ../collector/lib.nix `logsPush`
  # see: <VictoriaLogs>/app/vlinsert/loki/loki.go `getCommonParams`
  # see: <VictoriaLogs>/app/vlinsert/insertutil/common_params.go
  # see: <VictoriaLogs>/lib/logstorage/tenant_id.go
  # see: <nginx>/src/http/modules/ngx_http_proxy_module.c `create_request`
  # see: <alloy>/internal/component/common/loki/client/shards.go `send`

  # 1 unless "<Content-Type>:<Content-Encoding>" matches Alloy (nginx maps are
  # case-insensitive).
  badLogsFormatVar = "$phlip9_o11y_ingest_bad_logs_format";
  logsFormat = {
    contentType = "application/x-protobuf";
    contentEncoding = "snappy";
  };

  # Worst-case Alloy push: 1 MiB batch_size (lines > 1 MiB dropped in
  # ../collector/logs.nix) + labels + protobuf framing + snappy (+17%) <= ~1.3
  # MiB. Observed pushes are 1-250 KiB.
  logsMaxBody = "2m";

  logsUpstream =
    "http://${vlAddr}${logsPush.path}?" + logsPush.query "$remote_user";

  logsLocationConfig = guardConfig + ''

    # Runs in the rewrite phase before auth (non-POST is rejected by
    # `limit_except` first).
    if (${badLogsFormatVar}) {
      return 415;
    }

    client_max_body_size ${logsMaxBody};
    client_body_buffer_size ${logsMaxBody};

    # Fail fast on loopback; matches Alloy's 10s `remote_timeout`.
    proxy_connect_timeout 5s;
    proxy_read_timeout 10s;
    proxy_send_timeout 10s;

    proxy_pass_request_headers off;
    proxy_set_header Content-Type "${logsFormat.contentType}";
    proxy_set_header Content-Encoding "${logsFormat.contentEncoding}";
    proxy_set_header AccountID "0";
    proxy_set_header ProjectID "0";
  '';
in
{
  options.services.phlip9-o11y.server.ingest = {
    enable = lib.mkEnableOption "write-only HTTPS ingest endpoints (/o11y/)";

    vhost = lib.mkOption {
      type = lib.types.str;
      example = "sauna.phlip9.com";
      description = ''
        Existing HTTPS-only nginx vhost (`forceSSL` or `onlySSL`) serving
        `/o11y/` (basic auth sends credentials on every request). Collectors
        configure `collector.remote.url = "https://<vhost>/o11y"`.
      '';
    };

    htpasswdFile = lib.mkOption {
      type = lib.types.path;
      example = lib.literalExpression (
        "config.sops.secrets.o11y-ingest-htpasswd.path"
      );
      description = ''
        Secret htpasswd file with `<username>:<hash>` per remote host (matching
        `${ingest.usernameRegex}`; username pins metric `instance` and log
        `host_name`). Must be readable by `services.nginx.user` (re-read per
        request; no reload needed). Use sha512-crypt (`$6$` via
        `openssl passwd -6`; NixOS libxcrypt omits `$5$`).
      '';
    };
  };

  config = lib.mkIf (cfg.enable && cfgI.enable) {
    assertions = [
      {
        assertion = config.services.nginx.enable && httpsOnly;
        message = ''
          phlip9-o11y: server.ingest.vhost "${cfgI.vhost}" must be an
          HTTPS-only nginx vhost (forceSSL or onlySSL): basic auth sends the
          password in every request.
        '';
      }
    ];

    # Allow valid hostnames or empty (unauthenticated requests proceed to 401;
    # nginx rejects empty usernames during auth).
    services.nginx.appendHttpConfig = ''
      map $remote_user ${badUserVar} {
        default 1;
        "" 0;
        "~${nginxUsernameRegex}" 0;
      }
    ''
    + lib.optionalString cfg.logs.enable ''
      map "$content_type:$http_content_encoding" ${badLogsFormatVar} {
        default 1;
        "${logsFormat.contentType}:${logsFormat.contentEncoding}" 0;
      }
    '';

    services.nginx.virtualHosts.${cfgI.vhost}.locations = {
      # Reject unknown paths under prefix without auth (`^~` beats regexes).
      "^~ ${ingest.prefix}/".return = "404";

      "= ${ingest.prefix}${ingest.metricsPath}" = {
        # Variable in proxyPass drops client query args and pins `instance`.
        proxyPass = "http://${cfgVm.listenAddress}/api/v1/write?extra_label=instance=$remote_user";
        basicAuthFile = htpasswdPath;
        extraConfig = locationConfig;
      };

      "= ${ingest.prefix}${ingest.profilesPath}${ingest.pushProcedure}" =
        lib.mkIf cfg.profiling.enable
          {
            proxyPass = "http://${pyroscopeAddr}${ingest.pushProcedure}";
            basicAuthFile = htpasswdPath;
            extraConfig = locationConfig + ''
              # Variable-free proxy_pass forwards client query args; strip them.
              set $args "";
              # Strip tenant header in case multitenancy is ever enabled.
              proxy_set_header X-Scope-OrgID "";
            '';
          };

      "= ${ingest.prefix}${ingest.logsPath}${logsPush.path}" =
        lib.mkIf cfg.logs.enable
          {
            # Variable in proxyPass drops client query args.
            proxyPass = logsUpstream;
            # Avoid adding client-derived X-Forwarded-* headers.
            recommendedProxySettings = false;
            basicAuthFile = htpasswdPath;
            extraConfig = logsLocationConfig;
          };
    };
  };
}
