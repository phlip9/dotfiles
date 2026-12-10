# Exercise local journald -> Alloy (OTLP) -> VictoriaLogs in one NixOS container.
#
# System, template, PID 1, and per-user entries exercise journal transforms,
# allowlist filtering (`COREDUMP_ENVIRON` dropped at Alloy), structured JSON/
# Pino/logfmt parsing, and canonical `level` normalization. Oversized entries
# exercise read-time truncation and drop bounds. A clean Alloy restart must
# resume without losing or replaying entries.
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
          logs = {
            enable = true;
            # Free space is the build host's.
            minFreeDiskSpace = "64MiB";
          };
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
                }
              ]
            )
          }";
        };
      };
    };

  testScript = ''
    import datetime as dt
    import json

    from testlib import (
        CMD_TIMEOUT,
        CURL,
        dump_evidence,
        wait_for_cmd,
        wait_for_http,
        wait_for_value,
    )
    from testlib.o11y import (
        ALLOY_URL,
        VL_URL,
        VM_URL,
        journal_emit,
        metric_sum,
        metrics_scrape,
        vl_query,
        vl_wait_rows,
        wait_for_vm_labels,
    )

    USER = "o11yuser"
    USER_UID = 1234
    MAX_FIELD = 256 * 1024
    TRUNCATED = "loki_source_journal_target_truncated_entries_total"
    SKIPPED = "loki_source_journal_target_parsing_errors_total"

    def stream(service: str) -> str:
        return f'{{host_name="machine",service_name={json.dumps(service)}}}'

    EVIDENCE = [(machine, [
        "systemctl status alloy victorialogs --no-pager | head -n 40",
        "journalctl --no-pager -o cat -u alloy | tail -n 40",
        "journalctl --no-pager -o cat -u victorialogs | tail -n 30",
        f"{CURL} {ALLOY_URL}/metrics | grep -E '^(loki_source_journal_|otelcol_exporter_)'",
        "ls -la /var/log/journal/*/",
    ])]

    try:
        machine.start()
        wait_for_http(machine, f"{VL_URL}/health")
        wait_for_http(machine, f"{ALLOY_URL}/-/ready")

        with subtest("system, structured, template, and user journals reach VL"):
            unit = f"user-{USER_UID}"
            malformed = '{"hello":"world"}\no11y-second-line'
            pino_line = (
                '{"level":50,"module":"bootstrap","module":"ws",'
                '"service_name":"spoof","msg":"o11y-pino-boom"}'
            )
            json_line = json.dumps({
                "level": "warning",
                "msg": "o11y-json-ok",
                "build_id": 42,
                "service_name": "spoof",
                "_PID": "999999",
            })
            logfmt_line = 'time=2026-12-08T00:00:00Z level=ERROR msg="o11y-logfmt-err"'
            journal_emit(machine, unit, [
                {
                    "MESSAGE": malformed,
                    "PRIORITY": "4",
                    "PRIORITY_KEYWORD": "emerg",
                    "O11Y_UNLISTED": "should-drop",
                },
                {
                    "MESSAGE": "o11y-invalid-prio",
                    "PRIORITY": "9",
                },
                {"stdout": "<5>o11ylogsstdout"},
                {"stdout": json_line},
                {"stdout": '{"level":"","lvl":"alert","msg":"o11y-json-alert"}'},
                {"stdout": pino_line},
                {"stdout": logfmt_line},
                {
                    "MESSAGE": "o11y-fake-coredump",
                    "COREDUMP_EXE": "/o11y/crashed",
                    "COREDUMP_ENVIRON": "O11Y_TOKEN=secret\nHOME=/root",
                },
            ])
            machine.succeed(
                "systemctl start o11y-tmpl@bar.service", timeout=CMD_TIMEOUT
            )

            user_file = f"/var/log/journal/*/user-{USER_UID}.journal"
            wait_for_cmd(
                machine,
                f"test -S /run/user/{USER_UID}/bus && test -f {user_file}",
            )
            # Emulate tmpfiles' setgid journal dir, which the Nix sandbox
            # cannot create. Keep Alloy reading through systemd-journal.
            machine.succeed(
                f"chgrp systemd-journal {user_file}", timeout=CMD_TIMEOUT
            )
            # Real user services and transient scopes exercise user/<unit>
            # normalization and bounded user/session fallback.
            user_cases: list[tuple[str, bool, str, str]] = [
                ("o11y-emit-user", False, "user", "user/o11y-emit-user"),
                (
                    "o11y-user-tmpl@bar",
                    False,
                    "user-tmpl",
                    "user/o11y-user-tmpl@",
                ),
                (
                    "app-firefox@deadbeef01234567",
                    False,
                    "user-app",
                    "user/firefox",
                ),
                (
                    "app-niri-alacritty@abcd1234",
                    False,
                    "user-app-launcher",
                    "user/alacritty",
                ),
                (
                    r"app-gnome\x2dkeyring\x2dsecrets@autostart",
                    False,
                    "user-app-escaped",
                    r"user/gnome\x2dkeyring\x2dsecrets",
                ),
                (
                    "dbus-:1.2-org.gnome.Nautilus@0",
                    False,
                    "user-dbus",
                    "user/org.gnome.Nautilus",
                ),
                (
                    "tmux-spawn-49141147-58c5-4fb9-ac0a-9b73cfb1a2d2",
                    True,
                    "user-tmux",
                    "user/tmux",
                ),
                ("app-signal-17914", True, "user-app-scope", "user/signal"),
                (
                    "app-niri-alacritty-f3c0d3da",
                    True,
                    "user-app-scope-launcher",
                    "user/alacritty",
                ),
                ("run-r1234abcd", True, "user-unknown-scope", "user/session"),
            ]
            for unit_name, is_scope, tag, _ in user_cases:
                journal_emit(
                    machine,
                    unit_name,
                    [{"MESSAGE": f"o11y-user-entry-{tag}"}],
                    user=(USER, USER_UID),
                    scope=is_scope,
                )
            machine.succeed(
                f"journalctl --file {user_file} -o cat "
                "| grep -Fx 'o11y-user-entry-user'",
                timeout=CMD_TIMEOUT,
            )

            # Malformed multiline JSON stays verbatim; unlisted fields dropped.
            (row,) = vl_wait_rows(machine, f'{{service_name="{unit}"}} _msg:"o11y-second-line"')
            assert row["_stream"] == stream(unit), row
            assert row["_SYSTEMD_UNIT"] == f"{unit}.service", row
            assert row["_msg"] == malformed and "hello" not in row, row
            assert row["level"] == "warning", row
            assert "PRIORITY_KEYWORD" not in row, row
            assert "O11Y_UNLISTED" not in row, row
            assert "job" not in row, row
            assert "scope.name" not in row and "severity_number" not in row, row
            out = machine.succeed(
                "journalctl -o json --output-fields=MESSAGE O11Y_UNLISTED=should-drop",
                timeout=CMD_TIMEOUT,
            )
            received = int(json.loads(out)["__REALTIME_TIMESTAMP"])
            epoch = dt.datetime(1970, 1, 1, tzinfo=dt.timezone.utc)
            assert dt.datetime.fromisoformat(row["_time"]) == (
                epoch + dt.timedelta(microseconds=received)
            ), row

            (row,) = vl_wait_rows(machine, '_msg:="o11y-invalid-prio"')
            assert row["PRIORITY"] == "9" and "level" not in row, row

            (row,) = vl_wait_rows(machine, '_msg:="o11ylogsstdout"')
            assert row["_stream"] == stream(unit), row
            assert row["_TRANSPORT"] == "stdout", row
            assert row["level"] == "notice", row

            # JSON parsing: msg -> _msg, level normalized, fields unpacked,
            # journald/stream provenance preserved via "insert" merge.
            (row,) = vl_wait_rows(machine, '_msg:="o11y-json-ok"')
            assert row["_stream"] == stream(unit), row
            assert row["level"] == "warning", row
            assert row["build_id"] == "42", row
            assert row["_PID"] != "999999", row

            # Empty `level` skips to `lvl`, and canonical syslog `alert` passes through.
            (row,) = vl_wait_rows(machine, '_msg:="o11y-json-alert"')
            assert row["_stream"] == stream(unit), row
            assert row["level"] == "alert", row

            # Pino numeric level + duplicate child-logger module key.
            (row,) = vl_wait_rows(machine, '_msg:="o11y-pino-boom"')
            assert row["_stream"] == stream(unit), row
            assert row["level"] == "error", row
            assert row["module"] == "ws", row

            # Logfmt level extraction (stdout PRIORITY=6 overridden to error).
            (row,) = vl_wait_rows(machine, f'{{service_name="{unit}"}} _msg:"o11y-logfmt-err"')
            assert row["_stream"] == stream(unit), row
            assert row["level"] == "error", row
            assert row["_msg"] == logfmt_line, row

            # Allowlist keeps COREDUMP_EXE and drops COREDUMP_ENVIRON at Alloy.
            (row,) = vl_wait_rows(machine, '_msg:="o11y-fake-coredump"')
            assert row["COREDUMP_EXE"] == "/o11y/crashed", row
            assert "COREDUMP_ENVIRON" not in row, row

            (row,) = vl_wait_rows(machine, '_msg:="o11ylogstmpl bar"')
            assert row["_stream"] == stream("o11y-tmpl@"), row
            assert row["_SYSTEMD_UNIT"] == "o11y-tmpl@bar.service", row

            query = '_PID:=1 UNIT:="o11y-tmpl@bar.service"'
            pid1 = wait_for_value(lambda: vl_query(machine, query), query)
            assert {row["_stream"] for row in pid1} == {stream("systemd")}, pid1

            for unit_name, is_scope, tag, want_service in user_cases:
                (row,) = vl_wait_rows(machine, f'_msg:="o11y-user-entry-{tag}"')
                assert row["_stream"] == stream(want_service), (tag, row)
                suffix = ".scope" if is_scope else ".service"
                assert row["_SYSTEMD_USER_UNIT"] == f"{unit_name}{suffix}", row

            user_mgr_query = 'USER_UNIT:="o11y-emit-user.service"'
            user_mgr = wait_for_value(
                lambda: vl_query(machine, user_mgr_query), user_mgr_query
            )
            assert {row["_stream"] for row in user_mgr} == {
                stream("user/systemd")
            }, user_mgr

        with subtest("journal read bounds truncate huge fields and drop huge entries"):
            journal_emit(machine, "o11y-emit-edge", [
                {
                    "MESSAGE": {"repeat": "x", "count": MAX_FIELD + 4096},
                },
                {
                    "MESSAGE": "o11y-wide-drop",
                    **{f"O11Y_W{i}": {"repeat": "w", "count": MAX_FIELD}
                       for i in range(5)},
                },
                {"MESSAGE": "o11y-after-oversized"},
            ])
            vl_wait_rows(machine, '_msg:="o11y-after-oversized"')
            (cut,) = vl_query(
                machine, '{service_name="o11y-emit-edge"} _msg:~"^xxxxxxxx"'
            )
            assert cut["_msg"] == "x" * MAX_FIELD, len(cut["_msg"])
            assert vl_query(machine, '_msg:="o11y-wide-drop"') == []

            scrape = metrics_scrape(machine, ALLOY_URL)
            assert metric_sum(scrape, TRUNCATED) == 1
            assert metric_sum(scrape, SKIPPED, 'error="entry_too_large"') == 1

        with subtest("logs-only Alloy drops capabilities and stops before VL"):
            machine.succeed(
                "grep -qx 'CapBnd:[[:space:]]*0*' "
                "/proc/$(systemctl show -p MainPID --value alloy)/status",
                timeout=CMD_TIMEOUT,
            )
            out = machine.succeed(
                "systemctl show alloy -p After -p Requires -p BindsTo -p PartOf",
                timeout=CMD_TIMEOUT,
            )
            deps = dict(line.split("=", 1) for line in out.splitlines())
            assert "victorialogs.service" in deps["After"].split(), deps
            for kind in ("Requires", "BindsTo", "PartOf"):
                assert "victorialogs.service" not in deps[kind].split(), deps
            wait_for_http(machine, f"{VM_URL}/ping")
            wait_for_vm_labels(
                machine,
                'otelcol_exporter_sent_log_records_total{job="alloy"} > 0',
            )

        with subtest("clean restart resumes from the journal cursor"):
            machine.succeed("systemctl stop alloy", timeout=CMD_TIMEOUT)
            journal_emit(machine, "o11y-emit-stopped", [
                {"MESSAGE": "o11y-logged-while-stopped"},
            ])
            machine.succeed(
                "systemctl start --no-block alloy", timeout=CMD_TIMEOUT
            )
            vl_wait_rows(machine, '_msg:="o11y-logged-while-stopped"')
            rows = vl_query(
                machine,
                '_msg:in("o11y-after-oversized","o11y-logged-while-stopped")',
            )
            msgs = sorted(row["_msg"] for row in rows)
            assert msgs == [
                "o11y-after-oversized",
                "o11y-logged-while-stopped",
            ], msgs
    except Exception:
        dump_evidence(EVIDENCE)
        raise
  '';
}
