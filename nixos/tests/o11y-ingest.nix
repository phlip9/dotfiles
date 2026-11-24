# Exercise o11y ingest across two NixOS containers over HTTPS.
#
#   collector (vmagent, profilecli, Alloy journal, curl)
#     -> server (nginx /o11y) -> VictoriaMetrics, Pyroscope, VictoriaLogs
#   server's own Alloy (journal) -> VictoriaLogs (loopback)
#
# - Metrics: vmagent zstd writes over HTTP/1.1 and auth-derived instance labels.
# - Ingress: password handling, auth failures, POST-only routes, and body limit.
# - Profiles: authenticated profilecli push over HTTP/2 and Pyroscope readback.
# - Logs: the remote Alloy's entries get `host_name` = its auth username, the
#   server's own get its hostname, both in tenant 0:0; hand-built Loki pushes
#   w/ valid credentials can't change host, streams, tenant, or VL params via
#   args, headers, labels, JSON fields, or metadata; wire format, path,
#   method, and body limits; remote Alloy starts + recovers w/o the server.
#
# Use fixture credentials and a self-signed cert for offline HTTPS.
# Alloy's eBPF collector runs in a separate VM test.
# see: nixos/tests/o11y-profiling-ebpf.nix
{ nixosConfigs, ... }:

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

  # Remote log batch wait: short so log checks don't wait out the 15s
  # remote default; production keeps the per-mode defaults.
  # see: nixos/mods/o11y/collector/logs.nix
  logsBatchWait = "250ms";
  prodLogs =
    host: nixosConfigs.${host}.config.services.phlip9-o11y.collector.logs;
in
{
  # In an attr: module args aren't available to the module's shape.
  name =
    assert (prodLogs "sauna").batchWait == "1s";
    assert (prodLogs "phlipdesk").batchWait == "15s";
    "o11y-ingest";

  globalTimeout = 300;

  containers.server =
    {
      config,
      lib,
      phlipPkgs,
      pkgs,
      ...
    }:
    let
      ingestLib = import ./lib/o11y-ingest.nix { inherit pkgs; };
      tls = ingestLib.tlsCert "server";
      emit = phlipPkgs.writeTypedPython3Bin "journal-emit" { } (
        ./lib/journal-emit.py
      );

      # Match the newline in production sops secret files.
      secret = name: text: pkgs.writeText name "${text}\n";
    in
    {
      imports = [ ./lib/victoriametrics.nix ];

      environment.systemPackages = [
        pkgs.curl
        pkgs.jq
        emit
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
      phlipPkgs,
      pkgs,
      ...
    }:
    let
      ingestLib = import ./lib/o11y-ingest.nix { inherit pkgs; };
      tls = ingestLib.tlsCert "server";
      emit = phlipPkgs.writeTypedPython3Bin "journal-emit" { } (
        ./lib/journal-emit.py
      );
    in
    {
      imports = [ ./lib/victoriametrics.nix ];

      environment.systemPackages = [
        pkgs.curl
        pkgs.jq
        # Use profilecli from the server's Pyroscope build.
        containers.server.services.pyroscope.package
        emit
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
          batchWait = logsBatchWait;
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
    import base64
    import calendar
    import collections
    import dataclasses
    import gzip
    import json
    import shlex
    import struct
    import time

    from testlib import (
        CMD_TIMEOUT,
        CURL,
        UP_TIMEOUT,
        Machine,
        batch_requests,
        dump_evidence,
        wait_fast,
        wait_for_cmd,
        wait_for_http,
        wait_for_port,
        wait_for_value,
    )
    from testlib.o11y import (
        ALLOY_URL,
        PYRO_URL,
        VL_URL,
        VMAGENT_URL,
        metric_sum,
        metrics_scrape,
        pyro_fn_names,
        pyro_label_values,
        pyro_window,
        vl_query,
        vl_tenants,
        vl_wait_rows,
        vm_labels,
        wait_for_vm_labels,
    )

    INGEST = "https://server/o11y"
    WRITE = f"{INGEST}/metrics/api/v1/write"
    PUSH = f"{INGEST}/profiles/push.v1.PusherService/Push"
    LOGS = f"{INGEST}/logs/insert/loki/api/v1/push"
    # Alloy `loki.write`'s exact wire format, the only one accepted.
    LOKI_HEADERS = (
        "Content-Type: application/x-protobuf",
        "Content-Encoding: snappy",
    )
    EMIT = "/run/current-system/sw/bin/journal-emit"

    PASSWORDS = json.loads(${builtins.toJSON (builtins.toJSON passwords)})
    EVIL = "evil&extra_label=job=pwned"
    SERVICE = "${service}"
    PROFILE_TYPE = "${profileType}"
    HOT_FN = "${hotFn}"
    SELECTOR = f'{{service_name="{SERVICE}"}}'

    EVIDENCE = [
        (server, [
            "journalctl --no-pager -o cat -u nginx | tail -n 60",
            "tail -n 60 /var/log/nginx/access.log",
            "journalctl --no-pager -o cat -u victoriametrics | tail -n 30",
            "journalctl --no-pager -o cat -u pyroscope | tail -n 30",
            "journalctl --no-pager -o cat -u victorialogs | tail -n 30",
            "journalctl --no-pager -o cat -u alloy | tail -n 30",
        ]),
        (collector, [
            "journalctl --no-pager -o cat -u vmagent | tail -n 60",
            f"{CURL} {VMAGENT_URL}/metrics "
            "| grep -E '^vmagent_remotewrite_'",
            "journalctl --no-pager -o cat -u alloy | tail -n 60",
            f"{CURL} {ALLOY_URL}/metrics | grep -E '^loki_write_'",
        ]),
    ]

    # --- Remote write v1 fixtures --- #

    # Encode a protobuf varint as 7-bit chunks with continuation bits.
    def varint(num: int) -> bytes:
        out = bytearray()
        while num >= 0x80:
            out.append(num & 0x7F | 0x80)
            num >>= 7
        out.append(num)
        return bytes(out)

    # Encode a length-delimited protobuf field.
    def proto_field(field: int, data: bytes) -> bytes:
        return varint(field << 3 | 2) + varint(len(data)) + data

    # Encode one Snappy literal element (tag + data).
    def snappy_lit(data: bytes) -> bytes:
        size = len(data) - 1
        if size < 60:
            tag = bytes([size << 2])
        else:
            nbytes = (size.bit_length() + 7) // 8
            tag = bytes([(59 + nbytes) << 2]) + size.to_bytes(nbytes, "little")
        return tag + data

    # Encode a Snappy block as its uncompressed length and one literal.
    def snappy_literal(data: bytes) -> bytes:
        return varint(len(data)) + snappy_lit(data)

    # Snappy block decoding to `head`, `fill` more copies of head's last
    # byte, then `tail`. The run is back-references (3 B per 64 B), so a big
    # decoded size stays small on the wire.
    def snappy_fill(head: bytes, fill: int, tail: bytes) -> bytes:
        copies = bytearray()
        left = fill
        while left:
            run = min(64, left)
            copies += bytes([(run - 1) << 2 | 2, 1, 0])
            left -= run
        total = len(head) + fill + len(tail)
        return varint(total) + snappy_lit(head) + copies + snappy_lit(tail)

    # Encode one current sample per series and preserve duplicate label names.
    def write_request(series: list[list[tuple[str, str]]]) -> bytes:
        now_ms = int(time.time() * 1000)
        sample = (
            varint(1 << 3 | 1) + struct.pack("<d", 1.0)
            + varint(2 << 3) + varint(now_ms)
        )
        body = b""
        for labels in series:
            ts = b"".join(
                proto_field(1, proto_field(1, name.encode())
                            + proto_field(2, value.encode()))
                for name, value in labels
            )
            body += proto_field(1, ts + proto_field(2, sample))
        return snappy_literal(body)

    # --- Loki push fixtures --- #

    PUSH_SERVICE = "o11y-push"
    PUSH_LABELS = f'{{service_name="{PUSH_SERVICE}",job="push"}}'
    # Every pushed row's exact stored field set (VL flattens O11Y_NESTED).
    PUSH_FIELDS = {
        "_time", "_stream", "_stream_id", "_msg", "host_name",
        "service_name", "O11Y_MARK", "O11Y_NESTED.k",
    }

    # Colored, so `decolorize_fields` would show.
    def push_msg(mark: str) -> str:
        return f"o11ypush {mark} \x1b[31mred\x1b[0m"

    # Protocol timestamp sent per mark: rows must carry it exactly.
    SENT_NS: dict[str, int] = {}

    # Loki Timestamp for a new push of `mark` (unique, recorded).
    def loki_ts(mark: str) -> bytes:
        now = max(time.time_ns(), max(SENT_NS.values(), default=0) + 1)
        SENT_NS[mark] = now
        return (
            varint(1 << 3) + varint(now // 10**9)
            + varint(2 << 3) + varint(now % 10**9)
        )

    # RFC3339 (VL `_time`) -> unix nanoseconds.
    def rfc3339_ns(ts: str) -> int:
        base, _, frac = ts.rstrip("Z").partition(".")
        secs = calendar.timegm(time.strptime(base, "%Y-%m-%dT%H:%M:%S"))
        return secs * 10**9 + int((frac + "0" * 9)[:9])

    # A pushed JSON line's fields (like Alloy's journal lines).
    def push_line(
        mark: str, fields: dict[str, object] | None = None
    ) -> dict[str, object]:
        return {
            "MESSAGE": push_msg(mark),
            "O11Y_MARK": mark,
            # `preserve_json_keys` would keep this as one JSON string.
            "O11Y_NESTED": {"k": "v"},
            **(fields or {}),
        }

    # Loki EntryAdapter: now, a JSON line, and optional structured metadata.
    def loki_entry(
        mark: str,
        fields: dict[str, object] | None = None,
        metadata: list[tuple[str, str]] | None = None,
    ) -> bytes:
        line = json.dumps(push_line(mark, fields))
        ts = loki_ts(mark)
        meta = b"".join(
            proto_field(3, proto_field(1, name.encode())
                        + proto_field(2, value.encode()))
            for name, value in metadata or []
        )
        return proto_field(1, ts) + proto_field(2, line.encode()) + meta

    # `PUSH_LABELS`' service + `extra` (`name="value"` Prometheus text).
    def push_labels(extra: str) -> str:
        return f'{{service_name="{PUSH_SERVICE}",{extra}}}'

    # Loki PushRequest: one stream (Prometheus-text `labels`), one entry.
    def loki_proto(
        mark: str,
        labels: str = PUSH_LABELS,
        fields: dict[str, object] | None = None,
        metadata: list[tuple[str, str]] | None = None,
    ) -> bytes:
        stream = proto_field(1, labels.encode()) + proto_field(
            2, loki_entry(mark, fields, metadata)
        )
        return proto_field(1, stream)

    # Alloy's wire body: snappy-compressed `loki_proto`.
    def loki_push(mark: str, **kwargs) -> bytes:
        return snappy_literal(loki_proto(mark, **kwargs))

    # `loki_push` w/ field O11Y_BIG = "x" * `size`: decodes to ~`size`
    # bytes, ~4.7% of that on the wire (`snappy_fill`).
    def loki_push_big(mark: str, size: int) -> bytes:
        fill = "@FILL@"
        line = json.dumps(push_line(mark, {"O11Y_BIG": fill}))
        line_head, line_tail = (part.encode() for part in line.split(fill))
        line_len = len(line_head) + size + len(line_tail)
        entry_head = proto_field(1, loki_ts(mark)) + varint(2 << 3 | 2)
        entry_head += varint(line_len)
        entry_len = len(entry_head) + line_len
        stream_head = proto_field(1, PUSH_LABELS.encode())
        stream_head += varint(2 << 3 | 2) + varint(entry_len)
        stream_len = len(stream_head) + entry_len
        head = varint(1 << 3 | 2) + varint(stream_len) + stream_head
        head += entry_head + line_head + b"x"
        return snappy_fill(head, size - 1, line_tail)

    # --- Ingest requests --- #

    COLLECTOR = ("collector", PASSWORDS["collector"])
    COLLECTOR2 = ("collector2", PASSWORDS["collector2"])

    @dataclasses.dataclass
    class Req:
        url: str
        # Written to a file on the collector, or an existing file.
        body: bytes | None = None
        body_file: str | None = None
        auth: tuple[str, str] | None = COLLECTOR
        headers: tuple[str, ...] = LOKI_HEADERS
        method: str = "POST"
        # Else HTTP/2 (asserted per response).
        http1: bool = False

    # Run requests w/ per-request bodies + headers from the collector: write
    # bodies + a curl config file, then one `curl -K` call. Asserts each
    # response's HTTP version (`Req.http1`); one status per request.
    def curl_batch(reqs: list[Req]) -> list[str]:
        writes = ["rm -rf /tmp/o11y-reqs && mkdir /tmp/o11y-reqs"]
        stanzas = []
        for idx, req in enumerate(reqs):
            body_file = req.body_file
            if req.body is not None:
                body_file = f"/tmp/o11y-reqs/{idx}"
                data = base64.b64encode(req.body).decode()
                # One shell arg must stay under 128 KiB.
                chunk = 96 * 1024
                writes += [
                    f"printf %s {data[pos:pos + chunk]} >> {body_file}.b64"
                    for pos in range(0, len(data), chunk)
                ] or [f": > {body_file}.b64"]
                writes.append(f"base64 -d < {body_file}.b64 > {body_file}")
            lines = [
                f"url = {json.dumps(req.url)}",
                'output = "/dev/null"',
                'write-out = "%{http_code} %{http_version}\\n"',
                "path-as-is",
                "connect-timeout = 2",
                "max-time = 10",
                "http1.1" if req.http1 else "http2",
                "head" if req.method == "HEAD"
                else f"request = {json.dumps(req.method)}",
            ]
            if req.auth is not None:
                lines.append(f"user = {json.dumps(':'.join(req.auth))}")
            if body_file is not None:
                lines.append(f"data-binary = {json.dumps('@' + body_file)}")
            lines += [f"header = {json.dumps(hdr)}" for hdr in req.headers]
            stanzas.append("\n".join(lines))
        cfg = "\nnext\n".join(stanzas) + "\n"
        writes.append(f"printf %s {shlex.quote(cfg)} > /tmp/o11y-reqs/cfg")
        # A container command is one argv string (<= 128 KiB): group.
        groups: list[list[str]] = [[]]
        for cmd in writes:
            if sum(len(part) + 4 for part in groups[-1]) + len(cmd) > 100_000:
                groups.append([])
            groups[-1].append(cmd)
        for group in groups:
            rc, out = collector.execute(" && ".join(group), timeout=CMD_TIMEOUT)
            assert rc == 0, (rc, out)
        rc, out = collector.execute(
            "curl -sS -K /tmp/o11y-reqs/cfg", timeout=CMD_TIMEOUT
        )
        assert rc == 0, (rc, out)
        lines = out.splitlines()
        assert len(lines) == len(reqs), (lines, reqs)
        statuses = []
        for req, line in zip(reqs, lines):
            status, version = line.split()
            assert version == ("1.1" if req.http1 else "2"), (req.url, line)
            statuses.append(status)
        return statuses

    # Use the HTTP status even if nginx resets an oversized upload mid-send.
    def request(
        url: str, args: str = "", auth: tuple[str, str] | None = COLLECTOR
    ) -> str:
        auth_arg = ""
        if auth is not None:
            auth_arg = "-u " + shlex.quote(":".join(auth))
        _, out = collector.execute(
            f"{CURL} -o /dev/null -w '%{{http_code}}' {auth_arg} {args} "
            + shlex.quote(url),
            timeout=CMD_TIMEOUT,
        )
        status = out.strip().splitlines()[-1] if out.strip() else ""
        assert len(status) == 3 and status != "000", (url, args, out)
        return status

    # Send a remote write fixture from the collector and return its status.
    def write(
        series: list[list[tuple[str, str]]],
        auth: tuple[str, str] | None = COLLECTOR,
        query: str = "",
    ) -> str:
        body = base64.b64encode(write_request(series)).decode()
        auth_arg = ""
        if auth is not None:
            auth_arg = "-u " + shlex.quote(":".join(auth))
        _, out = collector.execute(
            f"printf %s {shlex.quote(body)} | base64 -d | "
            f"{CURL} -o /dev/null -w '%{{http_code}}' {auth_arg} "
            "-H 'Content-Encoding: snappy' "
            "-H 'Content-Type: application/x-protobuf' "
            "--data-binary @- " + shlex.quote(WRITE + query),
            timeout=CMD_TIMEOUT,
        )
        status = out.strip().splitlines()[-1] if out.strip() else ""
        assert len(status) == 3 and status != "000", (query, out)
        return status

    start_all()
    try:
        # --- Startup and credentials --- #

        with subtest("Ingest server and collector readiness"):
            server.wait_for_unit("victoriametrics.service")
            server.wait_for_unit("nginx.service")
            # nginx can be active before it binds the HTTPS port.
            wait_for_port(server, 443)
            wait_for_http(server, f"{VL_URL}/health")
            collector.wait_for_unit("vmagent.service")

        with subtest("vmagent gets its password through systemd credentials"):
            # DynamicUser reads the credential copy of the root-only source.
            pw = PASSWORDS["collector"]
            collector.succeed(
                "test \"$(stat -c %a:%U /etc/o11y-ingest/password)\" "
                "= 400:root",
                "test -s /run/credentials/vmagent.service/"
                "remote_write_basic_auth_password",
                timeout=CMD_TIMEOUT,
            )
            collector.fail(
                f"grep -aF {shlex.quote(pw)} "
                "/proc/$(systemctl show -p MainPID --value vmagent)/cmdline",
                timeout=CMD_TIMEOUT,
            )

        # --- Ingest HTTP contract --- #

        with subtest("Remote write status for valid and invalid credentials"):
            # Send writes early so indexing overlaps the HTTP and profile tests.
            ok = [("__name__", "o11y_test_ok"), ("job", "crafted")]
            assert write([ok]) == "204"

            # Exercise replacement of every duplicate instance label.
            body_spoof = [
                ("__name__", "o11y_test_body"), ("instance", "evil"),
                ("job", "crafted"), ("instance", "evil2"),
            ]
            assert write([body_spoof]) == "204"

            # Verify label overrides are ignored even with the handshake flag.
            args_spoof = [("__name__", "o11y_test_args"), ("job", "crafted")]
            query = (
                "?extra_label=instance=evil&extra_label=job=evil"
                "&get_vm_proto_version=1"
            )
            assert write([args_spoof], query=query) == "204"

            # The second credential must set its own instance.
            second = [
                ("__name__", "o11y_test_second"), ("instance", "collector"),
            ]
            collector2 = ("collector2", PASSWORDS["collector2"])
            assert write([second], auth=collector2) == "204"

            rejected = {
                "o11y_test_noauth": (None, "401"),
                "o11y_test_nouser": (("nobody", PASSWORDS["collector"]), "401"),
                "o11y_test_badpw": (("collector", "wrong"), "401"),
                "o11y_test_otherpw": (
                    ("collector", PASSWORDS["collector2"]), "401"
                ),
                "o11y_test_evil": ((EVIL, PASSWORDS[EVIL]), "403"),
            }
            for name, (auth, code) in rejected.items():
                status = write([[("__name__", name)]], auth=auth)
                assert status == code, (name, status)
            out = collector.succeed(
                f"{CURL} -X POST -D - -o /dev/null {WRITE}", timeout=CMD_TIMEOUT
            )
            assert "www-authenticate: basic" in out.lower(), out

            # Write a sentinel so the final query can check for rejected rows
            # after earlier accepted writes become searchable.
            assert write([[("__name__", "o11y_test_after")]]) == "204"

        with subtest("Only POST on the three ingest routes is allowed"):
            # Use valid credentials to isolate path and method restrictions.
            not_found = [
                "/o11y", "/o11y/", "/o11y/metrics", "/o11y/metrics/",
                "/o11y/metrics/api/v1/query?query=up",
                "/o11y/metrics/api/v1/query_range",
                "/o11y/metrics/api/v1/import",
                "/o11y/metrics/api/v1/export",
                "/o11y/metrics/metrics",
                "/o11y/metrics/vmui/",
                "/o11y/metrics/api/v1/write/",
                "/o11y/metrics/api/v1/write/../query",
                "/o11y/metrics/api/v1/../v1/query",
                "/o11y/metrics/api%2Fv1%2Fquery",
                "/o11y/metrics/api/v1/write%3Fquery=up",
                "/o11y/metrics/api/v1/write;query",
                "/o11y/profiles",
                "/o11y/profiles/",
                "/o11y/profiles/ingest",
                "/o11y/profiles/querier.v1.QuerierService/LabelNames",
                "/o11y/profiles/push.v1.PusherService/Push/../../"
                "querier.v1.QuerierService/LabelNames",
                "/o11y/profiles/push.v1.PusherService%2F..%2F..%2F"
                "querier.v1.QuerierService/LabelNames",
                "/o11y/logs",
                "/o11y/logs/",
                "/o11y/logs/insert/jsonline",
                "/o11y/logs/insert/loki/ready",
                "/o11y/logs/insert/loki/api/v1/push/",
                "/o11y/logs/insert/Loki/api/v1/push",
                "/o11y/logs/insert/loki/api/v1/push;debug=1",
                "/o11y/logs/insert/loki/api/v1/push%3Fdebug=1",
                "/o11y/logs/select/logsql/query?query=*",
                "/o11y/logs/select/tenant_ids",
                "/o11y/logs/internal/force_flush",
                "/o11y/logs/insert/loki/api/v1/push/../../../../"
                "select/logsql/query",
                "/o11y/logs/insert/loki/api/v1/push%2F..%2F..%2F..%2F..%2F"
                "select%2Flogsql%2Fquery",
                "/o11y/logs/metrics",
                "/insert/loki/api/v1/push",
                "/select/logsql/query",
                "/api/v1/query?query=up",
                "/api/v1/write",
                "/push.v1.PusherService/Push",
                "/querier.v1.QuerierService/LabelNames",
                "/metrics",
            ]
            checks = [
                (f"https://server{path}", "POST", "404") for path in not_found
            ] + [
                (url, method, "403")
                for url in [WRITE, PUSH, LOGS]
                for method in ["GET", "HEAD", "PUT", "DELETE",
                               "OPTIONS", "PATCH"]
            ]
            statuses = batch_requests(
                collector,
                [(url, method) for url, method, _ in checks],
                auth=COLLECTOR,
            )
            for (url, method, want), got in zip(checks, statuses):
                assert got == want, (url, method, got, want)

        with subtest("Ingest applies its 16 MiB body limit"):
            collector.succeed(
                "truncate -s 15M /tmp/15m && truncate -s 17M /tmp/17m",
                timeout=CMD_TIMEOUT,
            )
            headers = "-H 'Content-Encoding: snappy' "
            # The malformed 15 MiB request reaches VictoriaMetrics' decoder.
            assert request(WRITE, headers + "--data-binary @/tmp/15m") == "400"
            assert request(WRITE, headers + "--data-binary @/tmp/17m") == "413"

        # --- Log ingest --- #

        # Journal-only fields journalctl adds (not entry data).
        JOURNAL_META = {
            "__CURSOR", "__REALTIME_TIMESTAMP", "__MONOTONIC_TIMESTAMP",
            "__SEQNUM", "__SEQNUM_ID",
        }

        # Log one warning w/ `mark` (+ `fields`) from transient unit `unit`.
        def emit(
            node: Machine, unit: str, mark: str,
            fields: dict[str, object] | None = None,
        ) -> None:
            entries = [{
                "MESSAGE": f"o11ylogs {mark}", "PRIORITY": "4",
                "O11Y_MARK": mark, **(fields or {}),
            }]
            node.succeed(
                f"systemd-run --quiet --wait --unit={unit} -p Type=oneshot "
                f"{EMIT} {shlex.quote(json.dumps(entries))}",
                timeout=CMD_TIMEOUT,
            )

        # The row Alloy shipped from `node`'s journal for `mark`: pinned
        # host + stream, every journal field, exact receive time.
        def check_shipped(
            node: Machine, host: str, unit: str, mark: str
        ) -> None:
            (row,) = vl_wait_rows(server, f"O11Y_MARK:={json.dumps(mark)}")
            out = node.succeed(
                f"journalctl --all -o json O11Y_MARK={mark}",
                timeout=CMD_TIMEOUT,
            )
            (entry,) = [json.loads(line) for line in out.splitlines()]
            stream = f'{{host_name="{host}",service_name="{unit}"}}'
            assert row["_stream"] == stream, row
            assert row["host_name"] == host, row
            assert row["level"] == "warning", row
            assert row["_msg"] == f"o11ylogs {mark}", row
            assert rfc3339_ns(row["_time"]) // 1000 == int(
                entry["__REALTIME_TIMESTAMP"]
            ), (row, entry)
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

        # Collector Alloy self-metric sum (quiet `execute`: used in polls).
        def alloy_metric(name: str) -> float:
            rc, out = collector.execute(
                f"{CURL} -f {ALLOY_URL}/metrics", timeout=CMD_TIMEOUT
            )
            assert rc == 0, (rc, out)
            return metric_sum(out.splitlines(), name)

        def unit_state(node: Machine, unit: str) -> tuple[str, str]:
            out = node.succeed(
                f"systemctl show {unit} -p InvocationID -p ActiveState",
                timeout=CMD_TIMEOUT,
            )
            props = dict(line.split("=", 1) for line in out.splitlines())
            return props["InvocationID"], props["ActiveState"]

        with subtest("Remote + local Alloy rows carry their own host_name"):
            wait_for_http(collector, f"{ALLOY_URL}/-/ready")
            # Batch wait: the remote test knob, the local default.
            for node, wait in (
                (collector, "${logsBatchWait}"), (server, "1s")
            ):
                config = node.succeed(
                    "cat /etc/alloy/config.alloy", timeout=CMD_TIMEOUT
                )
                assert f'batch_wait = "{wait}"' in config, (wait, config)
            # Plus the largest entry Alloy ships (4 fields under the 256 KiB
            # field limit; entry + JSON line just under the 1 MiB limits) on
            # both paths, under VL's 4 MiB decode cap.
            big: dict[str, object] = {
                f"O11Y_BIG{i}": {"repeat": "x", "count": 259_000}
                for i in range(4)
            }
            emit(collector, "o11y-emit-remote", "remote")
            emit(server, "o11y-emit-local", "local")
            emit(collector, "o11y-emit-remote-big", "remote-big", big)
            emit(server, "o11y-emit-local-big", "local-big", big)
            check_shipped(collector, "collector", "o11y-emit-remote", "remote")
            check_shipped(server, "server", "o11y-emit-local", "local")
            check_shipped(
                collector, "collector", "o11y-emit-remote-big", "remote-big"
            )
            check_shipped(server, "server", "o11y-emit-local-big", "local-big")
            # Alloy's real wire path: nginx over HTTP/2, as the auth user, w/
            # the root-only password via systemd credentials. nginx logs
            # after VL answers: poll.
            wait_for_cmd(
                server,
                "grep -qE ' collector \\[.*\\] \"POST "
                "/o11y/logs/insert/loki/api/v1/push HTTP/2.0\" 204 ' "
                "/var/log/nginx/access.log",
            )
            collector.succeed(
                "test -s /run/credentials/alloy.service/o11y-remote-password",
                timeout=CMD_TIMEOUT,
            )

        with subtest("Log push overrides w/ valid credentials all lose"):
            # Positive control: a plain hand-built push, stored as pinned.
            assert curl_batch([Req(LOGS, loki_push("push-pos"))]) == ["204"]
            vl_wait_rows(server, 'O11Y_MARK:="push-pos"')

            # Each case's VL param, as client query arg or header.
            # - strip: only passes if nginx drops it (VL has no pinned
            #   value, so it would change or hide the row). Mutations that
            #   forward headers or append client args fail `*-noparse`.
            # - effect: the stored row is checked, but our pinned arg or
            #   header (VL takes the first arg; explicit AccountID +
            #   ProjectID replace the client's) or Loki's protocol
            #   timestamp would win even if it reached VL.
            args = {
                "arg-extra": "extra_fields=host_name=evil",  # effect
                "arg-stream": "_stream_fields=O11Y_MARK,evil",  # effect
                "arg-msg": "_msg_field=O11Y_MARK",  # effect
                # effect
                "arg-ignore": "ignore_fields=MESSAGE,service_name,O11Y_MARK",
                "arg-debug": "debug=1",  # strip
                "arg-time": "_time_field=O11Y_MARK",  # effect
                "arg-decolorize": "decolorize_fields=_msg",  # strip
                "arg-preserve": "preserve_json_keys=O11Y_NESTED",  # strip
                "arg-noparse": "disable_message_parsing=1",  # strip
                "arg-prefix": "message_fields_prefix=evil.",  # strip
            }
            headers = {
                "hdr-extra": "VL-Extra-Fields: host_name=evil",  # effect
                "hdr-stream": "VL-Stream-Fields: O11Y_MARK",  # effect
                "hdr-msg": "VL-Msg-Field: O11Y_MARK",  # effect
                # effect
                "hdr-ignore": "VL-Ignore-Fields: MESSAGE,service_name",
                "hdr-debug": "VL-Debug: 1",  # strip
                "hdr-time": "VL-Time-Field: O11Y_MARK",  # effect
                "hdr-decolorize": "VL-Decolorize-Fields: _msg",  # strip
                "hdr-preserve": "VL-Preserve-JSON-Keys: O11Y_NESTED",  # strip
                "hdr-noparse": "VL-Loki-Disable-Message-Parsing: 1",  # strip
                "hdr-prefix": "VL-Loki-Message-Fields-Prefix: evil.",  # strip
                "hdr-account": "AccountID: 7",  # effect
                "hdr-project": "ProjectID: 7",  # effect
                "hdr-orgid": "X-Scope-OrgID: 9:9",  # strip
            }
            # Body fields (all effect: VL's field semantics, not stripping).
            evil_stream = json.dumps('{host_name="evil"}')
            old = "2000-01-01T00:00:00Z"
            bodies: dict[str, dict] = {
                "label-host": {"labels": push_labels('host_name="evil"')},
                "json-host": {"fields": {"host_name": "evil"}},
                "meta-host": {"metadata": [("host_name", "evil")]},
                "label-stream": {
                    "labels": push_labels(f"_stream={evil_stream}"),
                },
                "json-stream": {"fields": {
                    "_stream": '{host_name="evil"}', "_stream_id": "0",
                }},
                "label-time": {"labels": push_labels(f'_time="{old}"')},
                "json-time": {"fields": {"_time": old}},
            }
            # mark -> (pinned host_name, request)
            accepted: dict[str, tuple[str, Req]] = {}
            for mark, arg in args.items():
                accepted[mark] = (
                    "collector", Req(f"{LOGS}?{arg}", loki_push(mark))
                )
            for mark, hdr in headers.items():
                accepted[mark] = ("collector", Req(
                    LOGS, loki_push(mark), headers=LOKI_HEADERS + (hdr,)
                ))
            for mark, kwargs in bodies.items():
                accepted[mark] = (
                    "collector", Req(LOGS, loki_push(mark, **kwargs))
                )
            # The second credential writes as itself, never as the first.
            accepted["user2"] = (
                "collector2", Req(LOGS, loki_push("user2"), auth=COLLECTOR2)
            )
            accepted["user2-as-1"] = ("collector2", Req(
                LOGS,
                loki_push(
                    "user2-as-1", labels=push_labels('host_name="collector"')
                ),
                auth=COLLECTOR2,
            ))
            # HTTP/1.1 framing + header spelling, then readback.
            accepted["h1-chunked"] = ("collector", Req(
                LOGS, loki_push("h1-chunked"), http1=True,
                headers=LOKI_HEADERS + ("Transfer-Encoding: chunked",),
            ))
            accepted["h1-case"] = ("collector", Req(
                LOGS, loki_push("h1-case"), http1=True, headers=(
                    "content-type: Application/X-Protobuf",
                    "CONTENT-ENCODING: SNAPPY",
                ),
            ))
            # nginx merges slashes before matching: same location + policy.
            accepted["h1-alias"] = ("collector", Req(
                "https://server//o11y//logs/insert/loki/api/v1/push",
                loki_push("h1-alias"), http1=True,
            ))
            # Decodes to ~1.9 MB (wire ~90 KB): under VL's 4 MiB cap.
            big_body = loki_push_big("decoded-1900k", 1_900_000)
            accepted["decoded-1900k"] = ("collector", Req(LOGS, big_body))

            # Accepted, nothing stored: the rollout probe (valid creds +
            # format, empty snappy block = empty PushRequest) proves route,
            # auth, and VL w/o writing a row.
            probe = Req(LOGS, b"\x00")

            # Rejections. The format check runs in nginx's rewrite phase,
            # before auth: unauthenticated junk gets 415, not 401.
            proto_ct = "Content-Type: application/x-protobuf"
            form = b"extra_fields=host_name%3Devil&_stream_fields=evil"
            multipart = (
                b"--o11y\r\nContent-Disposition: form-data; "
                b"name=\"extra_fields\"\r\n\r\nhost_name=evil\r\n--o11y--\r\n"
            )
            loki_json = json.dumps({"streams": [{
                "stream": {"service_name": PUSH_SERVICE},
                "values": [[str(time.time_ns()), json.dumps({
                    "MESSAGE": push_msg("rej-json"), "O11Y_MARK": "rej-json",
                })]],
            }]}).encode()
            rejected: list[tuple[str, str, Req]] = [
                ("401", "noauth", Req(LOGS, loki_push("rej"), auth=None)),
                ("401", "nouser", Req(
                    LOGS, loki_push("rej"),
                    auth=("nobody", PASSWORDS["collector"]),
                )),
                ("401", "badpw", Req(
                    LOGS, loki_push("rej"), auth=("collector", "wrong")
                )),
                ("401", "otherpw", Req(
                    LOGS, loki_push("rej"),
                    auth=("collector", PASSWORDS["collector2"]),
                )),
                ("403", "evil-user", Req(
                    LOGS, loki_push("rej"), auth=(EVIL, PASSWORDS[EVIL])
                )),
                ("415", "form", Req(LOGS, form, headers=(
                    "Content-Type: application/x-www-form-urlencoded",
                ))),
                ("415", "form-noauth", Req(LOGS, form, auth=None, headers=(
                    "Content-Type: application/x-www-form-urlencoded",
                ))),
                ("415", "multipart", Req(LOGS, multipart, headers=(
                    "Content-Type: multipart/form-data; boundary=o11y",
                ))),
                ("415", "loki-json", Req(LOGS, loki_json, headers=(
                    "Content-Type: application/json",
                ))),
                # Empty `Content-Type:` stops curl's form default.
                ("415", "no-ct", Req(LOGS, loki_push("rej"), headers=(
                    "Content-Type:", "Content-Encoding: snappy",
                ))),
                ("415", "ct-params", Req(LOGS, loki_push("rej"), headers=(
                    "Content-Type: application/x-protobuf; charset=utf-8",
                    "Content-Encoding: snappy",
                ))),
                ("415", "gzip", Req(
                    LOGS, gzip.compress(loki_proto("rej")),
                    headers=(proto_ct, "Content-Encoding: gzip"),
                )),
                ("415", "no-ce", Req(
                    LOGS, loki_proto("rej"), headers=(proto_ct,)
                )),
                # Non-POST: `limit_except`'s own config, w/o the checks.
                ("403", "get-no-headers", Req(LOGS, method="GET", headers=())),
                # PCRE `$` would also match before a final LF.
                ("403", "user-lf", Req(
                    LOGS, loki_push("rej"),
                    auth=("collector\n", PASSWORDS["collector"]),
                )),
                # nginx joins repeated headers w/ ", ": no exact match.
                ("415", "h1-dup-ct", Req(
                    LOGS, loki_push("rej"), http1=True,
                    headers=LOKI_HEADERS + (proto_ct,),
                )),
                ("415", "h1-dup-ce", Req(
                    LOGS, loki_push("rej"), http1=True,
                    headers=LOKI_HEADERS + ("Content-Encoding: snappy",),
                )),
                # Decodes to 5 MiB: VL refuses at the snappy header (with
                # its 64 MiB default this would be a 204).
                ("400", "decoded-5m", Req(
                    LOGS, loki_push_big("rej", 5 * 1024**2)
                )),
                ("401", "probe-badpw", Req(
                    LOGS, b"\x00", auth=("collector", "wrong")
                )),
            ]

            reqs = [req for _, req in accepted.values()]
            reqs += [probe] + [req for _, _, req in rejected]
            statuses = curl_batch(reqs)
            names = list(accepted) + ["probe"]
            names += [name for _, name, _ in rejected]
            want = ["204"] * (len(accepted) + 1)
            want += [code for code, _, _ in rejected]
            assert statuses == want, dict(zip(names, statuses))

            # 2 MiB body limit (`request` tolerates nginx's early reset).
            collector.succeed(
                "truncate -s 3M /tmp/o11y-3m && "
                "truncate -s 1900K /tmp/o11y-1900k",
                timeout=CMD_TIMEOUT,
            )
            loki_args = "".join(f"-H '{hdr}' " for hdr in LOKI_HEADERS)
            status = request(LOGS, loki_args + "--data-binary @/tmp/o11y-3m")
            assert status == "413", status
            # Under it: reaches VL, whose snappy decoder rejects zeros.
            status = request(LOGS, loki_args + "--data-binary @/tmp/o11y-1900k")
            assert status == "400", status
            # Chunked over HTTP/1.1: nginx counts the streamed bytes.
            status = request(
                LOGS,
                "--http1.1 -H 'Transfer-Encoding: chunked' "
                + loki_args + "--data-binary @/tmp/o11y-3m",
            )
            assert status == "413", status

            # Valid sentinel after the matrix: all earlier rows are in.
            assert curl_batch([Req(LOGS, loki_push("push-after"))]) == ["204"]
            vl_wait_rows(server, 'O11Y_MARK:="push-after"')

            # Every pushed row, however parsed (`o11ypush` is in `_msg` or
            # the raw line), minus VL's own warnings about skipped `_stream`
            # / `_time` fields, which quote the row (shipped by the server's
            # Alloy). Other server rows stay in scope.
            vl_own = '{host_name="server",service_name="victorialogs"}'
            rows = vl_query(server, f'NOT _stream:{vl_own} "o11ypush"')
            by_mark: dict[str, list[dict]] = collections.defaultdict(list)
            for row in rows:
                assert "O11Y_MARK" in row, ("unparsed row", row)
                by_mark[row["O11Y_MARK"]].append(row)
            expected = {
                "push-pos": "collector", "push-after": "collector",
                **{mark: user for mark, (user, _) in accepted.items()},
            }
            assert sorted(by_mark) == sorted(expected), sorted(by_mark)
            for mark, user in expected.items():
                (row,) = by_mark[mark]
                stream = (
                    f'{{host_name="{user}",service_name="{PUSH_SERVICE}"}}'
                )
                assert row["_stream"] == stream, (mark, row)
                assert row["host_name"] == user, (mark, row)
                assert row["service_name"] == PUSH_SERVICE, (mark, row)
                assert row["_msg"] == push_msg(mark), (mark, row)
                assert row["O11Y_NESTED.k"] == "v", (mark, row)
                fields = PUSH_FIELDS
                if mark == "decoded-1900k":
                    assert row["O11Y_BIG"] == "x" * 1_900_000, mark
                    fields = PUSH_FIELDS | {"O11Y_BIG"}
                assert set(row) == fields, (mark, row)
                sent = SENT_NS[mark]
                assert rfc3339_ns(row["_time"]) == sent, (mark, sent, row)
                assert "evil" not in json.dumps(row), (mark, row)

        with subtest("One tenant, streams = {host_name, service_name}"):
            assert vl_tenants(server) == [(0, 0)], vl_tenants(server)

            def select_values(path: str) -> list[str]:
                out = server.succeed(
                    f"{CURL} -f '{VL_URL}/select/logsql/{path}' "
                    "--data-urlencode query='*'",
                    timeout=CMD_TIMEOUT,
                )
                values = json.loads(out)["values"]
                return sorted(item["value"] for item in values)

            names = select_values("stream_field_names")
            assert names == ["host_name", "service_name"], names
            hosts = select_values("stream_field_values?field=host_name")
            assert hosts == ["collector", "collector2", "server"], hosts

            # Alloy push sizes, for the nginx body limit.
            lines = metrics_scrape(collector, ALLOY_URL)
            for hist in ("request_size_bytes", "batch_size_bytes"):
                name = f"loki_write_{hist}"
                count = metric_sum(lines, f"{name}_count")
                total = metric_sum(lines, f"{name}_sum")
                print(f"alloy {name}: {count:.0f} pushes, {total:.0f} B, "
                      f"avg {total / max(count, 1):.0f} B")
            print("\n".join(
                line for line in lines
                if line.startswith("loki_write_request_size_bytes_bucket")
            ))

        # --- Profile ingest --- #

        with subtest("HTTP/2 profile push, readback, and auth rejection"):
            upload = (
                f"profilecli upload --url {INGEST}/profiles "
                "--username collector --override-timestamp "
                "--extra-labels service_name={service} "
                "/etc/o11y-test/cpu.pb.gz"
            )
            # nginx can reject credentials while Pyroscope starts.
            collector.fail(
                "PROFILECLI_PASSWORD=wrong "
                + upload.format(service="o11y-ingest-badpw"),
                timeout=CMD_TIMEOUT,
            )
            assert request(PUSH, "-X POST", auth=None) == "401"

            # Delay the readiness wait to overlap Raft election w/ prior checks.
            wait_for_http(server, f"{PYRO_URL}/ready")
            push_ms = int(time.time() * 1000)
            collector.succeed(
                f"PROFILECLI_PASSWORD={shlex.quote(PASSWORDS['collector'])} "
                + upload.format(service=SERVICE),
                timeout=CMD_TIMEOUT,
            )
            server.succeed(
                "grep -qF '\"POST /o11y/profiles/push.v1.PusherService/Push "
                "HTTP/2.0\" 200' /var/log/nginx/access.log",
                timeout=CMD_TIMEOUT,
            )

            window = pyro_window(push_ms, before_ms=60_000, after_ms=600_000)
            wait_fast(
                lambda: HOT_FN in pyro_fn_names(
                    server, PROFILE_TYPE, SELECTOR, window=window
                ),
                f"profile stack containing {HOT_FN}",
            )
            services = pyro_label_values(server, "service_name", window=window)
            assert services == [SERVICE], services

        # --- Metrics readback --- #

        with subtest("vmagent HTTP/1.1 writes use the auth username"):
            # Wait for the first scrapes before checking stored job labels.
            # The server's own vmagent writes `instance="server"` over
            # loopback.
            query = 'up{instance!="server"}'
            wait_for_vm_labels(server, f"count({query}) >= 4")
            up = vm_labels(server, query, flush=False)
            jobs = {labels["job"]: labels["instance"] for labels in up}
            assert len(up) == len(jobs), up
            assert jobs == {
                "vmagent": "collector",
                "nixos-exporter": "collector",
                "spoof": "collector",
                "alloy": "collector",
            }, jobs
            # Check the actual payload metric from the spoof target too.
            spoof = vm_labels(
                server, 'vm_app_version{job="spoof"}', flush=False
            )
            instances = [labels["instance"] for labels in spoof]
            assert instances == ["collector"], spoof
            assert vm_labels(server, '{instance="spoofed"}', flush=False) == []

            # Samples can become visible before vmagent records the response.
            def scrape_2xx() -> list[str] | None:
                lines = metrics_scrape(collector, VMAGENT_URL)
                if (
                    metric_sum(
                        lines,
                        "vmagent_remotewrite_requests_total",
                        'status_code="2XX"',
                    )
                    > 0
                ):
                    return lines
                return None

            scrape = wait_for_value(
                scrape_2xx, "vmagent records a successful remote write"
            )
            assert (
                metric_sum(
                    scrape,
                    "vmagent_remotewrite_requests_total",
                    'status_code="400"',
                )
                == 0
            )
            # A zstd write should succeed without repacking or downgrading.
            collector.fail(
                "journalctl -u vmagent | grep -E 'Re-packing|Downgrading'",
                timeout=CMD_TIMEOUT,
            )
            server.succeed(
                "grep -qF '\"POST /o11y/metrics/api/v1/write HTTP/1.1\" 204' "
                "/var/log/nginx/access.log",
                timeout=CMD_TIMEOUT,
            )

        with subtest("Only accepted writes appear under auth labels"):
            # Wait for the sentinel before asserting which series are absent.
            wait_for_vm_labels(server, "o11y_test_after", flush_each=False)
            got = sorted(
                vm_labels(server, '{__name__=~"o11y_test_.*"}', flush=False),
                key=lambda labels: labels["__name__"],
            )
            expected = sorted(
                [
                    {
                        "__name__": "o11y_test_ok",
                        "job": "crafted",
                        "instance": "collector",
                    },
                    {
                        "__name__": "o11y_test_body",
                        "job": "crafted",
                        "instance": "collector",
                    },
                    {
                        "__name__": "o11y_test_args",
                        "job": "crafted",
                        "instance": "collector",
                    },
                    {
                        "__name__": "o11y_test_second",
                        "instance": "collector2",
                    },
                    {
                        "__name__": "o11y_test_after",
                        "instance": "collector",
                    },
                ],
                key=lambda labels: labels["__name__"],
            )
            assert got == expected, got
            assert vm_labels(server, '{job="pwned"}', flush=False) == []
            # Remote instances only (the server's own vmagent, loopback,
            # scrapes every 1m: maybe not yet).
            instances = {
                labels["instance"]
                for labels in vm_labels(
                    server,
                    'count by (instance) ({__name__!="", instance!="server"})',
                    flush=False,
                )
            }
            assert instances == {"collector", "collector2"}, instances

        # --- Log ingest: remote startup --- #

        with subtest("Remote Alloy starts w/o the server, delivers once back"):
            # Clean stop while the server is up: nothing left to drain.
            collector.succeed("systemctl stop alloy", timeout=UP_TIMEOUT)
            server.succeed("systemctl stop nginx", timeout=UP_TIMEOUT)
            collector.succeed("systemctl start alloy", timeout=UP_TIMEOUT)
            wait_for_http(collector, f"{ALLOY_URL}/-/ready")
            inv, _ = unit_state(collector, "alloy")

            # Logged while the server is down; Alloy retries (connection
            # refused) instead of dropping. The retry may be for another
            # entry: this proves survival + delivery, not read order.
            emit(collector, "o11y-emit-offline", "offline")
            wait_fast(
                lambda: alloy_metric("loki_write_batch_retries_total") > 0,
                "Alloy retries a log push while the server is down",
            )
            server.succeed("systemctl start nginx", timeout=UP_TIMEOUT)
            check_shipped(
                collector, "collector", "o11y-emit-offline", "offline"
            )
            assert unit_state(collector, "alloy") == (inv, "active")
            assert alloy_metric("loki_write_dropped_entries_total") == 0
    except Exception:
        dump_evidence(EVIDENCE)
        raise
  '';
}
