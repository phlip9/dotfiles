# o11y collector: host journal shipper (Alloy journal -> OTLP -> VictoriaLogs).
#
#   journald files --> loki.source.journal --> otelcol.receiver.loki
#   (system + user)    (relabel allowlist)       |
#                                                v
#                        otelcol.processor.batch (pre-transform)
#                                                |
#                                                v
#                        otelcol.processor.transform (OTTL: JSON/logfmt)
#                                                |
#                                                v
#                        otelcol.exporter.otlphttp (protobuf + zstd)
#                          -> VictoriaLogs (loopback, or HTTPS + basic auth)
#
# Ships systemd journal entries as OTLP LogRecords to VictoriaLogs.
# - Streams: `{host_name, service_name}`
#   - `host_name`: pinned by VL headers locally or nginx `proxy_pass` remotely.
#   - `service_name`: derived from `_SYSTEMD_CGROUP` via `serviceNameRules`
#     (`kernel` for kernel logs, `journal/unspecified` when no cgroup).
# - Structured parsing (OTTL, `error_mode = "silent"`):
#   - JSON lines (`{...}`): `ParseJSON(body)` resolves duplicate keys (e.g.
#     Pino child loggers) last-key-wins, promotes non-empty `msg`/`message`/
#     `MESSAGE` to `body` (`_msg`), and merges remaining fields with `"insert"`
#     so journald/collector attributes are never overwritten.
#   - Logfmt lines: extracts `level`/`lvl` for canonical level normalization.
#   - `level`: normalizes app levels (Pino 10..60, Go/Python/Rust/logfmt) to
#     syslog+trace (`emerg`..`debug`, `trace`), falling back to journald
#     `PRIORITY` (`0..7`).
# - Allowlisted journald fields (16): keeps unit/PID/exit/coredump metadata
#   while dropping `COREDUMP_ENVIRON` and systemd internals at the collector.
#
# Delivery is best-effort; the local journal is the durable buffer.
# - `loki.source.journal "host"` keeps its component id stable for cursor
#   continuity (`positions.yml`). The cursor advances on hand-off before
#   delivery.
# - `sending_queue` caps memory at 10 MiB (`block_on_overflow = true`, 1
#   consumer) and enforces 1 MiB byte-sized post-transform batches (well under
#   nginx's 2 MiB wire cap and VL's 4 MiB decoded cap).
# - `retry_on_failure` retries transient OTLP errors (429/502/503/504, network)
#   indefinitely with 30s max backoff; 4xx and 500 drop the batch
#   (`otelcol_exporter_send_failed_log_records_total`).
#
# Size limits protect Alloy and VictoriaLogs:
# - Read-side (our Alloy patch): fields > 256 KiB truncate; entries > 1 MiB
#   after truncation drop (`loki_source_journal_target_parsing_errors_total`).
# - Exporter-side: 1 MiB byte-sized batch cap keeps every push below ingest
#   limits.
#
# Ordering: local mode sets `After=victorialogs.service` (no Requires/BindsTo)
# so Alloy drains first on shutdown without coupling the profiler to VL
# restarts. Remote mode has no unit ordering or `network-online` dependency.
#
# see: ./alloy.nix
# see: ./lib.nix
# see: ../server/logs.nix
# see: ../server/ingest.nix
# see: doc/o11y/README.md
{
  config,
  lib,
  ...
}:

let
  cfg = config.services.phlip9-o11y;
  cfgC = cfg.collector;
  cfgL = cfgC.logs;

  inherit (import ./lib.nix { inherit config; })
    ingest
    logsPush
    serviceNameRules
    ;

  cfgRemote = cfgC.remote;
  isLocal = cfgRemote == null;

  writeLabel = if isLocal then "local" else "remote";

  # Read-side caps in our Alloy patch. 256 KiB is ~45x sauna's largest
  # observed MESSAGE (5.7 KB over 3 days).
  #
  # Keep in sync: nixos/sauna/grafana/logs.json "Dropped / truncated"
  # description.
  #
  # see: nixos/pkgs/grafana-alloy/journal-bound-entries.patch
  maxFieldSize = "256KiB";
  maxEntrySize = "1MiB";

  # Map syslog PRIORITY (0-7) to temporary `journal_level`. Avoid Alloy's
  # built-in `__journal_priority_keyword`, which collides with a sender-
  # supplied `PRIORITY_KEYWORD` field.
  levels = [
    "emerg"
    "alert"
    "crit"
    "error"
    "warning"
    "notice"
    "info"
    "debug"
  ];
  levelRule = prio: level: ''
    rule {
      source_labels = ["__journal_priority"]
      regex         = ${alloyLit (toString prio)}
      target_label  = "journal_level"
      replacement   = ${alloyLit level}
    }
  '';

  # Allowlisted journald fields preserved as per-record OTLP attributes.
  # Relabel runs inside `loki.source.journal`, which strips all unmapped `__*`
  # fields (including `COREDUMP_ENVIRON` and noisy systemd internals) before
  # forwarding.
  journalFields = [
    "_SYSTEMD_UNIT"
    "_SYSTEMD_USER_UNIT"
    "UNIT"
    "USER_UNIT"
    "SYSLOG_IDENTIFIER"
    "_PID"
    "_TRANSPORT"
    "_BOOT_ID"
    "PRIORITY"
    "ERRNO"
    "EXIT_CODE"
    "EXIT_STATUS"
    "COREDUMP_EXE"
    "COREDUMP_SIGNAL_NAME"
    "COREDUMP_PID"
    "COREDUMP_UNIT"
  ];
  journalFieldRule = name: ''
    rule {
      source_labels = [${alloyLit ("__journal_" + lib.toLower name)}]
      target_label  = ${alloyLit name}
    }
  '';

  # `otelcol.exporter.otlphttp` appends `/v1/logs` to `endpoint`.
  otlpEndpoint =
    if isLocal then
      "http://${config.services.victorialogs.listenAddress}${logsPush.basePath}"
    else
      "${cfgRemote.url}${ingest.logsPath}${logsPush.basePath}";

  # Normalized app level -> accepted lowercase JSON/logfmt aliases
  # (incl. Pino numeric 10..60). Cases are mutually exclusive.
  appLevelAliases = {
    trace = [
      "trace"
      "10"
    ];
    debug = [
      "debug"
      "20"
    ];
    info = [
      "info"
      "30"
    ];
    notice = [ "notice" ];
    warning = [
      "warn"
      "warning"
      "40"
    ];
    error = [
      "error"
      "err"
      "50"
    ];
    crit = [
      "crit"
      "critical"
      "fatal"
      "panic"
      "dpanic"
      "60"
    ];
    alert = [ "alert" ];
    emerg = [
      "emerg"
      "emergency"
    ];
  };

  levelNormStmt =
    canonical: aliases:
    let
      cond = lib.concatMapStringsSep " or " (
        alias: ''log.cache["lvl"] == ${alloyLit alias}''
      ) aliases;
    in
    ''`set(log.attributes["level"], ${alloyLit canonical}) where ${cond}`,'';

  # Alloy string/number literals follow JSON escaping.
  alloyLit = builtins.toJSON;

  # Remote basic auth: Alloy's `otelcol.auth.basic` initializes server auth too
  # (failing startup w/o an htpasswd block), so pass `/dev/null` alongside the
  # trimmed systemd credential file.
  remoteAuthBlock = lib.optionalString (!isLocal) ''
    otelcol.auth.basic "logs_remote" {
      htpasswd {
        file = "/dev/null"
      }
      client_auth {
        username      = ${alloyLit cfgRemote.username}
        password_file = sys.env("CREDENTIALS_DIRECTORY") + "/o11y-remote-password"
      }
    }
  '';

  alloyConfig = ''
    // Host journal shipping (nixos/mods/o11y/collector/logs.nix).
    // journal (relabel) -> receiver.loki -> batch -> transform -> otlphttp

    // Relabel journal metadata into `service_name`, `journal_level`, and 16
    // allowlisted fields. Unmapped `__journal_*` fields drop at the source.
    loki.relabel "journal" {
      forward_to = []

      // Kernel ring buffer (no cgroup).
      rule {
        source_labels = ["__journal__transport"]
        regex         = "kernel"
        target_label  = "service_name"
        replacement   = "kernel"
      }

    ${serviceNameRules {
      source = "__journal__systemd_cgroup";
      prefix = "";
      # Senders that exited before journald read their cgroup (e.g. `logger`,
      # oneshot stdout), or cgroups outside any unit.
      fallback = "journal/unspecified";
    }}

      // Anchored regex: out-of-range PRIORITY values leave `journal_level` unset.
    ${lib.concatStrings (lib.imap0 levelRule levels)}

      // Allowlisted journald metadata fields (exact original names).
    ${lib.concatStrings (map journalFieldRule journalFields)}
    }

    // Reads local system and per-user journals. Keep the component id ("host")
    // stable: it is the key for the saved cursor.
    loki.source.journal "host" {
      forward_to     = [otelcol.receiver.loki.journal.receiver]
      relabel_rules  = loki.relabel.journal.rules
      // Raw MESSAGE as log line so JSON services are not double-encoded.
      // Entries w/ missing/empty MESSAGE are skipped
      // (`loki_source_journal_target_parsing_errors_total{error="no_message"}`).
      format_as_json = false
      max_age        = ${alloyLit cfgL.maxAge}
      // Patched read bounds: oversized fields truncate
      // (`loki_source_journal_target_truncated_entries_total`), oversized
      // entries drop (`..._parsing_errors_total{error="entry_too_large"}`).
      max_field_size = ${alloyLit maxFieldSize}
      max_entry_size = ${alloyLit maxEntrySize}
    }

    // Converts Loki entries to OTLP LogRecords (labels become per-record
    // attributes under an empty resource; journal timestamp is preserved).
    otelcol.receiver.loki "journal" {
      output {
        logs = [otelcol.processor.batch.logs.input]
      }
    }

    // Short pre-transform batch amortizes per-record OTTL/scheduler overhead
    // without doubling push latency. Exporter `sending_queue.batch` below owns
    // `batchWait` and the 1 MiB byte cap.
    otelcol.processor.batch "logs" {
      timeout             = "200ms"
      send_batch_size     = 1024
      send_batch_max_size = 2048

      output {
        logs = [otelcol.processor.transform.logs.input]
      }
    }

    // Parse JSON messages, extract logfmt levels, normalize `level`, and merge
    // parsed fields with `"insert"` so journald/stream provenance always wins.
    // `error_mode = "silent"` isolates malformed lines without feeding parser
    // warnings back into the journal.
    otelcol.processor.transform "logs" {
      error_mode = "silent"

      log_statements {
        context = "log"
        statements = [
          // 1. Parse JSON lines (Go encoding/json resolves duplicate keys like
          //    Pino child loggers last-key-wins) and promote msg -> body.
          `set(log.cache["p"], ParseJSON(log.body)) where Len(log.body) >= 2 and Substring(log.body, 0, 1) == "{"`,
          `set(log.cache["raw"], String(log.cache["p"]["level"])) where log.cache["p"]["level"] != nil`,
          `set(log.cache["raw"], String(log.cache["p"]["lvl"])) where (log.cache["raw"] == nil or log.cache["raw"] == "") and log.cache["p"]["lvl"] != nil`,
          `set(log.cache["raw"], String(log.cache["p"]["severity"])) where (log.cache["raw"] == nil or log.cache["raw"] == "") and log.cache["p"]["severity"] != nil`,
          `set(log.cache["m"], String(log.cache["p"]["msg"])) where log.cache["p"]["msg"] != nil`,
          `set(log.cache["m"], String(log.cache["p"]["message"])) where (log.cache["m"] == nil or log.cache["m"] == "") and log.cache["p"]["message"] != nil`,
          `set(log.cache["m"], String(log.cache["p"]["MESSAGE"])) where (log.cache["m"] == nil or log.cache["m"] == "") and log.cache["p"]["MESSAGE"] != nil`,
          `set(log.body, log.cache["m"]) where log.cache["m"] != nil and log.cache["m"] != ""`,

          // 2. Non-JSON logfmt lines: extract level only.
          `set(log.cache["kv"], ParseKeyValue(log.body)) where log.cache["p"] == nil and IsString(log.body) and IsMatch(log.body, "(^| )(level|lvl)=")`,
          `set(log.cache["raw"], String(log.cache["kv"]["level"])) where log.cache["kv"]["level"] != nil`,
          `set(log.cache["raw"], String(log.cache["kv"]["lvl"])) where (log.cache["raw"] == nil or log.cache["raw"] == "") and log.cache["kv"]["lvl"] != nil`,

          // 3. Normalize app level -> syslog+trace, fallback to journald PRIORITY.
          `set(log.cache["lvl"], ConvertCase(log.cache["raw"], "lower")) where log.cache["raw"] != nil and log.cache["raw"] != ""`,
          ${lib.concatStringsSep "\n          " (
            lib.mapAttrsToList levelNormStmt appLevelAliases
          )}
          `set(log.attributes["level"], log.attributes["journal_level"]) where log.attributes["level"] == nil and log.attributes["journal_level"] != nil`,
          `delete_key(log.attributes, "journal_level")`,
          `delete_key(log.attributes, "job")`,
          `delete_key(log.attributes, "loki.attribute.labels")`,

          // 4. Merge remaining JSON fields w/ "insert" (journald/service_name/level win).
          `delete_matching_keys(log.cache["p"], "^(msg|message|MESSAGE|level|lvl|severity)$") where log.cache["p"] != nil`,
          `merge_maps(log.attributes, log.cache["p"], "insert") where log.cache["p"] != nil`,
        ]
      }

      output {
        logs = [otelcol.exporter.otlphttp.${writeLabel}.input]
      }
    }

    ${remoteAuthBlock}

    // Byte-sized blocking queue (10 MiB) + post-transform 1 MiB byte-sized
    // batch cap keeps every push below nginx's 2 MiB wire cap and VL's 4 MiB
    // decoded cap while backpressuring the journal reader during outages.
    otelcol.exporter.otlphttp ${alloyLit writeLabel} {
      sending_queue {
        enabled           = true
        sizer             = "bytes"
        queue_size        = 10485760
        block_on_overflow = true
        num_consumers     = 1

        batch {
          flush_timeout = ${alloyLit cfgL.batchWait}
          sizer         = "bytes"
          min_size      = 524288
          max_size      = 1048576
        }
      }

      retry_on_failure {
        enabled          = true
        max_interval     = "30s"
        max_elapsed_time = "0s"
      }

      client {
        endpoint    = ${alloyLit otlpEndpoint}
        compression = "zstd"
        timeout     = "10s"
    ${
      if isLocal then
        ''
          headers = {
            "VL-Stream-Fields"     = ${alloyLit logsPush.streamFields},
            "VL-Extra-Fields"      = ${alloyLit "host_name=${config.networking.hostName}"},
            "VL-Decolorize-Fields" = ${alloyLit logsPush.decolorizeFields},
            "VL-Ignore-Fields"     = ${alloyLit logsPush.ignoreFields},
          }
        ''
      else
        ''
          auth = otelcol.auth.basic.logs_remote.handler
        ''
    }
      }
    }
  '';
in
{
  options.services.phlip9-o11y.collector.logs = {
    enable = lib.mkEnableOption "host journal shipping (Alloy -> VictoriaLogs)";

    maxAge = lib.mkOption {
      # Positive only: Alloy treats 0 as no cutoff.
      type = lib.types.strMatching "^[1-9][0-9]*(s|m|h)$";
      default = "12h";
      example = "24h";
      description = ''
        Maximum age of journal entries read on Alloy startup. Applies when no
        saved cursor exists or the cursor is older than this window; a running
        instance still catches up past it while the journal retains the
        entries.
      '';
    };

    batchWait = lib.mkOption {
      # Positive only: 0 flushes continuously.
      type = lib.types.strMatching "^[1-9][0-9]*(ms|s|m)$";
      # Local loopback pushes are cheap, so default to 1s for near-real-time
      # debugging. Remote pushes incur HTTPS + auth overhead, so batch to 15s
      # (matching profile pushes).
      #
      # Keep in sync: nixos/sauna/grafana/logs.json "Ship lag" description.
      default = if isLocal then "1s" else "15s";
      defaultText = lib.literalExpression ''
        if collector.remote == null then "1s" else "15s"
      '';
      description = ''
        Maximum time Alloy holds a log batch before pushing (batches also flush
        at size limits or on clean stop).
      '';
    };
  };

  config = lib.mkIf (cfgC.enable && cfgL.enable) {
    assertions = [
      {
        assertion = cfg.server.logs.enable || !isLocal;
        message = ''
          phlip9-o11y: collector.logs.enable needs a sink:
          server.logs.enable on the same host, or collector.remote.
        '';
      }
      {
        # Empty `host_name` causes permanent 400s from VictoriaLogs. Remote
        # mode uses the non-empty auth username instead.
        assertion = !isLocal || config.networking.hostName != "";
        message = ''
          phlip9-o11y: collector.logs.enable needs networking.hostName.
        '';
      }
    ];

    services.phlip9-o11y.collector.alloy.pipelines.logs = alloyConfig;

    systemd.services.alloy = {
      # Drain Alloy before VictoriaLogs on shutdown without coupling restarts.
      after = lib.mkIf isLocal [ "victorialogs.service" ];

      # Read access to system and per-user journals. Uses mkForce to merge
      # with ./alloy.nix's `mkForce [ ]` at the same priority.
      serviceConfig.SupplementaryGroups = lib.mkForce [ "systemd-journal" ];
    };
  };
}
