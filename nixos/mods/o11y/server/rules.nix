# Alert rules and Alertmanager inhibitions for sauna's hosts and services.
# Pure data imported by ./alerting.nix for vmalert and Alertmanager.
#
# Severities:
# - `page`: wake me up (@mention by day); host full, wedged, or losing data.
# - `warn`: investigate today.
# - `info`: context for a later page or morning check.
#
# Design: `down` windows and `for` durations ride out deploy restarts (1m
# scrape interval), `summary` states the problem, and `description` points to
# where to look.
# Thresholds were back-tested against 90d of sauna data.
#
# Host scoping: only hosts in `server.alerting.instances` fire host alerts.
# Collector-scraped series (exporters, Alloy, `up`) carry the `inst` matcher
# and aggregate `by (instance)`. Server-only metrics (vmalert, Alertmanager,
# Grafana, VictoriaLogs) and blackbox probes (`instance=<url>`) are unscoped.
#
# see: ./alerting.nix
# see: ./tests/rules.yml
# see: nixos/sauna/grafana/overview.json (mirrors severities and noted rules)
{
  config,
  lib,
}:

let
  cfg = config.services.phlip9-o11y.server;
  cfgExporters = config.services.prometheus.exporters;
  cfgRbitcoin = config.services.rbitcoin;

  # Alerted hostnames (`server.alerting.instances` restricts them to
  # `[A-Za-z0-9_-]+`, so no regex escaping is needed).
  alertedInstances = cfg.alerting.instances;
  instRegex = lib.concatStringsSep "|" alertedInstances;
  # Matcher for alerted hosts' series (PromQL selectors and Alertmanager).
  inst = ''instance=~"${instRegex}"'';
  # Alertmanager matcher for non-host alerts (aggregates without `instance`, or
  # probe URLs).
  notInst = ''instance!~"${instRegex}"'';

  # Units that must stay active. `github-agent-authd.service` is
  # socket-activated and idles inactive, so watch its socket. Missing units
  # emit no series and never fire.
  #
  # Keep in sync: nixos/sauna/grafana/overview.json "Services" + "Status
  # timeline" (unit checks of the service tiles).
  watchedUnits = [
    "github-agent-authd.socket"
    "github-webhook.service"
    "grafana.service"
    "nginx.service"
    "niks3.service"
    "nixbot.service"
    "paseo.service"
    "postgresql.service"
    "sshd.service"
    "systemd-oomd.service"
    "victorialogs.service"
    "victoriametrics.service"
  ];

  # True when every scrape in the last 150s (2-3 scrapes) returned 0, so a
  # single failed scrape during a deploy restart won't put an alert into
  # pending. Rules using this shorten their `for` by 2m to keep the same total
  # time to fire.
  down = selector: "max_over_time(${selector}[150s]) == 0";

  # Build an `alertname=~"a|b|c"` matcher.
  alertnameIn = names: ''alertname=~"${lib.concatStringsSep "|" names}"'';

  # Always-firing heartbeat routed only to healthchecks.io, which alerts off-box
  # if pings stop.
  # see: nixos/sauna/grafana/overview.json (alert heartbeat, hidden by name)
  watchdogGroup = {
    name = "watchdog";
    rules = [
      {
        alert = "Watchdog";
        expr = "vector(1)";
        labels.severity = "none";
        annotations = {
          summary = "Alerting pipeline heartbeat, always firing";
          description = "Pings healthchecks.io check sauna-watchdog.";
        };
      }
    ];
  };

  # Scrape targets.
  targetsGroup = {
    name = "targets";
    rules = [
      # rbitcoin restarts slowly and has its own rule. Blackbox `up` is labeled
      # with the probe URL rather than a host, so it is unscoped.
      # see: nixos/sauna/grafana/overview.json ("Failed scrapes", 5m)
      {
        alert = "TargetDown";
        expr = lib.concatStringsSep " " [
          (down ''up{job!~"rbitcoin|blackbox", ${inst}}'')
          "or"
          (down ''up{job="blackbox"}'')
        ];
        for = "3m";
        labels.severity = "warn";
        annotations = {
          summary = "{{ $labels.job }} scrape failing";
          description = "Service down or wedged? journalctl -u <its unit>";
        };
      }
      # A dead host or vmagent stops emitting series without writing `up == 0`
      # or stale markers, so TargetDown cannot catch it. Fires after 3m without
      # a node-exporter `up` sample plus 2m `for`, riding out deploys and boot.
      {
        alert = "HostNotReporting";
        expr = lib.concatMapStringsSep " or " (
          host: ''absent_over_time(up{job="node-exporter", instance="${host}"}[3m])''
        ) alertedInstances;
        for = "2m";
        labels.severity = "page";
        annotations = {
          summary = "{{ $labels.instance }} stopped reporting metrics";
          description = lib.concatStringsSep " " [
            "Host down, or vmagent / node-exporter dead?"
            "systemctl status vmagent prometheus-node-exporter"
          ];
        };
      }
    ];
  };

  # CPU, memory, clock.
  hostGroup = {
    name = "host";
    rules = [
      # Fires for 15m when nixos-exporter's boot count exceeds its last value
      # from >= 15m ago (1d lookback spans reboot gaps). Clock-independent
      # (unlike `node_boot_time_seconds`) and ignores brand-new series (unlike
      # `delta`/`increase`). Inhibits restart noise for 15m (`inhibitRules`).
      {
        alert = "HostRebooted";
        expr = lib.concatStringsSep " " [
          "nixos_boots_total{${inst}}"
          "> last_over_time(nixos_boots_total{${inst}}[1d] offset 15m)"
        ];
        labels.severity = "info";
        annotations = {
          summary = "{{ $labels.instance }} rebooted (boot {{ $value }})";
          description = "Expected after a deploy w/ a new kernel; else why?";
        };
      }
      # Short `for`: on 2026-10-29 available memory dropped 85% -> 2% in 6m
      # before the host froze.
      {
        alert = "MemLow";
        expr = lib.concatStringsSep " " [
          "node_memory_MemAvailable_bytes{${inst}}"
          "/ node_memory_MemTotal_bytes{${inst}} < 0.10"
        ];
        for = "1m";
        labels.severity = "page";
        annotations = {
          summary = "Memory available {{ $value | humanizePercentage }}";
          description = "Find the hog: systemd-cgtop -m";
        };
      }
      # Kernel OOM killer only (excludes systemd-oomd).
      {
        alert = "OOMKill";
        expr = "increase(node_vmstat_oom_kill{${inst}}[15m]) > 0";
        labels.severity = "warn";
        annotations = {
          summary = "Kernel OOM killer ran";
          description = "journalctl -k -g 'Out of memory'";
        };
      }
      # CI routinely saturates CPU; only sustained overload matters.
      # Divides each host's load5 by its own CPU thread count.
      {
        alert = "LoadHigh";
        expr = lib.concatStringsSep " " [
          "node_load5{${inst}}"
          "/ on (instance) group_left ()"
          ''count by (instance) (node_cpu_seconds_total{mode="idle", ${inst}})''
          "> 2"
        ];
        for = "30m";
        labels.severity = "info";
        annotations = {
          summary = "load5 at {{ $value | humanize }}x the CPU threads";
          description = "Runaway CI build or agent? systemd-cgtop";
        };
      }
      # see: nixos/sauna/grafana/overview.json ("Host health" clock tile)
      {
        alert = "ClockBad";
        expr = lib.concatStringsSep " " [
          "abs(node_timex_offset_seconds{${inst}}) > 0.1"
          "or node_timex_sync_status{${inst}} == 0"
        ];
        for = "15m";
        labels.severity = "warn";
        annotations = {
          summary = "Clock unsynced or off by >100ms";
          description = "timedatectl timesync-status";
        };
      }
    ];
  };

  # `/` is ext4 on md127 (RAID0 over 2 NVMe), and holds the nix store,
  # VictoriaMetrics, and postgres. `/boot` is the ESP.
  storageGroup = {
    name = "storage";
    rules = [
      {
        alert = "RootDiskFull";
        expr = lib.concatStringsSep " " [
          ''node_filesystem_avail_bytes{mountpoint="/", ${inst}}''
          ''/ node_filesystem_size_bytes{mountpoint="/", ${inst}} < 0.05''
        ];
        for = "5m";
        labels.severity = "page";
        annotations = {
          summary = "/ has {{ $value | humanizePercentage }} free";
          description = "nix-collect-garbage; prune agent worktrees.";
        };
      }
      {
        alert = "RootDiskLow";
        expr = lib.concatStringsSep " " [
          ''node_filesystem_avail_bytes{mountpoint="/", ${inst}}''
          ''/ node_filesystem_size_bytes{mountpoint="/", ${inst}} < 0.15''
        ];
        for = "15m";
        labels.severity = "warn";
        annotations = {
          summary = "/ has {{ $value | humanizePercentage }} free";
          description = "nix-collect-garbage; prune agent worktrees.";
        };
      }
      # 6h trend smooths out CI build churn.
      {
        alert = "RootDiskFill24h";
        expr = lib.concatStrings [
          "predict_linear(node_filesystem_avail_bytes"
          ''{mountpoint="/", ${inst}}[6h], 24*3600) < 0''
        ];
        for = "30m";
        labels.severity = "warn";
        annotations = {
          summary = "/ fills up within 24h at the 6h trend";
          description = "Who's writing? du -xsh /var/lib/*";
        };
      }
      # A full ESP breaks `nixos-rebuild switch`.
      {
        alert = "BootLow";
        expr = lib.concatStringsSep " " [
          ''node_filesystem_avail_bytes{mountpoint="/boot", ${inst}}''
          "< 200e6"
        ];
        for = "10m";
        labels.severity = "warn";
        annotations = {
          summary = "/boot has {{ $value | humanize1024 }}B free";
          description = "Delete old generations, then switch again.";
        };
      }
      {
        alert = "InodesLow";
        expr = lib.concatStringsSep " " [
          ''node_filesystem_files_free{mountpoint="/", ${inst}}''
          ''/ node_filesystem_files{mountpoint="/", ${inst}} < 0.10''
        ];
        for = "15m";
        labels.severity = "warn";
        annotations = {
          summary = "/ has {{ $value | humanizePercentage }} inodes free";
          description = "Many small files: nix store, CI checkouts.";
        };
      }
      # ext4 remounts read-only on errors.
      {
        alert = "FsBroken";
        expr = lib.concatStringsSep " " [
          ''node_filesystem_readonly{mountpoint=~"/|/boot", ${inst}} == 1''
          ''or node_filesystem_device_error{mountpoint=~"/|/boot", ${inst}}''
          "== 1"
        ];
        for = "1m";
        labels.severity = "page";
        annotations = {
          summary = "{{ $labels.mountpoint }} read-only or erroring";
          description = "journalctl -k -g 'EXT4-fs error|I/O error'";
        };
      }
      # RAID0 loses the array on one failed disk, so this fires late.
      # see: nixos/sauna/grafana/overview.json ("Host health" RAID tile)
      {
        alert = "MdFailed";
        expr = lib.concatStringsSep " " [
          ''node_md_disks{state="failed", ${inst}} > 0''
          ''or node_md_state{state="inactive", ${inst}} == 1''
        ];
        for = "2m";
        labels.severity = "page";
        annotations = {
          summary = "{{ $labels.device }} has a failed or inactive member";
          description = "cat /proc/mdstat. Ask Hetzner for a disk swap.";
        };
      }
    ];
  };

  # Unit + timer state from node-exporter's systemd collector.
  systemdGroup = {
    name = "systemd";
    rules = [
      # Failed oneshots (nix-gc, acme-order-renew-*, niks3-gc) stay failed
      # until their next success.
      {
        alert = "UnitFailed";
        expr = ''node_systemd_unit_state{state="failed", ${inst}} == 1'';
        for = "2m";
        labels.severity = "warn";
        annotations = {
          summary = "{{ $labels.name }} failed";
          description = "systemctl status {{ $labels.name }}";
        };
      }
      {
        alert = "UnitNotActive";
        expr = down (
          lib.concatStrings [
            ''node_systemd_unit_state{state="active", ${inst}, name=~"''
            (lib.concatStringsSep "|" watchedUnits)
            ''"}''
          ]
        );
        for = "3m";
        labels.severity = "warn";
        annotations = {
          summary = "{{ $labels.name }} not active";
          description = "systemctl status {{ $labels.name }}";
        };
      }
      # Skip never-run timers (value 0). Derive thresholds for watched timers
      # from `systemd.timers.<name>.timerConfig.OnCalendar` so schedule edits
      # stay in sync automatically. ACME timers have a 24h randomized delay
      # and start renewing 30d before expiry.
      {
        alert = "TimerStale";
        expr =
          let
            last = "node_systemd_timer_last_trigger_seconds";
            age = timers: ''time() - (${last}{name=~"${timers}", ${inst}} > 0)'';
            watchedTimers = [
              "niks3-gc"
              "nix-gc"
              "nix-optimise"
              "fstrim"
            ];
            calendarThresholds = {
              hourly = "2*3600";
              daily = "36*3600";
              weekly = "8*86400";
              monthly = "33*86400";
            };
            timerThreshold =
              name:
              let
                timer = config.systemd.timers.${name};
                cals = lib.filter (cal: cal != "") (
                  lib.toList (timer.timerConfig.OnCalendar or [ ])
                );
                cal =
                  if builtins.length cals == 1 then
                    builtins.head cals
                  else
                    throw "TimerStale: expected 1 OnCalendar for ${name}.timer, got ${builtins.toJSON cals}";
              in
              calendarThresholds.${cal}
                or (throw "TimerStale: unsupported OnCalendar '${cal}' for ${name}.timer");
            enabledTimers = builtins.filter (
              name: config.systemd.timers.${name}.enable or false
            ) watchedTimers;
            timersByThreshold = lib.groupBy timerThreshold enabledTimers;
            derivedClauses = lib.mapAttrsToList (
              threshold: names:
              let
                regex = lib.concatStringsSep "|" (map (name: "${name}.timer") names);
              in
              "(${age regex} > ${threshold})"
            ) timersByThreshold;
          in
          lib.concatStringsSep " or " (
            derivedClauses ++ [ "(${age "acme-renew-.*.timer"} > 4*86400)" ]
          );
        labels.severity = "warn";
        annotations = {
          summary = lib.concatStrings [
            "{{ $labels.name }} last ran"
            " {{ $value | humanizeDuration }} ago"
          ];
          description = "systemctl list-timers; journalctl -u <its service>";
        };
      }
    ];
  };

  # vmalert and Alertmanager self-health. Catches partial failures;
  # healthchecks.io covers a dead pipeline.
  alertingGroup = {
    name = "alerting";
    rules = [
      {
        alert = "VmalertConfigReloadFailed";
        expr = "vmalert_config_last_reload_successful != 1";
        labels.severity = "warn";
        annotations = {
          summary = "vmalert rejected its new rules, still runs the old ones";
          description = "journalctl -u vmalert";
        };
      }
      {
        alert = "VmalertRuleErrors";
        expr = lib.concatStringsSep " " [
          "sum by (group)"
          "(increase(vmalert_alerting_rules_errors_total[5m])) > 0"
        ];
        for = "5m";
        labels.severity = "warn";
        annotations = {
          summary = "Rules in group {{ $labels.group }} fail to evaluate";
          description = "Bad query or VictoriaMetrics trouble. vmalert UI.";
        };
      }
      {
        alert = "VmalertNotifyErrors";
        expr = "increase(vmalert_alerts_send_errors_total[5m]) > 0";
        for = "15m";
        labels.severity = "warn";
        annotations = {
          summary = "vmalert can't send alerts to Alertmanager";
          description = "journalctl -u vmalert -u alertmanager";
        };
      }
      {
        alert = "AlertmanagerConfigReloadFailed";
        expr = "alertmanager_config_last_reload_successful != 1";
        labels.severity = "warn";
        annotations = {
          summary = "Alertmanager rejected its config, still runs the old one";
          description = "journalctl -u alertmanager";
        };
      }
      # If Discord delivery fails, this alert cannot reach Discord either; check
      # Grafana (healthchecks.io only notices if Watchdog pings fail too).
      {
        alert = "AlertmanagerNotifyFailed";
        expr = lib.concatStringsSep " " [
          "sum by (integration)"
          "(increase(alertmanager_notifications_failed_total[15m])) > 0"
        ];
        labels.severity = "warn";
        annotations = {
          summary = "Alertmanager {{ $labels.integration }} deliveries fail";
          description = "Rotated webhook/ping URL? journalctl -u alertmanager";
        };
      }
    ];
  };

  # Grafana Git Sync: dashboards <-> phlip9/dotfiles.
  grafanaGroup = {
    name = "grafana";
    rules = [
      # Health checks run ~10/h.
      # see: nixos/sauna/grafana/overview.json ("Services" grafana tile)
      {
        alert = "GrafanaSyncUnhealthy";
        expr = lib.concatStrings [
          "sum(increase(grafana_provisioning_health_checked_total"
          ''{resource="repository", outcome!="success"}[15m])) >= 2''
        ];
        labels.severity = "warn";
        annotations = {
          summary = "Grafana Git Sync repository unhealthy";
          description = lib.concatStringsSep " " [
            "GitHub PAT `grafana-git-sync-token` expired? See"
            "doc/o11y/RUNBOOKS.md \"Git Sync setup\"."
          ];
        };
      }
      # Fires when no Repository resource exists, or when health checks stop.
      # Grafana creates the counter on its first check, so treat a missing
      # counter as 0 when Grafana is up and has a Repository.
      #
      # Ignore Grafana's first 5m of uptime so restarts don't trigger a
      # pending alert. `grafana_stat_totals_repositories` reports 0 until the
      # stats collector's first run (30-120s after startup).
      {
        alert = "GrafanaSyncStalled";
        expr = lib.concatStrings [
          "(((sum(increase(grafana_provisioning_health_checked_total"
          ''{resource="repository"}[2h])) or vector(0)) < 1''
          " and on() grafana_stat_totals_repositories >= 1)"
          " or grafana_stat_totals_repositories < 1)"
          " and on() time() - process_start_time_seconds"
          ''{job="grafana"} >= 300''
        ];
        for = "30m";
        labels.severity = "warn";
        annotations = {
          summary = "Grafana Git Sync stopped checking its repository";
          description = "systemctl restart grafana-git-sync-setup";
        };
      }
    ];
  };

  # postgres, used by nixbot + niks3.
  postgresGroup = {
    name = "postgres";
    rules = [
      # Also catches exporter query errors.
      {
        alert = "PgDown";
        expr = lib.concatStringsSep " " [
          (down "pg_up{${inst}}")
          "or min_over_time(pg_exporter_last_scrape_error{${inst}}[150s]) > 0"
        ];
        for = "1m";
        labels.severity = "warn";
        annotations = {
          summary = "postgres down or its exporter can't query it";
          description = "journalctl -u postgresql";
        };
      }
      # Leave room for the reserved superuser connections.
      {
        alert = "PgConnections";
        expr = lib.concatStringsSep " " [
          "sum by (instance) (pg_stat_activity_count{${inst}})"
          "/ (max by (instance) (pg_settings_max_connections{${inst}})"
          "- max by (instance)"
          "(pg_settings_superuser_reserved_connections{${inst}}))"
          "> 0.8"
        ];
        for = "5m";
        labels.severity = "warn";
        annotations = {
          summary = "postgres at {{ $value | humanizePercentage }} of conns";
          description = "Connection leak? select * from pg_stat_activity";
        };
      }
      {
        alert = "PgLongTx";
        expr = lib.concatStrings [
          "max by (instance, datname) (pg_stat_activity_max_tx_duration"
          ''{datname!~"template.*", state=~"active|idle in transaction.*",''
          " ${inst}})"
          " > 600"
        ];
        for = "5m";
        labels.severity = "warn";
        annotations = {
          summary = lib.concatStrings [
            "{{ $labels.datname }} transaction open"
            " for {{ $value | humanizeDuration }}"
          ];
          description = "Blocks vacuum. select * from pg_stat_activity";
        };
      }
    ];
  };

  # HTTPS probes of `phlip9-o11y.server.probes` through blackbox_exporter.
  probesGroup = {
    name = "probes";
    rules = [
      {
        alert = "ProbeFailed";
        expr = down ''probe_success{job="blackbox"}'';
        for = "3m";
        labels.severity = "warn";
        annotations = {
          summary = "{{ $labels.instance }} unreachable from sauna";
          description = "No 2xx w/ valid cert. curl -v {{ $labels.instance }}";
        };
      }
      # ACME renews 30d out, so < 3d left means renewals have failed for ~4
      # weeks. Once expired, TLS fails and ProbeFailed takes over.
      # see: nixos/sauna/grafana/overview.json ("Min cert validity")
      {
        alert = "CertExpiry";
        expr = lib.concatStringsSep " " [
          ''probe_ssl_earliest_cert_expiry{job="blackbox"} - time()''
          "< 3*86400"
        ];
        labels.severity = "page";
        annotations = {
          summary = lib.concatStrings [
            "{{ $labels.instance }} cert expires"
            " in {{ $value | humanizeDuration }}"
          ];
          description = "ACME renewal failing. journalctl -u 'acme-*'";
        };
      }
    ];
  };

  # nginx stub_status. No per-vhost status codes, see blackbox probes.
  nginxGroup = {
    name = "nginx";
    rules = [
      {
        alert = "NginxDown";
        expr = down "nginx_up{${inst}}";
        for = "1m";
        labels.severity = "warn";
        annotations = {
          summary = "nginx stub_status unreachable";
          description = "systemctl status nginx; nginx -t";
        };
      }
    ];
  };

  # nixbot CI.
  nixbotGroup = {
    name = "nixbot";
    rules = [
      # The series exists only while the queue is non-empty.
      {
        alert = "NixbotWorkStuck";
        expr = lib.concatStringsSep " " [
          "max by (instance)"
          "(nixbot_work_queue_oldest_age_seconds{${inst}}) > 1800"
        ];
        for = "10m";
        labels.severity = "warn";
        annotations = {
          summary = "nixbot work pending for {{ $value | humanizeDuration }}";
          description = "Dispatcher stuck? journalctl -u nixbot";
        };
      }
      # Uploads go through niks3 to R2.
      # see: nixos/sauna/grafana/overview.json ("Cache upload backlog")
      {
        alert = "NixbotUploadStuck";
        expr = lib.concatStringsSep " " [
          "max by (instance)"
          "(nixbot_upload_queue_oldest_age_seconds{${inst}}) > 1800"
          "or sum by (instance) (nixbot_upload_queue_retrying{${inst}}) > 0"
        ];
        for = "15m";
        labels.severity = "warn";
        annotations = {
          summary = "nixbot cache uploads stuck or retrying";
          description = "niks3 or R2 trouble? journalctl -u niks3 -u nixbot";
        };
      }
      # `nixbot_builds` is a gauge that retention cleanup shrinks; clamp 1h
      # deltas at 0 so cleanup does not distort the ratio. Usually code, not
      # infra.
      {
        alert = "NixbotBuildFailures";
        expr =
          let
            builds =
              status:
              lib.concatStrings [
                "sum by (instance) (clamp_min(delta("
                ''nixbot_builds{status=~"${status}", ${inst}}[1h]), 0))''
              ];
            failed = builds "failed";
          in
          "${failed} >= 3 and ${failed} / ${builds "succeeded|failed"} > 0.5";
        labels.severity = "info";
        annotations = {
          summary = "Most nixbot builds failed in the last hour";
          description = "https://ci.phlip9.com";
        };
      }
    ];
  };

  # Continuous profiling (Alloy eBPF -> Pyroscope). Best-effort, so nothing
  # pages; TargetDown covers outages.
  profilingGroup = {
    name = "profiling";
    rules = [
      # Fires on sustained drops (failed pushes after retries, or profiles
      # missing their collect-interval deadline) for 15m to ignore one-off
      # bursts like big nix builds. The write drop counter only appears after
      # the first drop.
      # see: nixos/sauna/grafana/overview.json ("Profiles dropped")
      {
        alert = "ProfilesDropped";
        expr = lib.concatStrings [
          "sum by (instance) (increase({__name__=~"
          ''"pyroscope_write_dropped_profiles_total''
          ''|pyroscope_ebpf_pprofs_dropped_total", ${inst}}[5m])) > 0''
        ];
        for = "15m";
        labels.severity = "warn";
        annotations = {
          summary = "Alloy dropped {{ $value | humanize }} profiles in 5m";
          description = "journalctl -u alloy -u pyroscope";
        };
      }
      # Catches failed components (e.g. eBPF load errors), not silent profiler
      # issues like `[unknown]` frames.
      {
        alert = "AlloyUnhealthy";
        expr = lib.concatStrings [
          "sum by (instance) (alloy_component_controller_running_components"
          ''{health_type!="healthy", ${inst}}) > 0''
        ];
        for = "10m";
        labels.severity = "warn";
        annotations = {
          summary = "{{ $value }} Alloy components not healthy";
          description = lib.concatStringsSep " " [
            "journalctl -u alloy;"
            "curl 127.0.0.1:12345/api/v0/web/components"
          ];
        };
      }
      # Runaway disk guard from the pyroscope-du timer (./pyroscope.nix);
      # retention is time-based only. Sauna uses ~80 MB/day (~2.5 GB over 30d).
      {
        alert = "PyroscopeDiskHigh";
        expr = "pyroscope_data_bytes{${inst}} > 50e9";
        for = "1h";
        labels.severity = "warn";
        annotations = {
          summary = "Pyroscope uses {{ $value | humanize1024 }}B on disk";
          description = "Lower server.profiling.retentionPeriod or collector.profiling.sampleRate.";
        };
      }
    ];
  };

  # Logs (Alloy journal shipper -> VictoriaLogs). Best-effort, so nothing pages
  # (dropped entries remain in the sending host's local journal). TargetDown
  # covers outages.
  #
  # Scope VictoriaLogs self-metrics to this host: remote writers choose their
  # own `job`, but ingest pins `instance` to their username.
  vlSelf = ''job="victorialogs", instance="${config.networking.hostName}"'';
  logsGroup = {
    name = "logs";
    rules = [
      # Fires when VictoriaLogs stops storing rows, labeled by `reason`:
      # - `read_only`: free disk fell below `server.logs.minFreeDiskSpace`.
      #   Inserts return 429 and shippers retry, so nothing is lost yet.
      #   Requires >= 4 of ~5 1m scrapes to be 1 in the last 5m to ignore brief
      #   flaps, startup, and stale samples after scrapes stop. On sauna,
      #   RootDiskFull (< 5%) fires first and inhibits this.
      # - `vl_rows_dropped_total` (excluding `debug` discards): rows were
      #   silently dropped despite a 2xx push (bad timestamp, too many fields).
      #   Fires immediately.
      #
      # Uncounted (WARN log only): rows > 2 MiB (Alloy drops > 1 MiB first),
      # field names > 128 B, and writes to inactive partitions.
      {
        alert = "VictoriaLogsNotStoring";
        expr =
          let
            readOnly = "vl_storage_is_read_only{${vlSelf}}[5m]";
          in
          lib.concatStrings [
            "label_set(max by (instance) ("
            "min_over_time(${readOnly}) == 1"
            " and count_over_time(${readOnly}) >= 4"
            ''), "reason", "read_only")''
            " or sum by (instance, reason) (increase(vl_rows_dropped_total"
            ''{${vlSelf}, reason!="debug"}[15m])) > 0''
          ];
        labels.severity = "warn";
        annotations = {
          summary = "VictoriaLogs not storing logs: {{ $labels.reason }}";
          description = lib.concatStringsSep " " [
            "If read_only, free disk on / (shippers retry 429s)."
            "Otherwise rows were dropped: journalctl -u victorialogs -g 'skipping|dropping'"
          ];
        };
      }
      # Fires immediately when an alerted host's Alloy drops log records:
      # permanent send failures (non-retryable 4xx/500, shutdown cancel) or
      # queue enqueue failures. Oversized entries skipped at journal read are
      # tracked separately in `loki_source_journal_target_parsing_errors_total`.
      #
      # Uses `increase` (not `increase_pure`) so a counter returning after a
      # scrape gap at its old value does not fire.
      # see: ../collector/logs.nix
      {
        alert = "LogsDropped";
        expr = lib.concatStrings [
          "sum by (instance) (increase({__name__=~"
          ''"otelcol_exporter_(send|enqueue)_failed_log_records_total", ''
          "${inst}}[15m])) > 0"
        ];
        labels.severity = "warn";
        annotations = {
          summary = "Alloy dropped {{ $value | humanize }} log entries in 15m";
          description = "journalctl -u alloy (check OTLP exporter HTTP status)";
        };
      }
    ];
  };

  # rbitcoin node. Thresholds assume mainnet.
  rbitcoinGroup = {
    name = "rbitcoin";
    rules = [
      # TargetDown for rbitcoin: slow starts, so a longer `for`.
      {
        alert = "RbitcoinDown";
        expr = down ''up{job="rbitcoin", ${inst}}'';
        for = "8m";
        labels.severity = "warn";
        annotations = {
          summary = "rbitcoin /metrics unreachable";
          description = "journalctl -u rbitcoin";
        };
      }
      # P(no block in 2h) on mainnet is ~6e-6.
      {
        alert = "RbitcoinTipStale";
        expr = lib.concatStringsSep " " [
          "rbitcoin_tip_age_seconds{${inst}} > 7200"
          "and rbitcoin_initial_block_download{${inst}} == 0"
        ];
        for = "10m";
        labels.severity = "warn";
        annotations = {
          summary = "rbitcoin tip is {{ $value | humanizeDuration }} old";
          description = "Stalled sync or no peers?";
        };
      }
      {
        alert = "RbitcoinPeers";
        expr = lib.concatStringsSep " " [
          "sum by (instance)"
          ''(rbitcoin_connections{direction="out", ${inst}}) < 3''
        ];
        for = "10m";
        labels.severity = "warn";
        annotations = {
          summary = "rbitcoin has {{ $value }} outbound peers";
          description = "Network trouble? Eclipse risk.";
        };
      }
    ];
  };
in
{
  # vmalert rule groups
  groups = [
    watchdogGroup
    targetsGroup
    hostGroup
    storageGroup
    systemdGroup
    alertingGroup
  ]
  ++ lib.optional (cfg.probes != [ ]) probesGroup
  ++ lib.optional cfg.grafana.gitSync.enable grafanaGroup
  ++ lib.optional cfgExporters.postgres.enable postgresGroup
  ++ lib.optional cfgExporters.nginx.enable nginxGroup
  ++ lib.optional config.services.nixbot.enable nixbotGroup
  ++ lib.optional cfg.profiling.enable profilingGroup
  ++ lib.optional cfg.logs.enable logsGroup
  ++ lib.optional (cfgRbitcoin.enable && cfgRbitcoin.metrics) rbitcoinGroup;

  # Alertmanager `inhibit_rules`: suppress target alerts while a matching
  # source alert fires.
  #
  # Every source is a host alert (`instance=<host>`):
  # - Host targets (`instance=<host>`) are muted only by the same host's source
  #   via `equal = [ "instance" ]` (Alertmanager treats a missing label as "",
  #   so this never matches server-level targets).
  # - Server-level targets (no `instance`, or a probe URL) are muted only by a
  #   source on the server's own host.
  inhibitRules =
    let
      serverInst = ''instance="${config.networking.hostName}"'';
      inhibit =
        {
          source_matchers,
          target_matchers,
        }:
        [
          {
            inherit source_matchers target_matchers;
            equal = [ "instance" ];
          }
          {
            source_matchers = source_matchers ++ [ serverInst ];
            target_matchers = target_matchers ++ [ notInst ];
          }
        ];
    in
    # If the box is fucked only alert the cause
    inhibit {
      source_matchers = [
        (alertnameIn [
          "MemLow"
          "RootDiskFull"
          "FsBroken"
        ])
      ];
      target_matchers = [ ''severity="warn"'' ];
    }
    # After boot (15m) let things settle out a bit
    ++ inhibit {
      source_matchers = [ ''alertname="HostRebooted"'' ];
      target_matchers = [
        (alertnameIn [
          "TargetDown"
          "UnitNotActive"
          "Nixbot.+"
        ])
      ];
    }
    ++ [
      # nixbot keeps its state in Postgres, on the same host
      {
        source_matchers = [ ''alertname="PgDown"'' ];
        target_matchers = [ ''alertname=~"Nixbot.+"'' ];
        equal = [ "instance" ];
      }
    ];
}
