# Exercise the phlip9-o11y collector logs pipeline in one NixOS container.
#
#   test units --(native + stdout)--> journald --> system + user-<uid> files
#                                                        |
#   VictoriaLogs <--Loki push (loopback)-- Alloy (logs only, real unit)
#
# - Shape: real system, template, PID 1, and per-user-file entries arrive w/
#   `host_name`, normalized `service_name`, `level`, every journal field,
#   exact `_time`; streams are exactly {host_name, service_name}.
# - Edge cases: JSON, empty, missing, multi-line, and 256 KiB values; a
#   30 MiB field is truncated (peak RSS logged), an entry over 1 MiB
#   of fields and an over-1 MiB JSON line are dropped, all counted, while
#   later entries keep flowing;
#   `level` ignores sender PRIORITY_KEYWORD + invalid PRIORITY values; a
#   system unit named `user-<uid>` isn't renamed.
# - Delivery: clean restart resumes from the cursor (no loss, no dups); a
#   VictoriaLogs outage w/ Alloy up retries + catches up w/o a restart; a
#   joint stop drains Alloy into VL before VL stops.
# - Sandbox: logs-only Alloy has no caps, no profiler exceptions, and reads
#   the journal via its `systemd-journal` group.
#
# Not covered here: kernel entries (`service_name="kernel"`; nspawn has no
# kernel log) and `maxAge` w/ a stale cursor (needs entries older than
# `maxAge`, i.e. a wait).
# see: nixos/mods/o11y/collector/logs.nix
{
  name = "o11y-logs-collector";

  globalTimeout = 300;

  containers.machine =
    {
      lib,
      phlipPkgs,
      pkgs,
      ...
    }:
    let
      # Match the newline in production sops secret files.
      secret = name: text: pkgs.writeText name "${text}\n";

      emit = phlipPkgs.writeTypedPython3Bin "journal-emit" { } (
        ./lib/journal-emit.py
      );
    in
    {
      imports = [ ./lib/victoriametrics.nix ];

      environment.systemPackages = [
        emit
        pkgs.curl
      ];

      services.phlip9-o11y = {
        server = {
          enable = true;
          grafana = {
            adminPasswordFile = secret "gf-admin-pwd" "gf-admin-testpwd";
            secretKeyFile = secret "gf-secret-key" "test-secret-key-0123456789";
            secretsManagerKeyFile = secret "gf-sm-key" "test-sm-key-0123456789";
          };
          logs.enable = true;
        };
        collector = {
          enable = true;
          logs.enable = true;
        };
      };

      # Grafana's read path is covered by nixos/tests/o11y-logs.nix.
      services.grafana.enable = lib.mkForce false;
      services.prometheus.exporters.node.enable = lib.mkForce false;
      services.prometheus.exporters.nginx.enable = lib.mkForce false;
      services.openssh.enable = lib.mkForce false;

      services.vmagent.prometheusConfig.global.scrape_interval = "1s";

      # Lingering user: its user@.service runs w/o a login, and its entries
      # land in a per-user journal file (user-1234.journal).
      users.users.o11yuser = {
        isNormalUser = true;
        # Non-1000 to catch hardcoded uids.
        uid = 1234;
        linger = true;
      };
      # pam_unix checks shadowed accounts via the setuid unix_chkpwd
      # wrapper, which can't exist in the Nix build sandbox.
      security.pam.services.systemd-user.rules.account.unix.modulePath =
        lib.mkForce "${lib.getLib pkgs.linux-pam}/lib/security/pam_permit.so";

      # Template unit: instances must collapse to `o11y-tmpl@`.
      systemd.services."o11y-tmpl@" = {
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${lib.getExe emit} ${
            lib.escapeShellArg (
              builtins.toJSON [
                {
                  MESSAGE = "o11ylogstmpl %i";
                  O11Y_MARK = "tmpl-%i";
                }
              ]
            )
          }";
        };
      };
    };

  testScript = ''
    import calendar
    import collections
    import json
    import shlex
    import time

    from testlib import (
        CMD_TIMEOUT,
        CURL,
        UP_TIMEOUT,
        dump_evidence,
        wait_fast,
        wait_for_cmd,
        wait_for_http,
        wait_for_value,
    )
    from testlib.o11y import metric_sum, wait_for_vm_labels

    VL_URL = "http://127.0.0.1:9428"
    ALLOY_URL = "http://127.0.0.1:12345"
    HOST = "machine"
    USER = "o11yuser"
    USER_UID = 1234
    EMIT = "/run/current-system/sw/bin/journal-emit"
    # Alloy's oversized-line drop counter (`loki.process` in logs.nix).
    DROPPED = "loki_process_dropped_lines_total"
    TOO_LONG = 'reason="too_long"'
    # Read bounds (patched `loki.source.journal`, logs.nix).
    MAX_FIELD = 256 * 1024
    TRUNCATED = "loki_source_journal_target_truncated_entries_total"
    SKIPPED = "loki_source_journal_target_parsing_errors_total"
    TOO_LARGE = 'error="entry_too_large"'
    POSITIONS = (
        "/var/lib/alloy/data-alloy/loki.source.journal.host/positions.yml"
    )
    # Journal-only fields journalctl adds (not entry data).
    JOURNAL_META = {
        "__CURSOR", "__REALTIME_TIMESTAMP", "__MONOTONIC_TIMESTAMP",
        "__SEQNUM", "__SEQNUM_ID",
    }

    Row = dict[str, str]
    Entry = dict[str, object]

    # --- emit --- #

    def emit_arg(entries: list[Entry]) -> str:
        return shlex.quote(json.dumps(entries))

    # Log `entries` from a transient system service named `unit`.
    def emit_system(unit: str, entries: list[Entry]) -> None:
        machine.succeed(
            f"systemd-run --quiet --wait --unit={unit} -p Type=oneshot "
            f"{EMIT} {emit_arg(entries)}",
            timeout=CMD_TIMEOUT,
        )

    # Log `entries` from a transient user service of USER.
    def emit_user(unit: str, entries: list[Entry]) -> None:
        run = f"/run/user/{USER_UID}"
        machine.succeed(
            f"runuser -u {USER} -- env XDG_RUNTIME_DIR={run} "
            f"DBUS_SESSION_BUS_ADDRESS=unix:path={run}/bus "
            f"systemd-run --user --quiet --wait --unit={unit} "
            f"-p Type=oneshot {EMIT} {emit_arg(entries)}",
            timeout=CMD_TIMEOUT,
        )

    # Journal entries (all fields, incl. large ones) for a journal match.
    def journal(match: str, extra: str = "") -> list[dict]:
        out = machine.succeed(
            f"journalctl --all -o json {extra} {match}", timeout=CMD_TIMEOUT
        )
        return [json.loads(line) for line in out.splitlines() if line]

    # --- VictoriaLogs --- #

    # JSON object hook: fail on duplicate keys (json.loads keeps the last).
    def no_dup_keys(pairs: list[tuple[str, str]]) -> Row:
        keys = [key for key, _ in pairs]
        assert len(keys) == len(set(keys)), ("duplicate fields", keys)
        return dict(pairs)

    # Flush VL's buffered rows, then run a LogsQL query (quiet `execute`).
    def vl_query(query: str) -> list[Row]:
        rc, out = machine.execute(
            f"{CURL} -f -X POST {VL_URL}/internal/force_flush && "
            f"{CURL} -f {VL_URL}/select/logsql/query "
            f"--data-urlencode query={shlex.quote(query)}",
            timeout=CMD_TIMEOUT,
        )
        assert rc == 0, (rc, out)
        return [
            json.loads(line, object_pairs_hook=no_dup_keys)
            for line in out.splitlines()
            if line
        ]

    # Wait until `query` matches exactly `n` rows (fail fast on more).
    def wait_rows(query: str, n: int = 1) -> list[Row]:
        last: list[list[Row]] = [[]]

        def poll() -> list[Row] | None:
            rows = vl_query(query)
            last[0] = rows
            assert len(rows) <= n, ("too many rows", query, rows)
            return rows if len(rows) == n else None

        try:
            return wait_for_value(poll, f"{n} rows for {query}")
        except Exception:
            print(f"last rows for {query}: {last[0]}")
            raise

    def mark(value: str) -> str:
        return f"O11Y_MARK:={json.dumps(value)}"

    # RFC3339 (VL `_time`) -> unix microseconds.
    def rfc3339_us(ts: str) -> int:
        base, _, frac = ts.rstrip("Z").partition(".")
        secs = calendar.timegm(time.strptime(base, "%Y-%m-%dT%H:%M:%S"))
        return secs * 1_000_000 + int((frac + "000000")[:6])

    def stream(service: str) -> str:
        return f'{{host_name="{HOST}",service_name="{service}"}}'

    # --- Alloy --- #

    # Sum of an Alloy self-metric (quiet `execute`: used in polls).
    # `match` filters sample lines. The metric must exist (metric_sum
    # returns 0 for missing samples).
    def alloy_metric(name: str, match: str = "") -> float:
        rc, out = machine.execute(
            f"{CURL} -f {ALLOY_URL}/metrics", timeout=CMD_TIMEOUT
        )
        assert rc == 0, (rc, out)
        lines = out.splitlines()
        prefixes = (name + "{", name + " ")
        assert any(
            line.startswith(prefixes) and match in line for line in lines
        ), (name, match)
        return metric_sum(lines, name, match)

    def unit_props(unit: str, *props: str) -> dict[str, str]:
        args = " ".join(f"-p {prop}" for prop in props)
        out = machine.succeed(
            f"systemctl show {unit} {args}", timeout=CMD_TIMEOUT
        )
        return dict(line.split("=", 1) for line in out.splitlines() if line)

    def proc_status(unit: str) -> dict[str, str]:
        pid = unit_props(unit, "MainPID")["MainPID"]
        out = machine.succeed(f"cat /proc/{pid}/status", timeout=CMD_TIMEOUT)
        pairs = (line.partition(":") for line in out.splitlines())
        return {key: val.strip() for key, _, val in pairs}

    # The source's saved cursor (written on stop). YAML w/ a complex key:
    #   ? path: cursor-loki.source.journal.host
    #     labels: ""
    #   : <cursor>
    def saved_cursor() -> str:
        out = machine.succeed(f"cat {POSITIONS}", timeout=CMD_TIMEOUT)
        lines = [line.strip() for line in out.splitlines()]
        key = lines.index("? path: cursor-loki.source.journal.host")
        value = next(line for line in lines[key:] if line.startswith(": "))
        return value[2:].strip("\"'")

    EVIDENCE = [(
        machine,
        [
            "systemctl status alloy victorialogs --no-pager | head -n 40",
            "journalctl --no-pager -o cat -u alloy | tail -n 60",
            "journalctl --no-pager -o cat -u victorialogs | tail -n 30",
            f"{CURL} {ALLOY_URL}/metrics | grep -E '^loki_'",
            f"{CURL} {VL_URL}/metrics | grep -E '^vl_(rows|http_errors)'",
            f"cat {POSITIONS}",
            "ls -la /var/log/journal/*/",
            "stat -c '%A %U:%G %n' /var/log/journal /var/log/journal/*",
            "journalctl --no-pager -o cat -u systemd-tmpfiles-setup "
            "-u systemd-journal-flush | tail -n 30",
        ],
    )]

    machine.start()
    try:
        # --- unit + sandbox --- #

        with subtest("logs-only Alloy runs w/o profiler privileges"):
            wait_for_http(machine, f"{ALLOY_URL}/-/ready")
            config = machine.succeed(
                "cat /etc/alloy/config.alloy", timeout=CMD_TIMEOUT
            )
            assert 'loki.source.journal "host"' in config, config
            assert "pyroscope" not in config, config

            status = proc_status("alloy")
            for cap in ("CapInh", "CapPrm", "CapEff", "CapBnd", "CapAmb"):
                assert int(status[cap], 16) == 0, (cap, status[cap])
            journal_gid = machine.succeed(
                "getent group systemd-journal | cut -d: -f3",
                timeout=CMD_TIMEOUT,
            ).strip()
            assert journal_gid in status["Groups"].split(), status["Groups"]

            props = unit_props(
                "alloy", "After", "Requires", "BindsTo", "Requisite",
                "LimitMEMLOCK", "ProtectKernelTunables", "ProtectKernelLogs",
                "SystemCallFilter",
            )
            # Ordering only: Alloy stops before VL, survives VL restarts.
            assert "victorialogs.service" in props["After"].split(), props
            for dep in ("Requires", "BindsTo", "Requisite"):
                assert "victorialogs" not in props[dep], props
            assert props["LimitMEMLOCK"] != "infinity", props
            assert props["ProtectKernelTunables"] == "yes", props
            assert props["ProtectKernelLogs"] == "yes", props
            assert "bpf" not in props["SystemCallFilter"].split(), props

        # --- entry shape --- #

        with subtest("system unit entries: host, service, level, raw fields"):
            unit = "o11y-emit-sys"
            levels = {
                "2": "crit", "3": "error", "4": "warning", "6": "info",
                "7": "debug",
            }
            emit_system(unit, [
                {
                    "MESSAGE": f"o11ylogssys priority {prio}",
                    "PRIORITY": prio,
                    "O11Y_MARK": "sys",
                }
                for prio in levels
            ] + [{"stdout": "<5>o11ylogsstdout notice"}])

            rows = wait_rows(mark("sys"), len(levels))
            sent = journal("O11Y_MARK=sys")
            entries = {e["PRIORITY"]: e for e in sent}
            # Exact multiplicities: each priority once, on both sides.
            once = collections.Counter(list(levels))
            got = collections.Counter(e["PRIORITY"] for e in sent)
            assert got == once, got
            got = collections.Counter(r["PRIORITY"] for r in rows)
            assert got == once, got
            for row in rows:
                prio = row["PRIORITY"]
                entry = entries[prio]
                assert row["_stream"] == stream(unit), row
                assert row["host_name"] == HOST, row
                assert row["service_name"] == unit, row
                assert row["level"] == levels[prio], row
                assert row["_msg"] == f"o11ylogssys priority {prio}", row
                assert row["_SYSTEMD_UNIT"] == f"{unit}.service", row
                assert row["_PID"] == entry["_PID"], (row, entry)
                assert "job" not in row, row
                # Alloy's timestamp is the journal receive time, in us.
                us = rfc3339_us(row["_time"])
                assert us == int(entry["__REALTIME_TIMESTAMP"]), (row, entry)
                # Every journal field, under its own name.
                fields = {
                    key: val for key, val in entry.items()
                    if key not in JOURNAL_META and key != "MESSAGE"
                }
                missing = {
                    key: (val, row.get(key)) for key, val in fields.items()
                    if row.get(key) != val
                }
                assert not missing, missing
                extra = row.keys() - fields.keys() - {
                    "_msg", "_time", "_stream", "_stream_id", "host_name",
                    "service_name", "level",
                }
                assert not extra, extra

            # stdout transport: `<5>` prefix -> PRIORITY 5.
            (row,) = wait_rows("_TRANSPORT:=stdout o11ylogsstdout")
            assert row["_stream"] == stream(unit), row
            assert row["_TRANSPORT"] == "stdout", row
            assert row["level"] == "notice", row
            assert row["_msg"] == "o11ylogsstdout notice", row

        with subtest("template instance -> `<template>@`; PID 1 -> systemd"):
            machine.succeed(
                "systemctl start o11y-tmpl@bar.service", timeout=CMD_TIMEOUT
            )
            (row,) = wait_rows(mark("tmpl-bar"))
            assert row["_stream"] == stream("o11y-tmpl@"), row
            assert row["_SYSTEMD_UNIT"] == "o11y-tmpl@bar.service", row
            assert row["_msg"] == "o11ylogstmpl bar", row

            # PID 1's own job messages about the unit (Starting, Finished).
            query = '_PID:=1 AND UNIT:="o11y-tmpl@bar.service"'
            rows = wait_for_value(
                lambda: vl_query(query) or None,
                "PID 1 rows for o11y-tmpl@bar.service",
            )
            for row in rows:
                assert row["_stream"] == stream("systemd"), row
                assert row["_SYSTEMD_CGROUP"] == "/init.scope", row

        with subtest("`level` only from PRIORITY 0-7; unit `user-<uid>` kept"):
            emit_system(f"user-{USER_UID}", [
                {
                    "MESSAGE": "o11ylogslevel keyword ignored",
                    "PRIORITY": "6",
                    "PRIORITY_KEYWORD": "emerg",
                    "O11Y_MARK": "level-keyword",
                },
                {
                    "MESSAGE": "o11ylogslevel keyword only",
                    "PRIORITY_KEYWORD": "emerg",
                    "O11Y_MARK": "level-keyword-only",
                },
                {
                    "MESSAGE": "o11ylogslevel invalid",
                    "PRIORITY": "9",
                    "O11Y_MARK": "level-invalid",
                },
            ])
            (row,) = wait_rows(mark("level-keyword"))
            assert row["level"] == "info", row
            assert row["PRIORITY_KEYWORD"] == "emerg", row
            # A system unit, not USER's slice: no user-<name> rename.
            assert row["_stream"] == stream(f"user-{USER_UID}"), row
            (row,) = wait_rows(mark("level-keyword-only"))
            assert "level" not in row and "PRIORITY" not in row, row
            (row,) = wait_rows(mark("level-invalid"))
            assert "level" not in row and row["PRIORITY"] == "9", row

        with subtest("user unit from the per-user journal file -> user-<name>"):
            user_file = f"/var/log/journal/*/user-{USER_UID}.journal"
            wait_for_cmd(
                machine,
                f"systemctl is-active user@{USER_UID}.service && "
                f"test -S /run/user/{USER_UID}/bus && test -f {user_file}",
            )
            # In prod, journald creates user-<uid>.journal in the setgid
            # machine dir (tmpfiles `z ... 2755 root systemd-journal`), so
            # the file inherits group systemd-journal. The Nix sandbox
            # rejects setgid (fchmod EPERM): emulate the inherited group.
            # Alloy's journal reader re-adds the file on its inotify event.
            machine.succeed(
                f"chgrp systemd-journal {user_file}", timeout=CMD_TIMEOUT
            )
            unit = "o11y-emit-user"
            emit_user(unit, [{
                "MESSAGE": "o11ylogsuser hello",
                "PRIORITY": "5",
                "O11Y_MARK": "user",
            }])
            # Prove it's stored in user-<uid>.journal, not the system file.
            (entry,) = journal("O11Y_MARK=user", f"--file '{user_file}'")

            (row,) = wait_rows(mark("user"))
            assert row["_stream"] == stream(f"user-{USER}"), row
            assert row["_SYSTEMD_UNIT"] == f"user@{USER_UID}.service", row
            assert row["_SYSTEMD_USER_UNIT"] == f"{unit}.service", row
            assert row["_UID"] == str(USER_UID), row
            assert row["level"] == "notice", row
            assert row["_msg"] == "o11ylogsuser hello", row
            assert rfc3339_us(row["_time"]) == int(
                entry["__REALTIME_TIMESTAMP"]
            ), (row, entry)

        with subtest("every stream is {host_name, service_name}"):
            def select(path: str) -> list[str]:
                out = machine.succeed(
                    f"{CURL} -f {VL_URL}/select/logsql/{path} "
                    "--data-urlencode query='*'",
                    timeout=CMD_TIMEOUT,
                )
                return [item["value"] for item in json.loads(out)["values"]]

            names = select("stream_field_names")
            assert sorted(names) == ["host_name", "service_name"], names
            hosts = select("stream_field_values?field=host_name")
            assert hosts == [HOST], hosts
            streams = set(select("streams"))
            print(f"streams: {sorted(streams)}")
            for service in ("o11y-emit-sys", "systemd", f"user-{USER}"):
                assert stream(service) in streams, (service, streams)

        # --- edge cases --- #

        with subtest("edge cases: JSON, empty, missing, multi-line, large"):
            json_msg = '{"o11y_json_key":"v","nested":{"k":1}}'
            multi_msg = "o11ylogsmulti one\nline two\n\tline three"
            # Over the field limit, under journald's 32 MiB. Compressible:
            # libsystemd decompresses it whole, Alloy copies 256 KiB.
            huge = 30 * 1024 * 1024
            # 5 truncated fields: > 1 MiB of fields.
            wide = {f"O11Y_W{i}": {"repeat": "w", "count": 300_000}
                    for i in range(5)}
            # Under the field limit, but `\u0001` escapes make the JSON
            # line > 1 MiB.
            escaped = 200_000
            hwm_kib = int(proc_status("alloy")["VmHWM"].split()[0])
            emit_system("o11y-emit-edge", [
                {"MESSAGE": json_msg, "O11Y_MARK": "edge-json"},
                {"MESSAGE": "", "O11Y_MARK": "edge-empty"},
                {"O11Y_MARK": "edge-nomsg"},
                {"MESSAGE": multi_msg, "O11Y_MARK": "edge-multi"},
                {
                    "MESSAGE": "o11ylogsbigfield",
                    "O11Y_BIG": {"repeat": "x", "count": MAX_FIELD},
                    "O11Y_MARK": "edge-bigfield",
                },
                {
                    "MESSAGE": {"repeat": "y", "count": MAX_FIELD},
                    "O11Y_MARK": "edge-bigmsg",
                },
                {
                    "MESSAGE": "o11ylogshuge",
                    "O11Y_HUGE": {"repeat": "z", "count": huge},
                    "O11Y_MARK": "edge-huge",
                },
                {"MESSAGE": "o11ylogswide", "O11Y_MARK": "edge-wide", **wide},
                {
                    "MESSAGE": "o11ylogsescaped",
                    "O11Y_ESC": {"repeat": "\u0001", "count": escaped},
                    "O11Y_MARK": "edge-escaped",
                },
                {"MESSAGE": "o11ylogsedgeafter", "O11Y_MARK": "edge-after"},
            ])
            # Sentinel after all edge entries: the pipeline kept flowing.
            wait_rows(mark("edge-after"))

            # VL parses only the outer JSON line: MESSAGE stays a string.
            (row,) = vl_query(mark("edge-json"))
            assert row["_msg"] == json_msg, row
            assert "o11y_json_key" not in row and "nested.k" not in row, row

            (row,) = vl_query(mark("edge-multi"))
            assert row["_msg"] == multi_msg, row

            # Empty + missing MESSAGE: shipped (JSON line), VL stores its
            # default `_msg`. No PRIORITY either, so no `level`.
            for case in ("edge-empty", "edge-nomsg"):
                (row,) = vl_query(mark(case))
                assert row["_msg"].startswith("missing _msg field"), row
                assert "MESSAGE" not in row and "level" not in row, row
                assert row["_stream"] == stream("o11y-emit-edge"), row

            # Values at the field limit arrive whole (> 64 KiB: no
            # sd-journal data threshold truncation).
            for case, field, char in (
                ("edge-bigfield", "O11Y_BIG", "x"),
                ("edge-bigmsg", "_msg", "y"),
            ):
                (row,) = vl_query(mark(case))
                assert row[field] == char * MAX_FIELD, (case, len(row[field]))

            # The huge field: cut to the limit, entry shipped + counted.
            (row,) = vl_query(mark("edge-huge"))
            assert row["O11Y_HUGE"] == "z" * MAX_FIELD, len(row["O11Y_HUGE"])
            assert row["_msg"] == "o11ylogshuge", row["_msg"]
            # The wide entry: dropped while reading (not counted as cut).
            assert alloy_metric(TRUNCATED) == 1
            assert alloy_metric(SKIPPED, TOO_LARGE) == 1
            # The escaped entry: read whole, its JSON line dropped.
            assert alloy_metric(DROPPED, TOO_LONG) == 1
            for case in ("edge-wide", "edge-escaped"):
                sent = journal(f"O11Y_MARK={case}", "--output-fields=O11Y_MARK")
                assert len(sent) == 1, (case, sent)
                assert vl_query(mark(case)) == [], case

            # Diagnostic only (lifetime peaks are noisy): unpatched, the
            # 30 MiB field added ~216 MB of peak RSS (~7x).
            status = proc_status("alloy")
            hwm_delta = int(status["VmHWM"].split()[0]) - hwm_kib
            print(
                f"alloy RSS {status['VmRSS']}, peak {status['VmHWM']} "
                f"(+{hwm_delta} kB over the peak before the edge entries)"
            )

        # --- delivery --- #

        with subtest("clean Alloy restart resumes from its cursor"):
            emit_system("o11y-emit-r1", [{"MESSAGE": "r1", "O11Y_MARK": "r1"}])
            wait_rows(mark("r1"))
            machine.succeed("systemctl stop alloy", timeout=CMD_TIMEOUT)
            assert saved_cursor().startswith("s="), saved_cursor()

            emit_system("o11y-emit-r2", [{"MESSAGE": "r2", "O11Y_MARK": "r2"}])
            machine.succeed("systemctl start alloy", timeout=CMD_TIMEOUT)
            wait_rows(mark("r2"))
            emit_system("o11y-emit-r3", [{"MESSAGE": "r3", "O11Y_MARK": "r3"}])
            wait_rows(mark("r3"))
            # r3 arrived after any replay: r1 + r2 exactly once, and the
            # truncated huge entry wasn't re-read.
            assert len(vl_query(mark("r1"))) == 1
            assert len(vl_query(mark("r2"))) == 1
            assert len(vl_query(mark("edge-huge"))) == 1

        with subtest("VictoriaLogs outage w/ Alloy up: retry, then catch up"):
            wait_for_http(machine, f"{ALLOY_URL}/-/ready")
            inv = unit_props("alloy", "InvocationID")["InvocationID"]
            retries = alloy_metric("loki_write_batch_retries_total")
            dropped = alloy_metric("loki_write_dropped_entries_total")

            machine.succeed("systemctl stop victorialogs", timeout=CMD_TIMEOUT)
            emit_system("o11y-emit-o1", [{"MESSAGE": "o1", "O11Y_MARK": "o1"}])
            # Proves Alloy survives a VL outage w/o a restart and delivers an
            # entry logged during it. The retry may be for another entry
            # (VL's own stop logs), so it doesn't prove o1 was read before
            # VL came back. Restart VL right after the first retry (0.5s,
            # then 1s backoff) so recovery doesn't wait out a long backoff.
            retry_metric = "loki_write_batch_retries_total"
            wait_fast(
                lambda: alloy_metric(retry_metric) > retries,
                "Alloy retries a push while VictoriaLogs is down",
            )
            machine.succeed("systemctl start victorialogs", timeout=UP_TIMEOUT)

            wait_rows(mark("o1"))
            props = unit_props("alloy", "InvocationID", "ActiveState")
            assert props == {"InvocationID": inv, "ActiveState": "active"}
            assert alloy_metric("loki_write_dropped_entries_total") == dropped

        with subtest("joint stop drains Alloy into VL before VL stops"):
            # Exercised only if Alloy read the marker but hadn't sent it yet
            # when the stop began. Readers see new journal entries up to
            # 250ms late (journald's post-change timer), so wait on a fence:
            # an entry w/ an oversized field right after the marker, whose
            # truncation count (at read) proves the source handed off the
            # marker. Retry if the marker was already sent (1s batch wait).
            for attempt in range(5):
                word = f"d{attempt}"
                cuts = alloy_metric(TRUNCATED)
                emit_system(f"o11y-emit-{word}", [
                    {"MESSAGE": word, "O11Y_MARK": word},
                    {"O11Y_FENCE": {"repeat": "f", "count": MAX_FIELD + 1}},
                ])
                wait_fast(
                    lambda: alloy_metric(TRUNCATED) > cuts,
                    f"Alloy reads past {word}",
                )
                sent_before = len(vl_query(mark(word)))
                machine.succeed(
                    "systemctl stop victorialogs alloy", timeout=UP_TIMEOUT
                )
                alloy_stop = int(unit_props(
                    "alloy", "InactiveEnterTimestampMonotonic"
                )["InactiveEnterTimestampMonotonic"])
                vl_stop = int(unit_props(
                    "victorialogs", "ActiveExitTimestampMonotonic"
                )["ActiveExitTimestampMonotonic"])
                assert 0 < alloy_stop <= vl_stop, (alloy_stop, vl_stop)
                cursor = shlex.quote(saved_cursor())
                read = journal(
                    f"O11Y_MARK={word}",
                    f"--after-cursor={cursor} --output-fields=O11Y_MARK",
                ) == []

                # VL alone: a drained marker is stored w/o any replay.
                machine.succeed(
                    "systemctl start victorialogs", timeout=UP_TIMEOUT
                )
                state = unit_props("alloy", "ActiveState")["ActiveState"]
                assert state == "inactive", state
                stored = len(vl_query(mark(word)))
                print(f"{word}: read {read}, sent before stop "
                      f"{sent_before}, stored w/ VL alone {stored}")
                assert read and stored == 1, (read, stored)

                machine.succeed("systemctl start alloy", timeout=UP_TIMEOUT)
                if sent_before == 0:
                    break
            else:
                raise AssertionError("drain never exercised in 5 attempts")

            emit_system("o11y-emit-dz", [{"MESSAGE": "dz", "O11Y_MARK": "dz"}])
            wait_rows(mark("dz"))
            assert len(vl_query(mark(word))) == 1

        # --- metrics --- #

        with subtest("Alloy exposes loki_* metrics, scraped into VM"):
            wait_for_http(machine, f"{ALLOY_URL}/-/ready")
            assert alloy_metric("loki_source_journal_target_lines_total") > 0
            assert alloy_metric("loki_write_sent_entries_total") > 0
            assert alloy_metric("loki_write_dropped_entries_total") == 0
            wait_for_vm_labels(
                machine, 'loki_write_sent_entries_total{job="alloy"} > 0'
            )

            status = proc_status("alloy")
            print(f"alloy RSS {status['VmRSS']}, peak {status['VmHWM']}")
    except Exception:
        dump_evidence(EVIDENCE)
        raise
  '';
}
