# o11y collector: host journal shipper (Alloy `loki.source.journal`).
#
#   journald files --> Alloy (shared unit) ---Loki push---> VictoriaLogs
#   (system + user-<uid>)  journal -> relabel  (loopback, or `collector.remote`:
#                          -> drop -> write     HTTPS + basic auth via nginx)
#
# Ships systemd journal entries as JSON lines unpacked by VictoriaLogs.
# - Streams: `{host_name, service_name}`
#   - `host_name`: pinned by the push URL (this host locally, auth username
#     remotely).
#   - `service_name`: derived from `_SYSTEMD_CGROUP` via `serviceNameRules`
#     (`kernel` for kernel logs, `journal/unspecified` when no cgroup).
# - Plain fields: `_msg` (`MESSAGE`), `_time` (`__REALTIME_TIMESTAMP`), `level`
#   (syslog `PRIORITY` 0-7 as `emerg`..`debug`, using `error` not `err`), plus
#   all raw journal fields. Repeated journal fields collapse to one value,
#   invalid UTF-8 is replaced, and VictoriaLogs drops empty values.
# - `_SYSTEMD_UNIT` and `_SYSTEMD_USER_UNIT` stay in the JSON body rather than
#   Loki labels so VictoriaLogs does not store them twice. Lowercase field
#   names cannot collide with journald's uppercase-only fields.
#
# Delivery is best-effort; the local journal is the durable buffer.
# - The read cursor (`positions.yml`, saved every ~10s and on stop) advances on
#   hand-off to `loki.process`, before delivery. A crash can drop unpushed
#   entries up to the saved cursor and replay newer ones; a clean stop drains
#   for up to 15s before dropping queued batches; startup never reads older
#   than `maxAge`.
# - Transient push errors (5xx, 429, network) retry forever (30s max backoff)
#   and backpressure the reader once the 10 MiB queue fills. Other 4xx (e.g.
#   401, 413) drop the batch (`loki_write_dropped_entries_total`); entries stay
#   in the local journal.
#
# Size limits protect Alloy and VictoriaLogs (dropped entries remain in the
# local journal and the cursor moves past them):
# - Read-side (our Alloy patch): fields > 256 KiB are truncated; entries
#   exceeding 1 MiB after truncation are dropped.
# - Line-side (`loki.process`): JSON lines > 1 MiB (e.g. escape-heavy data)
#   are dropped before queueing, staying under VL's 2 MiB silent drop limit.
# - Native caveat: libsystemd decompresses compressed fields whole into a
#   per-file buffer (ignoring `sd_journal_set_data_threshold` in v262). Worst
#   case, a huge local entry OOM-restarts Alloy once without looping (restart
#   resumes past it).
#
# Cost in the shared unit (2026-12-02, sauna + phlipdesk): anon memory
# unchanged, RSS +35-50 MB (mapped journal files, reclaimable), +0.005-0.013
# CPU cores.
#
# Ordering: local mode sets `After=victorialogs.service` (no Requires/BindsTo)
# so Alloy drains first on shutdown without coupling the profiler to VL
# restarts. `switch-to-configuration` stops units separately, so a deploy
# restarting both may drop the last ~1s batch. Remote mode has no unit ordering
# or `network-online` dependency; Alloy starts offline and retries.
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
  cfgA = cfgC.alloy;
  cfgL = cfgC.logs;

  inherit (import ./lib.nix { inherit config; })
    ingest
    logsPush
    serviceNameRules
    ;

  cfgRemote = cfgC.remote;
  isLocal = cfgRemote == null;

  writeLabel = if isLocal then "local" else "remote";

  # Below VictoriaLogs's 2 MiB per-row limit (VL silently drops larger rows
  # and still returns 204). A JSON-escaped line is always >= VL's estimate.
  # see: <VictoriaLogs>/lib/logstorage/log_rows.go `EstimatedJSONRowLen`
  maxLineSize = "1MiB";
  # Read-side caps in our Alloy patch. 256 KiB is ~45x sauna's largest
  # observed MESSAGE (5.7 KB over 3 days). Escape-heavy entries that grow
  # past 1 MiB after JSON encoding are still caught by `maxLineSize`.
  #
  # Keep in sync: nixos/sauna/grafana/logs.json "Dropped / truncated"
  # description.
  #
  # see: nixos/pkgs/grafana-alloy/journal-bound-entries.patch
  maxFieldSize = "256KiB";
  maxEntrySize = "1MiB";

  # Map syslog PRIORITY (0-7) to `level`. Avoid Alloy's built-in
  # `__journal_priority_keyword`, which collides with a sender-supplied
  # PRIORITY_KEYWORD field.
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
      target_label  = "level"
      replacement   = ${alloyLit level}
    }
  '';
  # Remote push omits the query string; nginx ingest injects it with the
  # authenticated username as `host_name`.
  writeUrl =
    if isLocal then
      lib.concatStrings [
        "http://${config.services.victorialogs.listenAddress}"
        logsPush.path
        "?"
        (logsPush.query config.networking.hostName)
      ]
    else
      "${cfgRemote.url}${ingest.logsPath}${logsPush.path}";

  # Alloy string/number literals follow JSON escaping.
  alloyLit = builtins.toJSON;

  alloyConfig = ''
    // Host journal shipping (nixos/mods/o11y/collector/logs.nix).
    // journal (read bounds) -> relabel -> loki.process (size) -> loki.write

    // Set Loki labels; all journal fields are shipped in the JSON line.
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

      // Anchored regex: out-of-range PRIORITY values leave `level` unset.
    ${lib.concatStrings (lib.imap0 levelRule levels)}
    }

    // Reads local system and per-user journals. Keep the component id ("host")
    // stable: it is the key for the saved cursor.
    loki.source.journal "host" {
      forward_to     = [loki.process.journal.receiver]
      relabel_rules  = loki.relabel.journal.rules
      // Emit all journal fields (including MESSAGE) as JSON so message-less
      // entries still ship.
      format_as_json = true
      max_age        = ${alloyLit cfgL.maxAge}
      // Patched read bounds: oversized fields truncate
      // (`loki_source_journal_target_truncated_entries_total`), oversized
      // entries drop (`..._parsing_errors_total{error="entry_too_large"}`).
      max_field_size = ${alloyLit maxFieldSize}
      max_entry_size = ${alloyLit maxEntrySize}
    }

    // Drop oversized JSON lines before queueing
    // (`loki_process_dropped_lines_total{reason="too_long"}`).
    loki.process "journal" {
      forward_to = [loki.write.${writeLabel}.receiver]

      stage.drop {
        longer_than         = ${alloyLit maxLineSize}
        drop_counter_reason = "too_long"
      }
    }

    // Uses the default 10 MiB blocking queue (customizing it or enabling WAL
    // requires `--stability.level=experimental`).
    loki.write ${alloyLit writeLabel} {
      endpoint {
        url = ${alloyLit writeUrl}
        // Flush a batch this long after its first entry, or once it hits 1 MiB.
        batch_wait = ${alloyLit cfgL.batchWait}
    ${cfgA.remoteAuth}
    ${lib.optionalString (!isLocal) ''
      // Never follow redirects (would leak basic auth); 3xx drops the batch.
      follow_redirects = false
    ''}
        // Retry transient errors (5xx, 429, network) forever, capped at 30s
        // (default 5m).
        max_backoff_retries = 0
        max_backoff_period  = "30s"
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
      # Positive only: 0 pushes on every ~10ms writer tick.
      type = lib.types.strMatching "^[1-9][0-9]*(ms|s|m)$";
      # Local loopback pushes are cheap, so default to 1s for near-real-time
      # debugging. Remote pushes incur HTTPS + auth overhead, so batch to 15s
      # (matching profile pushes).
      #
      # Keep in sync: nixos/sauna/grafana/logs.json "Ship lag p99"
      # description.
      default = if isLocal then "1s" else "15s";
      defaultText = lib.literalExpression ''
        if collector.remote == null then "1s" else "15s"
      '';
      description = ''
        Maximum time `loki.write` holds a log batch before pushing (batches
        also flush immediately at 1 MiB or on clean stop).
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
