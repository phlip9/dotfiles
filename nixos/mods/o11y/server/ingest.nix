# o11y server: write-only ingest endpoints for remote collectors.
#
#   remote collector --HTTPS + basic auth--> nginx (existing vhost)
#     POST /o11y/metrics/api/v1/write   (vmagent)
#       -> VictoriaMetrics /api/v1/write?extra_label=instance=<username>
#     POST /o11y/profiles/push.v1.PusherService/Push   (Alloy)
#       -> Pyroscope, same path (if `server.profiling.enable`)
#     POST /o11y/logs/insert/loki/api/v1/push   (Alloy)
#       -> VictoriaLogs, same path w/ fixed query + headers, tenant 0:0,
#          extra_fields=host_name=<username> (if `server.logs.enable`)
#     /o11y/* -> 404
#
# One htpasswd user per host (`username = hostname`); nginx pins sample
# `instance` and log `host_name` to the username. Local collector still
# writes over loopback.
#
# Accepted risks (any valid credential can):
# - write profiles under any `host` label (Pyroscope lacks per-req override)
# - overwrite metric metadata (HELP/TYPE/UNIT) globally (VM ignores
#   `extra_label` on metadata)
# - choose any log `service_name` (and so create any number of streams of
#   its own `host_name`), `level`, `_time`, or other non-pinned field
#
# See: ../collector/default.nix
# See: doc/o11y/README.md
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

  # Prevent Nix from copying secret path into store.
  htpasswdPath = toString cfgI.htpasswdFile;

  # 1 if basic auth username fails `ingest.usernameRegex` (set in http map).
  badUserVar = "$phlip9_o11y_ingest_bad_user";
  # Same w/ a strict end: PCRE `$` also matches before a final newline.
  nginxUsernameRegex = lib.removeSuffix "$" ingest.usernameRegex + "\\z";

  # POST-only + username guard, shared by every ingest location.
  guardConfig = ''
    limit_except POST {
      deny all;
    }

    # Block non-hostname usernames in rewrite phase (before auth) to prevent
    # query injection into upstream URL.
    if (${badUserVar}) {
      return 403;
    }
  '';

  locationConfig = guardConfig + ''

    # Covers Alloy (~4 MiB split) + vmagent (<= 8 MiB uncompressed) batches.
    client_max_body_size 16m;
    # Keep typical bodies (~10 KiB - 1 MiB) in memory (allocates min(body, 1m)).
    client_body_buffer_size 1m;

    # Fail fast on loopback backends.
    proxy_connect_timeout 5s;
    # Must exceed Alloy's collectInterval (15s) so 504 doesn't trigger retries
    # of already-stored pushes; matches vmagent's 1m send timeout.
    proxy_read_timeout 60s;
    proxy_send_timeout 60s;

    # Don't forward basic auth creds to backends.
    proxy_set_header Authorization "";
  '';

  # --- logs --- #

  # Security boundary: a valid credential may only append rows as its own
  # `host_name` to tenant 0:0. VL takes every param from the query (Go
  # `FormValue`: also from a urlencoded/multipart body), then a `VL-*` header
  # if the arg is empty; tenant from `AccountID` + `ProjectID`, then
  # `X-Scope-OrgID` if both are 0. So nothing but the body reaches VL:
  # - URI: literal path + replacement query (`proxy_pass` w/ a variable
  #   never appends client args): `logsPush.query` w/ the auth username.
  # - headers: none from the client (`proxy_pass_request_headers off`, no
  #   recommended `X-Forwarded-*` include). nginx adds Host +
  #   Content-Length; the rest is set literally below.
  # - format: exactly Alloy's Content-Type + Content-Encoding, else 415
  #   (form bodies, Loki JSON, other encodings).
  # Labels, JSON keys, and metadata can't override `host_name` or streams:
  # see ../collector/lib.nix `logsPush`.
  # see: <VictoriaLogs>/app/vlinsert/loki/loki.go `getCommonParams`
  # see: <VictoriaLogs>/app/vlinsert/insertutil/common_params.go
  # see: <VictoriaLogs>/lib/logstorage/tenant_id.go
  # see: <nginx>/src/http/modules/ngx_http_proxy_module.c `create_request`
  # see: <alloy>/internal/component/common/loki/client/shards.go `send`
  #
  # Resources, per push. Only credential holders get past auth, so only
  # they make nginx buffer a body for VL or make VL decode:
  # - wire: `logsMaxBody`. nginx buffers the whole body before proxying;
  #   Alloy's (Content-Length) push stays in memory, a chunked HTTP/1.1
  #   upload can spill to a temp file.
  # - decode: VL reads the snappy header first and refuses a decoded size
  #   (= its allocation) over `-loki.maxRequestSize` (./logs.nix).
  # - no connection cap: nginx's `limit_conn` counts before auth, and a
  #   rejected HTTP/1.1 upload keeps its slot while nginx discards the
  #   body, so unauthenticated clients could starve the collectors.

  # 1 unless "<Content-Type>:<Content-Encoding>" is Alloy's (http map; nginx
  # matches map strings case-insensitively).
  badLogsFormatVar = "$phlip9_o11y_ingest_bad_logs_format";
  logsFormat = {
    contentType = "application/x-protobuf";
    contentEncoding = "snappy";
  };

  # Alloy's largest push, w/ default `batch_size` 1 MiB (line + labels
  # bytes; only a batch's first entry may exceed it) and ../collector/logs.nix
  # dropping lines > 1 MiB: <= 1 MiB + labels, + protobuf framing (~20 B
  # per entry), snappy worst case +17%: ~1.3 MiB. Seen: 1-250 KiB.
  logsMaxBody = "2m";

  # Literal VL URI + replacement query w/ the validated auth username.
  logsUpstream =
    "http://${vlAddr}${logsPush.path}?" + logsPush.query "$remote_user";

  logsLocationConfig = guardConfig + ''

    # Rewrite phase too, before auth (non-POST never gets here:
    # `limit_except` selects its own config).
    if (${badLogsFormatVar}) {
      return 415;
    }

    client_max_body_size ${logsMaxBody};
    # Keep pushes in memory (allocates min(body, this); see above).
    client_body_buffer_size ${logsMaxBody};

    # Fail fast on the loopback backend. Alloy gives up on a push after 10s
    # (`remote_timeout`) and retries it.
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
        Existing HTTPS-only nginx vhost (`forceSSL` or `onlySSL`) hosting
        `/o11y/` (basic auth sends passwords on every req). Collectors set
        `collector.remote.url = "https://<vhost>/o11y"`.
      '';
    };

    htpasswdFile = lib.mkOption {
      type = lib.types.path;
      example = lib.literalExpression (
        "config.sops.secrets.o11y-ingest-htpasswd.path"
      );
      description = ''
        htpasswd file (secret) w/ `<username>:<hash>` per collector host
        (matching `${ingest.usernameRegex}`; username stamps sample `instance`
        and log `host_name`).
        Must be readable by `services.nginx.user` (re-read per req; no reload
        needed). Use sha512-crypt (`$6$` via `openssl passwd -6`; NixOS
        libxcrypt omits `$5$`).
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

    # Allow hostnames or empty (unauthenticated -> 401; nginx rejects empty
    # usernames during auth).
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
      # 404 unknown paths under prefix w/o auth; ^~ beats regex locations.
      "^~ ${ingest.prefix}/".return = "404";

      "= ${ingest.prefix}${ingest.metricsPath}" = {
        # Variables in proxyPass drop client query string and pin instance.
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
              # Variable-free proxy_pass appends client query string; strip it.
              set $args "";
              # Strip tenant header in case multitenancy is ever enabled.
              proxy_set_header X-Scope-OrgID "";
            '';
          };

      "= ${ingest.prefix}${ingest.logsPath}${logsPush.path}" =
        lib.mkIf cfg.logs.enable
          {
            # Variable in proxyPass: client query string dropped (see above).
            proxyPass = logsUpstream;
            # Its include re-adds client-derived X-Forwarded-* headers.
            recommendedProxySettings = false;
            basicAuthFile = htpasswdPath;
            extraConfig = logsLocationConfig;
          };
    };
  };
}
