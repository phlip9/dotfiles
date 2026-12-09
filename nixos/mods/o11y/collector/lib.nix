# Shared o11y collector helpers: scrape targets, ingest/push URLs, and the
# cgroup-to-service_name relabeling rules used by all Alloy pipelines.
{ config }:

rec {
  exporterAddr = exporter: "${exporter.listenAddress}:${toString exporter.port}";

  # Label targets with `instance=<hostname>` instead of `<addr>:<port>` so
  # Grafana `$instance` filters all jobs on a host.
  # see: nixos/sauna/grafana/*.json
  hostTargets = target: [
    {
      targets = [ target ];
      labels.instance = config.networking.hostName;
    }
  ];

  exporterTargets = exporter: hostTargets (exporterAddr exporter);

  # Remote collector ingest URL layout. Paths are relative to `prefix`
  # (collector `remote.url` = `https://<vhost>/o11y`).
  # see: ../server/ingest.nix
  ingest = {
    prefix = "/o11y";
    metricsPath = "/metrics/api/v1/write";
    # Alloy `pyroscope.write` appends `pushProcedure` to `profilesPath`.
    profilesPath = "/profiles";
    pushProcedure = "/push.v1.PusherService/Push";
    # Alloy `otelcol.exporter.otlphttp` appends `/v1/logs` to `logsPush.basePath`.
    logsPath = "/logs";

    # Interpolated unescaped into VM (`extra_label=instance=<user>`) and VL
    # (`extra_fields=host_name=<user>`) query strings; restrict to URL-safe
    # hostname chars (superset of `networking.hostName`).
    usernameRegex = "^[A-Za-z0-9_-]+$";
  };

  # VictoriaLogs OTLP logs ingest endpoint and fixed params. Local collectors
  # pass the fields via `VL-*` headers on loopback; remote ingest passes them
  # via the nginx `proxy_pass` query string with the authenticated username.
  # see: ./logs.nix
  # see: ../server/ingest.nix
  logsPush = rec {
    basePath = "/insert/opentelemetry";
    path = "${basePath}/v1/logs";

    # Shared stream, decolorize, and ignore policy.
    # - `_stream_fields`: keep stream cardinality bounded to host + unit.
    # - `decolorize_fields`: strip ANSI escapes from `_msg` at ingest.
    # - `ignore_fields`: drop OTLP boilerplate (`severity_*`, empty `scope.*`)
    #   and `COREDUMP_ENVIRON` as defense in depth (collector allowlist already
    #   drops it before export).
    # see: <VictoriaLogs>/app/vlinsert/opentelemetry/opentelemetry.go
    # see: <VictoriaLogs>/app/vlinsert/insertutil/common_params.go
    streamFields = "host_name,service_name";
    decolorizeFields = "_msg";
    ignoreFields = "COREDUMP_ENVIRON,severity_number,severity_text,scope.name,scope.version";

    # `host` is interpolated unescaped into `extra_fields`, so callers must
    # pass a value matching `ingest.usernameRegex` (or an nginx var validated
    # against it).
    query =
      host:
      builtins.concatStringsSep "&" [
        "_stream_fields=${streamFields}"
        # Server-pinned host_name; overrides any client-supplied value.
        "extra_fields=host_name=${host}"
        "decolorize_fields=${decolorizeFields}"
        "ignore_fields=${ignoreFields}"
      ];
  };

  # Alloy relabel rules mapping a cgroup v2 path to `service_name`. Shared by
  # profiling and logs so both signals name units identically:
  # - system units -> `<unit>` (template instances collapse to `<template>@`)
  # - user units (`user@<uid>.service`) -> `user/<unit>`, normalizing XDG
  #   `app[-<launcher>]-<id>[@<rand>.service|-<rand>.scope]`,
  #   `dbus-:<bus>-<id>@<n>.service`, and `tmux-spawn-*.scope` (`user/tmux`)
  # - user manager (`user@<uid>.service/init.scope`) -> `user/systemd`
  # - other user cgroups (`session-*.scope`, unknown scopes) -> `user/session`
  # - PID 1 (`init.scope`) -> `systemd`
  # - unmatched -> `fallback` (only when `service_name` is still empty)
  #
  # `source` is the input label; `prefix` precedes the leading `/` ("0::" for
  # /proc/<pid>/cgroup, "" for journal `_SYSTEMD_CGROUP`).
  # see: ./profiling.nix
  # see: ./logs.nix
  serviceNameRules =
    {
      source,
      prefix,
      fallback,
    }:
    let
      lit = builtins.toJSON;
      # Anchored RE2 matching any slice (e.g. workload.slice); captures
      # `<unit>` or `<template>@` to collapse template instances.
      unitRegex = builtins.concatStringsSep "" [
        "${prefix}/"
        "(?:[^/]+\\.slice/)+"
        "([^/@]+@?)[^/]*"
        "\\.service(?:/.*)?"
      ];
      # Anything under a user slice (`session-*.scope`, `user@<uid>.service`).
      userSliceRegex = "${prefix}/user\\.slice/user-[0-9]+\\.slice(?:/.*)?";
      userManager = "${prefix}/user\\.slice/user-[0-9]+\\.slice/user@[0-9]+\\.service";
      userUnitBase = "${userManager}/(?:[^/]+\\.slice/)*";
      userServiceRegex = "${userUnitBase}([^/@]+@?)[^/]*\\.service(?:/.*)?";
      # Explicit allowlist for known transient user scopes; unknown scopes stay
      # in `user/session` to keep stream and series cardinality bounded.
      userTmuxScopeRegex = "${userUnitBase}tmux-spawn-[^/]+\\.scope(?:/.*)?";
      # Systemd Desktop Environments spec (`app[-<launcher>]-<id>-<rand>.scope`;
      # `<id>` escapes `-` as `\x2d`, `<rand>` is PID, hex, or UUID).
      uuidRegex = "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}";
      userAppScopeRegex = builtins.concatStringsSep "" [
        userUnitBase
        "app-(?:[^/@-]+-)?([^/@-]+)-(?:${uuidRegex}|[^/@-]+)"
        "\\.scope(?:/.*)?"
      ];
    in
    ''
      // System units (template instances collapse to <template>@ to bound
      // cardinality). user@<uid>.service is overridden below.
      rule {
        source_labels = [${lit source}]
        regex         = ${lit unitRegex}
        target_label  = "service_name"
      }

      // User slice fallback (sessions and unknown transient scopes). Matches
      // the cgroup path so a system `user-<uid>.service` keeps its name.
      rule {
        source_labels = [${lit source}]
        regex         = ${lit userSliceRegex}
        target_label  = "service_name"
        replacement   = "user/session"
      }

      // User systemd manager (`user@<uid>.service/init.scope`).
      rule {
        source_labels = [${lit source}]
        regex         = ${lit "${userManager}/init\\.scope(?:/.*)?"}
        target_label  = "service_name"
        replacement   = "user/systemd"
      }

      // User services -> user/<unit> (templates collapse to user/<template>@).
      rule {
        source_labels = [${lit source}]
        regex         = ${lit userServiceRegex}
        target_label  = "service_name"
        replacement   = "user/$1"
      }

      // Known transient user scopes (allowlist keeps cardinality bounded).
      rule {
        source_labels = [${lit source}]
        regex         = ${lit userTmuxScopeRegex}
        target_label  = "service_name"
        replacement   = "user/tmux"
      }
      rule {
        source_labels = [${lit source}]
        regex         = ${lit userAppScopeRegex}
        target_label  = "service_name"
        replacement   = "user/$1"
      }

      // Normalize XDG app and D-Bus activated user service templates (strips
      // ephemeral bus IDs like `:1.2`, optional launcher prefix, and `@`).
      rule {
        source_labels = ["service_name"]
        regex         = ${lit "user/dbus-:[0-9]+\\.[0-9]+-([^/@]+)@"}
        target_label  = "service_name"
        replacement   = "user/$1"
      }
      rule {
        source_labels = ["service_name"]
        regex         = ${lit "user/app-(?:[^/@-]+-)?([^/@-]+)@"}
        target_label  = "service_name"
        replacement   = "user/$1"
      }

      // PID 1
      rule {
        source_labels = [${lit source}]
        regex         = `${prefix}/init\.scope`
        target_label  = "service_name"
        replacement   = "systemd"
      }

      // Fallback for missing or unmatched cgroups.
      rule {
        source_labels = ["service_name"]
        regex         = ""
        target_label  = "service_name"
        replacement   = ${lit fallback}
      }
    '';
}
