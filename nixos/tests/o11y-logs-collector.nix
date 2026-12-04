# Exercise local journald -> Alloy -> VictoriaLogs in one NixOS container.
#
# System, template, PID 1, and per-user entries exercise journal transforms;
# a fake coredump entry checks that `COREDUMP_ENVIRON` is dropped. Oversized
# entries exercise both read-time and serialized-line bounds. A clean Alloy
# restart must resume without losing or replaying entries.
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
                  O11Y_MARK = "tmpl-%i";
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
    DROPPED = "loki_process_dropped_lines_total"

    # Query the marker field so unrelated journal messages stay out of scope.
    def mark(value: str) -> str:
        return f"O11Y_MARK:={json.dumps(value)}"

    def stream(service: str) -> str:
        return f'{{host_name="machine",service_name={json.dumps(service)}}}'

    EVIDENCE = [(machine, [
        "systemctl status alloy victorialogs --no-pager | head -n 40",
        "journalctl --no-pager -o cat -u alloy | tail -n 40",
        "journalctl --no-pager -o cat -u victorialogs | tail -n 30",
        f"{CURL} {ALLOY_URL}/metrics | grep -E '^loki_'",
        "ls -la /var/log/journal/*/",
    ])]

    try:
        machine.start()
        wait_for_http(machine, f"{VL_URL}/health")
        wait_for_http(machine, f"{ALLOY_URL}/-/ready")

        with subtest("system, template, and user journals reach VictoriaLogs"):
            unit = f"user-{USER_UID}"
            msg = '{"hello":"world"}\nsecond line'
            journal_emit(machine, unit, [
                {
                    "MESSAGE": msg,
                    "PRIORITY": "4",
                    "PRIORITY_KEYWORD": "emerg",
                    "O11Y_MARK": "sys",
                },
                {
                    "MESSAGE": "invalid priority",
                    "PRIORITY": "9",
                    "O11Y_MARK": "invalid",
                },
                {"stdout": "<5>o11ylogsstdout"},
                {
                    "MESSAGE": "fake coredump",
                    "O11Y_MARK": "coredump",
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
                    [{"MESSAGE": f"user entry {tag}", "O11Y_MARK": tag}],
                    user=(USER, USER_UID),
                    scope=is_scope,
                )
            machine.succeed(
                f"journalctl --file {user_file} -o cat O11Y_MARK=user "
                "| grep -Fx 'user entry user'",
                timeout=CMD_TIMEOUT,
            )

            (row,) = vl_wait_rows(machine, mark("sys"))
            assert row["_stream"] == stream(unit), row
            assert row["_SYSTEMD_UNIT"] == f"{unit}.service", row
            assert row["_msg"] == msg and "hello" not in row, row
            assert row["level"] == "warning", row
            assert row["PRIORITY_KEYWORD"] == "emerg", row
            out = machine.succeed(
                "journalctl -o json --output-fields=MESSAGE O11Y_MARK=sys",
                timeout=CMD_TIMEOUT,
            )
            received = int(json.loads(out)["__REALTIME_TIMESTAMP"])
            epoch = dt.datetime(1970, 1, 1, tzinfo=dt.timezone.utc)
            assert dt.datetime.fromisoformat(row["_time"]) == (
                epoch + dt.timedelta(microseconds=received)
            ), row
            (row,) = vl_wait_rows(machine, mark("invalid"))
            assert row["PRIORITY"] == "9" and "level" not in row, row

            (row,) = vl_wait_rows(machine, '_msg:="o11ylogsstdout"')
            assert row["_stream"] == stream(unit), row
            assert row["_TRANSPORT"] == "stdout", row
            assert row["level"] == "notice", row

            # The push URL's `ignore_fields` drops the crashed process's env.
            (row,) = vl_wait_rows(machine, mark("coredump"))
            assert row["COREDUMP_EXE"] == "/o11y/crashed", row
            assert "COREDUMP_ENVIRON" not in row, row

            (row,) = vl_wait_rows(machine, mark("tmpl-bar"))
            assert row["_stream"] == stream("o11y-tmpl@"), row
            assert row["_SYSTEMD_UNIT"] == "o11y-tmpl@bar.service", row

            query = '_PID:=1 UNIT:="o11y-tmpl@bar.service"'
            pid1 = wait_for_value(lambda: vl_query(machine, query), query)
            assert {row["_stream"] for row in pid1} == {stream("systemd")}, pid1

            for unit_name, is_scope, tag, want_service in user_cases:
                (row,) = vl_wait_rows(machine, mark(tag))
                assert row["_stream"] == stream(want_service), (tag, row)
                suffix = ".scope" if is_scope else ".service"
                assert row["_SYSTEMD_USER_UNIT"] == f"{unit_name}{suffix}", row
                assert row["_msg"] == f"user entry {tag}", row

            user_mgr_query = 'USER_UNIT:="o11y-emit-user.service"'
            user_mgr = wait_for_value(
                lambda: vl_query(machine, user_mgr_query), user_mgr_query
            )
            assert {row["_stream"] for row in user_mgr} == {
                stream("user/systemd")
            }, user_mgr

        with subtest("journal and serialized-line bounds keep logs flowing"):
            journal_emit(machine, "o11y-emit-edge", [
                {
                    "MESSAGE": "large custom field",
                    "O11Y_MARK": "truncate",
                    "O11Y_BIG": {"repeat": "x", "count": MAX_FIELD + 4096},
                },
                {
                    # A near-limit message still goes through intact.
                    "MESSAGE": {"repeat": "y", "count": MAX_FIELD},
                    "O11Y_MARK": "large-msg",
                },
                {
                    "O11Y_MARK": "wide",
                    **{f"O11Y_W{i}": {"repeat": "w", "count": MAX_FIELD}
                       for i in range(5)},
                },
                {
                    # Small as journal data, >1 MiB after JSON escaping.
                    "O11Y_MARK": "escaped",
                    "O11Y_ESC": {"repeat": "\u0001", "count": 200_000},
                },
                {"MESSAGE": "after oversized entries", "O11Y_MARK": "before"},
            ])
            vl_wait_rows(machine, mark("before"))
            rows = vl_query(
                machine, "O11Y_MARK:in(truncate,large-msg,wide,escaped)"
            )
            marks = sorted(row["O11Y_MARK"] for row in rows)
            assert marks == ["large-msg", "truncate"], marks
            large, cut = sorted(rows, key=lambda row: row["O11Y_MARK"])
            truncated = cut["O11Y_BIG"]
            assert truncated == "x" * MAX_FIELD, len(truncated)
            message = large["_msg"]
            assert message == "y" * MAX_FIELD, len(message)

            scrape = metrics_scrape(machine, ALLOY_URL)
            assert metric_sum(scrape, TRUNCATED) == 1
            assert metric_sum(scrape, SKIPPED, 'error="entry_too_large"') == 1
            assert metric_sum(scrape, DROPPED, 'reason="too_long"') == 1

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
            wait_for_vm_labels(
                machine, 'loki_write_sent_entries_total{job="alloy"} > 0'
            )

        with subtest("clean restart resumes from the journal cursor"):
            machine.succeed("systemctl stop alloy", timeout=CMD_TIMEOUT)
            journal_emit(machine, "o11y-emit-stopped", [
                {"MESSAGE": "logged while stopped", "O11Y_MARK": "down"},
            ])
            machine.succeed(
                "systemctl start --no-block alloy", timeout=CMD_TIMEOUT
            )
            vl_wait_rows(machine, mark("down"))
            rows = vl_query(machine, "O11Y_MARK:in(before,down)")
            marks = sorted(row["O11Y_MARK"] for row in rows)
            assert marks == ["before", "down"], marks
    except Exception:
        dump_evidence(EVIDENCE)
        raise
  '';
}
