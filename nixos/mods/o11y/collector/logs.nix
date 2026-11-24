# o11y collector: host journal shipper (Alloy `loki.source.journal`).
#
#   journald files --> Alloy (shared unit) ---Loki push---> VictoriaLogs
#   (system + user-<uid>)  journal -> relabel  (loopback, or `collector.remote`:
#                          -> drop -> write     HTTPS + basic auth via nginx)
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
# - `host_name`: pinned by the push URL (./lib.nix `logsPush`): this host's
#   name, or for remote push the server pins the auth username
# Streams = {host_name, service_name}. Raw `_SYSTEMD_UNIT` and
# `_SYSTEMD_USER_UNIT` stay plain fields: never labels, since a label and a
# same-named JSON key would both be stored. journald only allows uppercase
# field names, so our lowercase names can't collide w/ journal fields.
#
# Delivery: the journal is the buffer. The source's cursor (positions.yml in
# the state dir, saved every ~10s + on stop; save errors are only logged)
# advances on hand-off to `loki.process`, before queueing or delivery.
# Batching: `batchWait` is an age target the writer checks on a tick
# (batchWait/10): an idle writer sends a batch ~1.0-1.1s (local) or
# ~15-16.5s (remote: <= ~4 pushes/min/host) after its first entry, later if
# busy sending or backing off. The append that would overflow 1 MiB queues
# the batch at once. Transient push errors retry forever (backoff capped at
# 30s); backpressure blocks the reader once the default in-memory queue
# fills. Gaps: on stop the writer sends open batches at once and drains for
# <= 15s (a backlog or a backoff can use it up), then drops what it still
# holds (ex: sink down); a crash loses what was handed off up to the last
# saved cursor (~10s sync, separate from batch age) and replays reads past
# it as duplicates; on (re)start, reading never begins earlier than `maxAge`
# ago.
# Any other 4xx (remote: 401 from a wrong password, 413, 415) drops the batch
# and counts it in `loki_write_dropped_entries_total`: the entries are lost
# centrally but stay in the local journal (no automatic re-send).
#
# Size (journald allows 32 MiB entries, 770 MiB from root + coredump):
# - read (our Alloy patch, caps Go field copies): field values over 256 KiB
#   are truncated (entry still shipped); an entry whose `NAME=value` fields
#   exceed 1 MiB after the cut is dropped. The cursor moves past both.
# - native, NOT capped: libsystemd decompresses a compressed field
#   (journald compresses fields >= 512 B that shrink) whole into a buffer it
#   keeps per open journal file until the file closes; v262 ignores
#   `sd_journal_set_data_threshold` here. Writer-side cap: 32 MiB per entry
#   from ordinary senders, and one journal file (128 MiB w/ sauna's
#   `SystemMaxUse=1G`). Worst realistic case: hostile or buggy local input
#   OOM-restarts the shared unit once; no loop, since a restart resumes past
#   earlier entries and doesn't rebuild their buffers.
# - line: JSON lines over 1 MiB (ex: escape-heavy binary, incl. truncated
#   entries) are dropped before the write queue, so queue, batches, and
#   protobuf + snappy buffers stay bounded.
# Dropped entries stay in the local journal.
#
# Local mode: `After=victorialogs.service` reverses the stop order only when
# both stop jobs are in one transaction (shutdown, a joint `systemctl stop`):
# then Alloy drains first. `switch-to-configuration` queues separate stop
# jobs, so a deploy restarting both may stop VL first and lose Alloy's last
# ~1s batch. No other coupling: the profiler keeps running when VL restarts
# or fails. Remote mode: no ordering, no network-online dependency; Alloy
# starts offline and retries (any IP allowed for DNS, like profiles).
#
# see: ./alloy.nix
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

  # Under VL's per-row limit: VL drops rows whose estimated JSON size
  # (unescaped names + values + ~6 B per field) exceeds 2 MiB, yet answers
  # 204. The JSON-escaped line is never shorter than that estimate.
  # see: <VictoriaLogs>/lib/logstorage/log_rows.go `EstimatedJSONRowLen`
  maxLineSize = "1MiB";
  # Read bounds (see header). Field: ~45x sauna's largest MESSAGE (5.7 KB
  # over 3 days). Entry: the line limit; JSON quoting + escapes only grow
  # it, so the line drop still catches escape-heavy entries.
  # see: nixos/pkgs/grafana-alloy/journal-bound-entries.patch
  maxFieldSize = "256KiB";
  maxEntrySize = "1MiB";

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
  # Remote: no query; the ingest location replaces it (`host_name` = auth
  # username).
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
      // Our patch: truncate longer values
      // (`loki_source_journal_target_truncated_entries_total`), drop larger
      // entries (`..._parsing_errors_total{error="entry_too_large"}`).
      max_field_size = ${alloyLit maxFieldSize}
      max_entry_size = ${alloyLit maxEntrySize}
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
        // Send a batch this long after its first entry, or once full.
        batch_wait = ${alloyLit cfgL.batchWait}
    ${cfgA.remoteAuth}
    ${lib.optionalString (!isLocal) ''
      // A redirect must not replay the batch (+ auth) elsewhere; any 3xx
      // then drops the batch (not retried).
      follow_redirects = false
    ''}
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

    batchWait = lib.mkOption {
      # Positive only: zero sends every ~10ms writer tick.
      type = lib.types.strMatching "^[1-9][0-9]*(ms|s|m)$";
      # Remote: one HTTPS push (TLS, crypt password check) per batch, like
      # the 15s profile pushes. Local: loopback is free; keeps the server's
      # own logs near-real-time for incident debugging and live tail.
      default = if isLocal then "1s" else "15s";
      defaultText = lib.literalExpression ''
        if collector.remote == null then "1s" else "15s"
      '';
      description = ''
        Age target for a log batch in memory (`loki.write` `batch_wait`),
        checked on a batchWait/10 tick: an idle writer pushes a batch
        ~1.0-1.1x this after its first entry; an append that would overflow
        1 MiB queues it at once; a clean stop flushes it. Entries waiting
        here were handed off: a crash loses those the last saved cursor
        (~10s sync) already covers.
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
        # Else `extra_fields=host_name=` is a permanent 400 from VL. Remote
        # mode pins the (nonempty) auth username instead.
        assertion = !isLocal || config.networking.hostName != "";
        message = ''
          phlip9-o11y: collector.logs.enable needs networking.hostName.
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
