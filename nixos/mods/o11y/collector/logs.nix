# o11y collector: host journal shipper (Alloy `loki.source.journal`).
#
#   journald files --> Alloy (shared unit) ------Loki push------> VictoriaLogs
#   (system + user-<uid>)  journal -> relabel -> drop -> write   (loopback)
#
# Best-effort text storage w/ a read checkpoint. Each journal entry becomes
# one row:
# - its journal fields under their own names (JSON line, VL unpacks it):
#   repeated field names collapse to one value, invalid UTF-8 is replaced,
#   VL skips empty values
# - `_msg` = MESSAGE; `_time` = journal receive time (`__REALTIME_TIMESTAMP`)
# - `level` = PRIORITY 0-7 as emerg..debug (`error`, not `err`), plain
#   field; sender-supplied like any field; absent for other values
# - `service_name`: same rules as profiles (./lib.nix `serviceNameRules`)
#   on `_SYSTEMD_CGROUP`; kernel messages -> `kernel`; no cgroup ->
#   `journal/unspecified` (short-lived senders journald couldn't resolve)
# - `host_name`: pinned by the push URL (./lib.nix `logsPush`)
# Streams = {host_name, service_name}. Raw `_SYSTEMD_UNIT` and
# `_SYSTEMD_USER_UNIT` stay plain fields: never labels, since a label and a
# same-named JSON key would both be stored. journald only allows uppercase
# field names, so our lowercase names can't collide w/ journal fields.
#
# Delivery: the journal is the buffer. The source's cursor (positions.yml in
# the state dir, saved every ~10s + on stop; save errors are only logged)
# advances on hand-off to `loki.process`, before queueing or delivery.
# Transient push errors retry forever (backoff capped at 30s); backpressure
# blocks the reader once the default in-memory queue fills. Gaps: on stop
# the writer drains for <= 15s, then drops what it still holds (ex: sink
# down); a crash loses what was handed off and replays <= ~10s of reads as
# duplicates; on (re)start, reading never begins earlier than `maxAge` ago.
#
# Size: lines over 1 MiB are dropped before the write queue (see
# `loki.process` below), so queue, batches, and protobuf + snappy buffers
# stay bounded. NOT bounded: the read path (libsystemd decompression, Go
# copy, JSON encode) holds one whole entry transiently. journald caps
# entries at 32 MiB for ordinary senders; root and coredump senders can
# write up to 770 MiB.
#
# Local mode only for now. `After=victorialogs.service` reverses the stop
# order only when both stop jobs are in one transaction (shutdown, a joint
# `systemctl stop`): then Alloy drains first. `switch-to-configuration`
# queues separate stop jobs, so a deploy restarting both may stop VL first
# and lose Alloy's last ~1s batch. No other coupling: the profiler keeps
# running when VL restarts or fails.
#
# see: ./alloy.nix
# see: ../server/logs.nix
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

  inherit (import ./lib.nix { inherit config; }) logsPush serviceNameRules;

  isLocal = cfgC.remote == null;

  # TODO(o11y-logs): remote push (`collector.remote`) via the ingest vhost.
  writeLabel = "local";

  # Under VL's per-row limit: VL drops rows whose estimated JSON size
  # (unescaped names + values + ~6 B per field) exceeds 2 MiB, yet answers
  # 204. The JSON-escaped line is never shorter than that estimate.
  # see: <VictoriaLogs>/lib/logstorage/log_rows.go `EstimatedJSONRowLen`
  maxLineSize = "1MiB";

  # PRIORITY value (syslog 0-7) -> `level`. Not Alloy's
  # `__journal_priority_keyword`: a sender's PRIORITY_KEYWORD field lands
  # in the same label.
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
  writeUrl = lib.concatStrings [
    "http://${config.services.victorialogs.listenAddress}"
    logsPush.path
    "?"
    (logsPush.query config.networking.hostName)
  ];

  # Alloy string/number literals follow JSON escaping.
  alloyLit = builtins.toJSON;

  alloyConfig = ''
    // Host journal shipping (nixos/mods/o11y/collector/logs.nix).
    // journal -> relabel -> loki.process (size) -> loki.write

    // Loki labels per entry; all journal fields ride in the JSON line.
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
      # Sender exited before journald read its cgroup (ex: `logger`,
      # oneshot stdout), or a cgroup outside any unit.
      fallback = "journal/unspecified";
    }}

      // Anchored: any other PRIORITY value -> no `level`.
    ${lib.concatStrings (lib.imap0 levelRule levels)}
    }

    // System + per-user journal files (default: no path, local only).
    // The component id is the cursor key: keep it stable.
    loki.source.journal "host" {
      forward_to     = [loki.process.journal.receiver]
      relabel_rules  = loki.relabel.journal.rules
      // Line = JSON object of all journal fields (incl. MESSAGE), so
      // entries w/o MESSAGE ship too.
      format_as_json = true
      max_age        = ${alloyLit cfgL.maxAge}
    }

    // Drop + count (`loki_process_dropped_lines_total{reason="too_long"}`)
    // oversized lines; they stay in the local journal and the cursor moves
    // past them. Doesn't change kept entries.
    loki.process "journal" {
      forward_to = [loki.write.${writeLabel}.receiver]

      stage.drop {
        longer_than         = ${alloyLit maxLineSize}
        drop_counter_reason = "too_long"
      }
    }

    // Default queue (10 MiB, blocks when full); changing it or enabling the
    // WAL needs `--stability.level=experimental`.
    loki.write ${alloyLit writeLabel} {
      endpoint {
        url = ${alloyLit writeUrl}
        // Retry 5xx, 429, and transport errors forever (other 4xx drop the
        // batch). Default caps backoff at 5m; 30s recovers faster.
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
      # Positive only: Alloy treats a zero duration as "no cutoff".
      type = lib.types.strMatching "^[1-9][0-9]*(s|m|h)$";
      default = "12h";
      example = "24h";
      description = ''
        Oldest journal entry read when Alloy (re)starts: w/o a saved cursor,
        or if the entry after the saved cursor is older, reading starts at
        now minus this. A running Alloy catches up past it while the journal
        holds the entries.
      '';
    };
  };

  config = lib.mkIf (cfgC.enable && cfgL.enable) {
    assertions = [
      {
        assertion = cfg.server.logs.enable || !isLocal;
        message = ''
          phlip9-o11y: collector.logs.enable needs a sink:
          server.logs.enable on the same host.
        '';
      }
      {
        # Else `extra_fields=host_name=` is a permanent 400 from VL.
        assertion = config.networking.hostName != "";
        message = ''
          phlip9-o11y: collector.logs.enable needs networking.hostName.
        '';
      }
      {
        # TODO(o11y-logs): remote log push via `server.ingest`.
        assertion = isLocal;
        message = ''
          phlip9-o11y: collector.logs.enable doesn't support
          collector.remote yet.
        '';
      }
    ];

    services.phlip9-o11y.collector.alloy.pipelines.logs = alloyConfig;

    systemd.services.alloy = {
      # Ordering only (see header): no Requires/BindsTo.
      after = lib.mkIf isLocal [ "victorialogs.service" ];

      # Group read access to system + user-<uid> journal files. Merges w/
      # ./alloy.nix's `mkForce [ ]` (same priority).
      serviceConfig.SupplementaryGroups = lib.mkForce [ "systemd-journal" ];
    };
  };
}
