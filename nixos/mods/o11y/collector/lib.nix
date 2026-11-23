# Shared o11y collector helpers: scrape targets, remote ingest + log push
# URLs, and the one cgroup -> `service_name` naming policy for all Alloy
# pipelines.
{ config }:

rec {
  exporterAddr = exporter: "${exporter.listenAddress}:${toString exporter.port}";

  # Label target w/ `instance=<hostname>` instead of `<addr>:<port>` so
  # Grafana `$instance` filters all jobs on a host (sync w/
  # nixos/sauna/grafana/*.json).
  hostTargets = target: [
    {
      targets = [ target ];
      labels.instance = config.networking.hostName;
    }
  ];

  exporterTargets = exporter: hostTargets (exporterAddr exporter);

  # Remote collector ingest URL layout (../server/ingest.nix). Paths are
  # relative to `prefix` (collector `remote.url` = `https://<vhost>/o11y`).
  ingest = {
    prefix = "/o11y";
    metricsPath = "/metrics/api/v1/write";
    # Alloy `pyroscope.write` appends `pushProcedure` to `profilesPath`.
    profilesPath = "/profiles";
    pushProcedure = "/push.v1.PusherService/Push";
    # Alloy `loki.write` posts to `logsPath` + `logsPush.path`.
    logsPath = "/logs";

    # Interpolated unescaped into VM's `extra_label=instance=<user>` and VL's
    # `extra_fields=host_name=<user>` queries; restrict to URL-safe hostname
    # chars (superset of `networking.hostName`).
    usernameRegex = "^[A-Za-z0-9_-]+$";
  };

  # VictoriaLogs Loki push endpoint + its fixed query. Local collectors push
  # here directly (./logs.nix); the remote ingest location (../server/
  # ingest.nix) proxies to the same path + query w/ the authenticated host.
  logsPush = {
    path = "/insert/loki/api/v1/push";

    # `host`: pinned `host_name`, interpolated unescaped: `ingest.usernameRegex`
    # chars or an nginx var holding them (no `&`, `,`, `=`, `%`, `+`, or
    # whitespace to split the query or the `extra_fields` list). Extra fields
    # override same-named client fields (labels, JSON keys, metadata).
    # Explicit `_stream_fields` turns every other label (`level`) into a
    # plain field. `_msg_field` renames the JSON line's MESSAGE key. `job` is
    # the source's mandatory routing label: drop it.
    # see: <VictoriaLogs>/app/vlinsert/insertutil/common_params.go
    # see: <VictoriaLogs>/lib/logstorage/log_rows.go `GetLogRows`
    query =
      host:
      builtins.concatStringsSep "&" [
        "_stream_fields=host_name,service_name"
        "extra_fields=host_name=${host}"
        "_msg_field=MESSAGE"
        "ignore_fields=job"
      ];
  };

  # Alloy relabel `rule` blocks: cgroup v2 path -> `service_name`. ONE rule
  # set for profiles (./profiling.nix) and logs (./logs.nix), so both signals
  # name a unit the same way:
  # - system unit: `<unit>`, template instances collapse to `<template>@`
  # - user sessions + managers: `user-<name>` (fixed-uid normal users) or
  #   `user-<uid>`
  # - PID 1 (`init.scope`): `systemd`
  # - anything else w/o a value yet: `fallback`
  # `source` is the label holding the path; `prefix` precedes its leading `/`
  # (`0::` in /proc/<pid>/cgroup, "" in journal `_SYSTEMD_CGROUP`).
  serviceNameRules =
    {
      source,
      prefix,
      fallback,
    }:
    let
      lit = builtins.toJSON;
      # Anchored RE2 matching any slice (ex: workload.slice). Captures `<unit>`
      # or `<template>@` to collapse template instances.
      unitRegex = builtins.concatStringsSep "" [
        "${prefix}/"
        "(?:[^/]+\\.slice/)+"
        "([^/@]+@?)[^/]*"
        "\\.service(?:/.*)?"
      ];
      # Path of a user slice + anything below it (sessions, user manager).
      userSliceRegex =
        uid:
        builtins.concatStringsSep "" [
          "${prefix}/user\\.slice/user-${uid}\\.slice"
          "(?:/.*)?"
        ];
      # Fixed-uid normal users, for naming user-<uid>.slice.
      isNamed = user: user.isNormalUser && user.uid != null;
      allUsers = builtins.attrValues config.users.users;
      namedUsers = builtins.filter isNamed allUsers;
      # Matches the cgroup path, not the `user-<uid>` value: a system unit
      # literally named `user-<uid>.service` keeps its own name.
      userRule = user: ''
        rule {
          source_labels = [${lit source}]
          regex         = ${lit (userSliceRegex (toString user.uid))}
          target_label  = "service_name"
          replacement   = ${lit "user-${user.name}"}
        }
      '';
    in
    ''
      // Unit or `<template>@` (collapses instances to bound cardinality).
      // `user@<uid>.service` overridden below.
      rule {
        source_labels = [${lit source}]
        regex         = ${lit unitRegex}
        target_label  = "service_name"
      }

      // User sessions + managers -> user-<uid> (overrides user@ above),
      // then user-<name> for fixed-uid normal users.
      rule {
        source_labels = [${lit source}]
        regex         = ${lit (userSliceRegex "([0-9]+)")}
        target_label  = "service_name"
        replacement   = "user-$1"
      }
      ${builtins.concatStringsSep "" (map userRule namedUsers)}
      // PID 1
      rule {
        source_labels = [${lit source}]
        regex         = `${prefix}/init\.scope`
        target_label  = "service_name"
        replacement   = "systemd"
      }

      // Fallback: no or unknown cgroup.
      rule {
        source_labels = ["service_name"]
        regex         = ""
        target_label  = "service_name"
        replacement   = ${lit fallback}
      }
    '';
}
