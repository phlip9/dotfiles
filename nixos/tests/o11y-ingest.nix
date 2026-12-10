# Exercise the three HTTPS ingest routes across two NixOS containers.
#
#   collector (vmagent, profilecli, Alloy) -> nginx -> VM, Pyroscope, VL
#   server (local Alloy) -------------------------------> VL over loopback
#
# Real clients exercise TLS, auth, and readback. Crafted writes cover pinned
# identities and tenants, the read/write boundary, and payload limits.
# see: nixos/mods/o11y/server/ingest.nix
let
  # The auth username sets the stored instance label.
  passwords = {
    collector = "collector-test-password-0123456789";
    collector2 = "collector2-test-password-0123456789";
    # Pass basic auth to exercise username validation.
    "evil&extra_label=job=pwned" = "evil-test-password-0123456789";
  };

  # Profile labels and a known stack frame for readback.
  service = "o11y-ingest-test";
  profileType = "process_cpu:cpu:nanoseconds:cpu:nanoseconds";
  hotFn = "main.slowFunction";

in
{
  name = "o11y-ingest";

  globalTimeout = 300;

  extraPythonPackages = ps: [
    ps.python-snappy
    ps.zstandard
  ];

  defaults =
    { phlipPkgs, ... }:
    {
      # Both ends emit journal entries under real systemd units.
      environment.systemPackages = [
        (phlipPkgs.writeTypedPython3Bin "journal-emit" { } (./lib/journal-emit.py))
      ];
    };

  containers.server =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      ingestLib = import ./lib/o11y-ingest.nix { inherit pkgs; };
      tls = ingestLib.tlsCert "server";

      # Match the newline in production sops secret files.
      secret = name: text: pkgs.writeText name "${text}\n";
    in
    {
      imports = [ ./lib/victoriametrics.nix ];

      environment.systemPackages = [
        pkgs.curl
      ];

      services.phlip9-o11y.server = {
        enable = true;
        retentionPeriod = "1d";
        grafana = {
          adminPasswordFile = secret "gf-admin-pwd" "gf-admin-testpwd";
          secretKeyFile = secret "gf-secret-key" "test-secret-key-0123456789";
          secretsManagerKeyFile = secret "gf-sm-key" "test-sm-key-0123456789";
        };
        profiling.enable = true;
        logs = {
          enable = true;
          # Free space is the build host's.
          minFreeDiskSpace = "64MiB";
        };
        ingest = {
          enable = true;
          vhost = "server";
          htpasswdFile = "/etc/o11y-ingest/htpasswd";
        };
      };

      # sauna's topology: the server's own Alloy ships its journal over
      # loopback (`host_name=server`) next to remote pushes.
      services.phlip9-o11y.collector = {
        enable = true;
        logs.enable = true;
      };
      services.prometheus.exporters.node.enable = lib.mkForce false;
      services.prometheus.exporters.nginx.enable = lib.mkForce false;

      services.grafana.enable = lib.mkForce false;
      services.openssh.enable = lib.mkForce false;

      # Skip the disk usage scan so it can't delay multi-user.target.
      systemd.services.pyroscope-du.enable = lib.mkForce false;
      systemd.timers.pyroscope-du.enable = lib.mkForce false;

      # Set a lower vhost body limit to exercise the ingest override.
      # see: nixos/mods/o11y/server/ingest.nix
      services.nginx = {
        enable = true;
        recommendedProxySettings = true;
        virtualHosts.server = {
          onlySSL = true;
          sslCertificate = "${tls}/cert.pem";
          sslCertificateKey = "${tls}/key.pem";
          extraConfig = ''
            client_max_body_size 256k;
          '';
        };
      };
      networking.firewall.allowedTCPPorts = [ 443 ];

      # Bring ingress up after the remote collector has tried to ship a log.
      systemd.services.nginx.wantedBy = lib.mkForce [ ];

      # Match the permissions of the production htpasswd secret.
      # see: nixos/sauna/default.nix
      environment.etc."o11y-ingest/htpasswd" = {
        source = ingestLib.htpasswd passwords;
        mode = "0400";
        user = config.services.nginx.user;
        group = config.services.nginx.group;
      };
    };

  containers.collector =
    {
      containers,
      lib,
      pkgs,
      ...
    }:
    let
      ingestLib = import ./lib/o11y-ingest.nix { inherit pkgs; };
      tls = ingestLib.tlsCert "server";
    in
    {
      imports = [ ./lib/victoriametrics.nix ];

      environment.systemPackages = [
        pkgs.curl
        # Use profilecli from the server's Pyroscope build.
        containers.server.services.pyroscope.package
      ];

      # Copy only the Go CPU profile from Pyroscope's test data.
      environment.etc."o11y-test/cpu.pb.gz".source =
        pkgs.runCommand "pyroscope-cpu.pb.gz" { }
          ''
            cp ${pkgs.pyroscope.src}/pkg/og/convert/pprof/testdata/cpu.pb.gz $out
          '';

      security.pki.certificateFiles = [ "${tls}/cert.pem" ];

      services.phlip9-o11y.collector = {
        enable = true;
        # Remote Alloy journal shipping (no profiling: needs eBPF).
        logs = {
          enable = true;
          batchWait = "250ms";
        };
        remote = {
          url = "https://server/o11y";
          passwordFile = "/etc/o11y-ingest/password";
        };

        # Send an explicit instance label to test server-side replacement.
        scrapeConfigs.spoof = {
          static_configs = [
            {
              targets = [ "127.0.0.1:8429" ];
              labels.instance = "spoofed";
            }
          ];
          metric_relabel_configs = [
            {
              source_labels = [ "__name__" ];
              regex = "vm_app_version";
              action = "keep";
            }
          ];
        };
      };

      services.prometheus.exporters.node.enable = lib.mkForce false;
      services.openssh.enable = lib.mkForce false;

      services.vmagent.prometheusConfig.global.scrape_interval = "1s";

      # Match a root-only sops secret, including its trailing newline.
      environment.etc."o11y-ingest/password" = {
        text = "${passwords.collector}\n";
        mode = "0400";
      };
    };

  testScript = ''
    import json
    from pathlib import Path
    import shlex
    import struct
    import tempfile
    import time

    import snappy
    import zstandard

    from testlib import (
        CMD_TIMEOUT,
        CURL,
        UP_TIMEOUT,
        WAIT_TIMEOUT,
        batch_requests,
        dump_evidence,
        wait_fast,
        wait_for_cmd,
        wait_for_http,
    )
    from testlib.o11y import (
        ALLOY_URL,
        PYRO_URL,
        VL_URL,
        VM_URL,
        journal_emit,
        pyro_fn_names,
        pyro_window,
        vl_query,
        vl_tenants,
        vl_wait_rows,
        vm_labels,
        wait_for_vm_labels,
    )

    BASE = "https://server"
    INGEST = f"{BASE}/o11y"
    WRITE = f"{INGEST}/metrics/api/v1/write"
    PUSH = f"{INGEST}/profiles/push.v1.PusherService/Push"
    LOGS = f"{INGEST}/logs/insert/opentelemetry/v1/logs"
    PROTOBUF = "Content-Type: application/x-protobuf"
    SNAPPY = "Content-Encoding: snappy"
    ZSTD = "Content-Encoding: zstd"
    PASSWORDS = json.loads(${builtins.toJSON (builtins.toJSON passwords)})
    COLLECTOR = ("collector", PASSWORDS["collector"])
    COLLECTOR2 = ("collector2", PASSWORDS["collector2"])
    BAD_PASSWORD = ("collector", "wrong")
    INVALID_USER = "evil&extra_label=job=pwned"

    EVIDENCE = [
        (server, [
            "ss -Hltunp",
            "journalctl --no-pager -o cat -u nginx | tail -n 40",
            "tail -n 30 /var/log/nginx/access.log",
            "journalctl --no-pager -o cat -u victoriametrics | tail -n 20",
            "journalctl --no-pager -o cat -u pyroscope | tail -n 20",
            "journalctl --no-pager -o cat -u victorialogs | tail -n 20",
            "journalctl --no-pager -o cat -u alloy | tail -n 20",
        ]),
        (collector, [
            "journalctl --no-pager -o cat -u vmagent | tail -n 40",
            "journalctl --no-pager -o cat -u alloy | tail -n 40",
            f"{CURL} {ALLOY_URL}/metrics | grep -E '^(otelcol_exporter_|http_client_)'",
        ]),
    ]

    # Shared protobuf wire primitives for the two crafted push fixtures.
    def varint(num: int) -> bytes:
        out = bytearray()
        while num >= 0x80:
            out.append((num & 0x7F) | 0x80)
            num >>= 7
        out.append(num)
        return bytes(out)

    def proto_field(field: int, data: bytes) -> bytes:
        return varint(field << 3 | 2) + varint(len(data)) + data

    # Remote write v1: one sample, preserving repeated label names.
    def write_request(name: str, *labels: tuple[str, str]) -> bytes:
        sample = b"\x09" + struct.pack("<d", 1.0)
        sample += b"\x10" + varint(time.time_ns() // 1_000_000)
        series = b"".join(
            proto_field(
                1, proto_field(1, key.encode()) + proto_field(2, value.encode())
            )
            for key, value in (("__name__", name), *labels)
        )
        return snappy.compress(proto_field(1, series + proto_field(2, sample)))

    # OTLP ExportLogsServiceRequest: one ResourceLogs -> ScopeLogs -> LogRecord.
    def otlp_kv(key: str, value: str) -> bytes:
        any_str = proto_field(1, value.encode())
        return proto_field(1, key.encode()) + proto_field(2, any_str)

    def otlp_request(
        mark: str, *,
        resource_attrs: dict[str, str] | None = None,
        record_attrs: dict[str, str] | None = None,
    ) -> bytes:
        ts = b"\x09" + struct.pack("<Q", time.time_ns())
        body = proto_field(5, proto_field(1, f"ingest {mark}".encode()))
        attrs = {"service_name": "crafted", "o11y_mark": mark, **(record_attrs or {})}
        rec = ts + body + b"".join(
            proto_field(6, otlp_kv(k, v)) for k, v in attrs.items()
        )
        scope_logs = proto_field(2, rec)
        res = b"".join(
            proto_field(1, otlp_kv(k, v))
            for k, v in (resource_attrs or {}).items()
        )
        res_logs = (proto_field(1, res) if res else b"") + proto_field(
            2, scope_logs
        )
        return zstandard.ZstdCompressor().compress(proto_field(1, res_logs))

    # Send a fixture from the collector. Keep HTTP status even if nginx
    # stops reading the body as soon as it rejects an oversized upload.
    def post(
        url: str, body: bytes | None = None, *,
        auth: tuple[str, str] | None = COLLECTOR,
        headers: tuple[str, ...] = (PROTOBUF, SNAPPY),
        body_file: str = "/tmp/ingest-body",
    ) -> str:
        if body is not None:
            with tempfile.TemporaryDirectory() as tmp:
                fixture = Path(tmp) / "body"
                fixture.write_bytes(body)
                collector.copy_from_host(str(fixture), body_file)
        args = ["-u", ":".join(auth)] if auth is not None else []
        for header in headers:
            args.extend(["-H", header])
        args.extend(["--data-binary", f"@{body_file}", url])
        _, out = collector.execute(
            f"{CURL} -o /dev/null -w '\\n%{{http_code}}' {shlex.join(args)}",
            timeout=CMD_TIMEOUT,
        )
        status = out.splitlines()[-1] if out else ""
        assert len(status) == 3 and status.isdigit(), (url, out)
        assert status != "000", (url, out)
        return status

    # Check the e2e stream and line here. Journal transforms are exercised
    # in detail by o11y-logs-collector.nix.
    def assert_log(row: dict, host: str, service: str, mark: str) -> None:
        assert row["_stream"] == (
            f'{{host_name="{host}",service_name="{service}"}}'
        ), (mark, row.keys(), row["_stream"])
        assert row["_msg"] == f"ingest {mark}", row["_msg"]

    try:
        start_all()
        wait_for_http(server, f"{VL_URL}/health")
        wait_for_http(collector, f"{ALLOY_URL}/-/ready")

        with subtest("remote Alloy starts and tries to ship before ingress"):
            running = "systemctl show -p InvocationID -p ActiveState alloy"
            invocation = collector.succeed(running, timeout=CMD_TIMEOUT)
            assert "ActiveState=active" in invocation, invocation
            journal_emit(collector, "o11y-remote", [{
                "MESSAGE": '{"msg":"ingest remote","level":"warning","req_id":"r1"}',
                "COREDUMP_ENVIRON": "O11Y_TOKEN=secret",
            }])
            journal_emit(server, "o11y-local", [{
                "MESSAGE": "ingest local",
            }])
            # Wait until Alloy has tried at least one push before nginx starts.
            wait_for_cmd(
                collector,
                f"{CURL} -f {ALLOY_URL}/metrics "
                "| awk '/^http_client_request_duration_seconds_count.*otelcol\\.exporter\\.otlphttp\\.remote/ && $NF > 0 {ok=1} "
                "END {exit !ok}'",
            )
            server.succeed("systemctl start nginx", timeout=UP_TIMEOUT)
            # Wait over HTTPS from collector: `nginx -t` briefly listens on :443
            # in ExecStartPre, and nginx binds 0.0.0.0:443 / [::]:443 before
            # forking workers that accept TLS.
            wait_for_http(collector, f"{INGEST}/", status=404)

        with subtest("HTTPS ingest permits only the write routes and POST"):
            checks = [
                (f"{INGEST}/metrics/api/v1/query?query=up", "GET", "404"),
                (f"{INGEST}/profiles/ingest", "POST", "404"),
                (f"{INGEST}/logs/insert/jsonline", "POST", "404"),
                (f"{INGEST}/logs/insert/loki/api/v1/push", "POST", "404"),
                (f"{INGEST}/logs/select/logsql/query", "GET", "404"),
                (f"{BASE}/insert/opentelemetry/v1/logs", "POST", "404"),
                (WRITE, "GET", "403"),
                (PUSH, "GET", "403"),
                (LOGS, "GET", "403"),
            ]
            statuses = batch_requests(
                collector, [(url, method) for url, method, _ in checks],
                auth=COLLECTOR,
            )
            for (url, method, want), got in zip(checks, statuses):
                assert got == want, (url, method, got, want)

        with subtest("remote write authenticates and pins the instance label"):
            wait_for_http(server, f"{VM_URL}/ping")
            fixture = write_request(
                "o11y_test_first", ("instance", "spoof"), ("instance", "dup")
            )
            assert post(
                f"{WRITE}?extra_label=job=spoof&get_vm_proto_version=1", fixture
            ) == "204"
            second = write_request(
                "o11y_test_second", ("instance", "collector")
            )
            assert post(WRITE, second, auth=COLLECTOR2) == "204"
            denied = write_request("o11y_test_denied")
            assert post(WRITE, denied, auth=BAD_PASSWORD) == "401"
            invalid = (INVALID_USER, PASSWORDS[INVALID_USER])
            assert post(WRITE, denied, auth=invalid) == "403"
            assert post(WRITE, write_request("o11y_test_after")) == "204"

            wait_for_vm_labels(server, "o11y_test_after", flush_each=False)
            got = vm_labels(server, '{__name__=~"o11y_test_.*"}', flush=False)
            assert sorted(got, key=lambda row: row["__name__"]) == [
                {"__name__": "o11y_test_after", "instance": "collector"},
                {"__name__": "o11y_test_first", "instance": "collector"},
                {"__name__": "o11y_test_second", "instance": "collector2"},
            ], got

        with subtest("OTLP ingest pins host, stream fields, and tenant"):
            first = otlp_request(
                "res", resource_attrs={"host_name": "spoof"},
            )
            headers = (
                PROTOBUF, ZSTD,
                "VL-Extra-Fields: host_name=spoof",
                "AccountID: 7", "ProjectID: 9",
            )
            assert post(
                f"{LOGS}?extra_fields=host_name=spoof", first, headers=headers,
            ) == "200"
            assert post(
                LOGS,
                otlp_request("rec", record_attrs={"host_name": "collector"}),
                auth=COLLECTOR2,
                headers=(PROTOBUF, ZSTD),
            ) == "200"

            assert post(LOGS, otlp_request("denied"), auth=None, headers=(PROTOBUF, ZSTD)) == "401"
            # Rollout probe (RUNBOOKS.md): empty zstd-compressed OTLP protobuf
            # decodes to 0 rows while checking route + auth + decode.
            empty_zstd = zstandard.ZstdCompressor().compress(b"")
            assert post(LOGS, empty_zstd, headers=(PROTOBUF, ZSTD)) == "200"
            # Form params and OTLP JSON are outside Alloy's wire contract.
            for content_type in (
                "application/x-www-form-urlencoded", "application/json"
            ):
                (status,) = batch_requests(
                    collector, [(LOGS, "POST")], auth=COLLECTOR,
                    data="host_name=spoof",
                    headers=[f"Content-Type: {content_type}"],
                )
                assert status == "415", (content_type, status)
            bad_encoding = otlp_request("bad-encoding")
            assert post(LOGS, bad_encoding, headers=(PROTOBUF,)) == "415"

            expected = {"res": "collector", "rec": "collector2"}
            rows = vl_wait_rows(
                server, "o11y_mark:in(res,rec,denied,bad-encoding)",
                n=len(expected),
            )
            marks = sorted(row["o11y_mark"] for row in rows)
            assert marks == sorted(expected), marks
            for row in rows:
                mark = row["o11y_mark"]
                assert_log(row, expected[mark], "crafted", mark)
            tenants = vl_tenants(server)
            assert tenants == [(0, 0)], tenants

        with subtest("ingest enforces wire and decoded size limits"):
            collector.succeed(
                "truncate -s 15M /tmp/under && truncate -s 17M /tmp/over "
                "&& truncate -s 3M /tmp/log-over",
                timeout=CMD_TIMEOUT,
            )
            # 15 MiB clears nginx and reaches VictoriaMetrics' Snappy decoder.
            assert post(WRITE, body_file="/tmp/under") == "400"
            assert post(WRITE, body_file="/tmp/over") == "413"
            assert post(LOGS, body_file="/tmp/log-over", headers=(PROTOBUF, ZSTD)) == "413"
            # Valid zstd body: tiny on the wire, >4 MiB after decoding.
            big = otlp_request(
                "decode-limit", record_attrs={"BIG": "x" * (5 * 1024**2)}
            )
            assert post(LOGS, big, headers=(PROTOBUF, ZSTD)) == "400"
            assert vl_query(server, 'o11y_mark:="decode-limit"') == []

        with subtest("profilecli writes a profile over HTTPS with auth"):
            assert batch_requests(
                collector, [(PUSH, "POST")], auth=BAD_PASSWORD
            ) == ["401"]
            wait_for_http(server, f"{PYRO_URL}/ready")
            push_ms = time.time_ns() // 1_000_000
            collector.succeed(
                f"PROFILECLI_PASSWORD={shlex.quote(PASSWORDS['collector'])} "
                f"profilecli upload --url {INGEST}/profiles "
                "--username collector --override-timestamp "
                "--extra-labels service_name=${service} "
                "/etc/o11y-test/cpu.pb.gz",
                timeout=CMD_TIMEOUT,
            )
            window = pyro_window(push_ms, before_ms=60_000, after_ms=600_000)
            last_fns: list[set[str]] = [set()]

            def has_hot_fn() -> bool:
                last_fns[0] = pyro_fn_names(
                    server, "${profileType}", '{service_name="${service}"}',
                    window=window, retry_timeout=WAIT_TIMEOUT,
                )
                return "${hotFn}" in last_fns[0]

            try:
                wait_fast(has_hot_fn, "profile stack containing ${hotFn}")
            except Exception:
                print(f"last profile functions: {sorted(last_fns[0])}")
                raise

        with subtest("vmagent replaces the instance label on real scrapes"):
            query = 'vm_app_version{job="spoof"}'
            labels = wait_for_vm_labels(server, query)
            assert [row["instance"] for row in labels] == ["collector"], labels

        with subtest("remote Alloy catches up while local Alloy ships directly"):
            # Let the retry backoff elapse during the other ingest checks.
            (row,) = vl_wait_rows(server, '_msg:="ingest remote"')
            assert_log(row, "collector", "o11y-remote", "remote")
            assert row["level"] == "warning", row
            assert row["req_id"] == "r1", row
            assert "COREDUMP_ENVIRON" not in row, row.keys()
            (row,) = vl_wait_rows(server, '_msg:="ingest local"')
            assert_log(row, "server", "o11y-local", "local")
            assert collector.succeed(running, timeout=CMD_TIMEOUT) == invocation
    except Exception:
        dump_evidence(EVIDENCE)
        raise
  '';
}
