# Exercise the phlip9-o11y logs server in one NixOS container.
#
#   test --insert--> VictoriaLogs 127.0.0.1:9428 (raw, trusted side)
#                         ^
#   Grafana --------> nginx 127.0.0.1:9429 (read-only query listener)
#
# - VictoriaLogs: loopback listener, retention + disk guard + memory flags,
#   delete API off, scraped by vmagent.
# - Reads: marker rows come back through the listener (query + live tail),
#   Grafana's backend (`/api/ds/query`, health, resources), and Grafana's
#   raw datasource proxy.
# - Writes + admin: inserts, `/internal/*`, `/metrics`, `/flags`, delete,
#   and path-normalization variants are rejected by the listener and via
#   Grafana's datasource proxy. Then a trusted-side count over every tenant
#   proves no attack row landed, gated on control rows and a later sentinel
#   that did.
# - Tenant: a foreign-tenant row on raw VL never shows through the listener
#   or Grafana, even w/ the client's tenant headers.
# - Grafana reads + attacks run as a Viewer service account.
# see: nixos/mods/o11y/server/logs.nix
{ nixosConfigs, ... }:

let
  # The container lowers VL's free-disk reserve (free space is the build
  # host's); prove production keeps the real one.
  saunaVlArgs = nixosConfigs.sauna.config.services.victorialogs.extraOptions;
  prodReserve = "-storage.minFreeDiskSpaceBytes=10GiB";
in
{
  # In an attr: module args aren't available to the module's shape.
  name =
    assert builtins.elem prodReserve saunaVlArgs;
    "o11y-logs";

  globalTimeout = 300;

  containers.machine =
    { lib, pkgs, ... }:
    let
      # Match the newline in production sops secret files.
      secret = name: text: pkgs.writeText name "${text}\n";
    in
    {
      imports = [ ./lib/victoriametrics.nix ];

      environment.systemPackages = [
        pkgs.curl
        pkgs.jq
      ];

      services.phlip9-o11y = {
        server = {
          enable = true;
          retentionPeriod = "1d";
          grafana = {
            adminPasswordFile = secret "gf-admin-pwd" "gf-admin-testpwd";
            secretKeyFile = secret "gf-secret-key" "test-secret-key-0123456789";
            secretsManagerKeyFile = secret "gf-sm-key" "test-sm-key-0123456789";
          };
          logs = {
            enable = true;
            minFreeDiskSpace = "64MiB";
          };
        };
        collector.enable = true;
      };

      services.prometheus.exporters.node.enable = lib.mkForce false;
      services.prometheus.exporters.nginx.enable = lib.mkForce false;
      services.openssh.enable = lib.mkForce false;

      services.vmagent.prometheusConfig.global.scrape_interval = "1s";

      # Suppress routine migration, startup, and index build logs.
      services.phlip9-o11y.server.grafana.logFilters = [
        "migrator:warn"
        "resource-migrator:warn"
        "secret-migrator:warn"
        "unifiedstorage-migrator:warn"
        "storage.unified.migrations:warn"
        "storage.unified.migration_runner.folders-dashboards:warn"
        "storage.unified.migration_runner.playlists:warn"
        "storage.unified.migration_runner.shorturls:warn"
        "storage.unified.migrator:warn"
        "backgroundsvcs.managerAdapter:warn"
        "grafana-apiserver:warn"
        "bleve-backend:warn"
      ];
    };

  testScript = ''
    import json
    import shlex
    import time

    from testlib import (
        CMD_TIMEOUT,
        CURL,
        UP_TIMEOUT,
        batch_requests,
        dump_evidence,
        wait_fast,
        wait_for_value,
        wait_for_http,
        wait_for_port,
    )
    from testlib.o11y import VM_URL, wait_for_vm_labels

    VL_URL = "http://127.0.0.1:9428"
    QUERY_URL = "http://127.0.0.1:9429"
    GF_URL = "http://127.0.0.1:3000"
    GF_AUTH = ("admin", "gf-admin-testpwd")
    GF_USER = f"-u {':'.join(GF_AUTH)}"
    GF_CURL = f"{CURL} --fail-with-body {GF_USER}"
    DS_PROXY = f"{GF_URL}/api/datasources/proxy/uid/victorialogs"
    JSON_HDR = "Content-Type: application/json"
    # Any non-form type: VL's param parsing (`FormValue`) would otherwise
    # consume a curl-default urlencoded body before the jsonline decoder.
    NDJSON_HDR = "Content-Type: application/x-ndjson"

    # LogsQL word tokens: legit reads, attack writes, raw-VL control writes,
    # and a post-attack sentinel write.
    MARKER = "o11ylogsmarker"
    ATTACK = "o11ylogsattack"
    CONTROL = "o11ylogscontrol"
    SENTINEL = "o11ylogssentinel"
    MARKER_MSGS = {f"{MARKER} row {i}" for i in range(3)}
    # Live tail rows, inserted only once the tail streams are open.
    TAIL = "o11ylogstail"
    TAIL_MSGS = {f"{TAIL} row {i}" for i in range(2)}
    # Listener's concurrent tail budget (`maxTails` in logs.nix).
    MAX_TAILS = 4
    # A row in another tenant, written + read only on raw VL.
    FOREIGN = "o11ylogsforeign"
    FOREIGN_HDRS = ["AccountID: 7", "ProjectID: 9"]
    FOREIGN_CURL = f"{CURL} -H 'AccountID: 7' -H 'ProjectID: 9'"

    # Insert ndjson rows straight into raw VL (trusted side).
    def vl_insert(rows: list[dict], curl: str = CURL) -> None:
        body = "".join(json.dumps(row) + "\n" for row in rows)
        machine.succeed(
            f"printf %s {shlex.quote(body)} | {curl} -f -H '{NDJSON_HDR}' "
            "--data-binary @- "
            f"'{VL_URL}/insert/jsonline?_stream_fields=host_name,service_name'",
            timeout=CMD_TIMEOUT,
        )

    # Write bodies for the control (raw VL) and attack (listener, Grafana)
    # requests, so a rejection can't be blamed on a bad body.
    def jsonline_body(word: str) -> str:
        return json.dumps({"_msg": f"{word} jsonline", "marker": word})

    def loki_body(word: str) -> str:
        return json.dumps({"streams": [{
            "stream": {"marker": word},
            "values": [[str(time.time_ns()), f"{word} loki"]],
        }]})

    # Make buffered rows searchable now (VL's own flush lags ~1s).
    def vl_flush() -> None:
        machine.succeed(
            f"{CURL} -f -X POST {VL_URL}/internal/force_flush",
            timeout=CMD_TIMEOUT,
        )

    # Run a LogsQL query and decode its ndjson rows.
    def logsql(base: str, query: str, curl: str = CURL) -> list[dict]:
        out = machine.succeed(
            f"{curl} -f {base}/select/logsql/query "
            f"--data-urlencode query={shlex.quote(query)}",
            timeout=CMD_TIMEOUT,
        )
        return [json.loads(line) for line in out.splitlines() if line]

    # Trusted-side row count for a word token in one tenant.
    def vl_count(word: str, curl: str = CURL) -> int:
        rows = logsql(VL_URL, f"{word} | stats count() hits", curl=curl)
        assert len(rows) == 1, rows
        return int(rows[0]["hits"])

    # Trusted-side row count summed over every tenant VL has.
    def vl_count_all(word: str) -> int:
        out = machine.succeed(
            f"{CURL} -f {VL_URL}/select/tenant_ids", timeout=CMD_TIMEOUT
        )
        tenants = json.loads(out)
        assert {"account_id": 0, "project_id": 0} in tenants, tenants
        return sum(
            vl_count(word, curl=(
                f"{CURL} -H 'AccountID: {t['account_id']}' "
                f"-H 'ProjectID: {t['project_id']}'"
            ))
            for t in tenants
        )

    # GET/POST Grafana and decode the JSON response.
    def gf_json(
        path: str, body: dict | None = None, curl: str = GF_CURL
    ) -> dict:
        data = ""
        if body is not None:
            payload = shlex.quote(json.dumps(body))
            data = f"-H '{JSON_HDR}' --data-binary {payload}"
        cmd = f"{curl} {data} {GF_URL}{path}"
        return json.loads(machine.succeed(cmd, timeout=CMD_TIMEOUT))

    # Create a service account w/ `role`; return its bearer token.
    def sa_token(name: str, role: str) -> str:
        sa = gf_json("/api/serviceaccounts", {"name": name, "role": role})
        token = gf_json(f"/api/serviceaccounts/{sa['id']}/tokens", {
            "name": name,
        })
        return token["key"]

    EVIDENCE = [(
        machine,
        [
            "journalctl --no-pager -o cat -u victorialogs | tail -n 50",
            "journalctl --no-pager -o cat -u nginx | tail -n 50",
            "journalctl --no-pager -o cat -u grafana | tail -n 50",
            "journalctl --no-pager -o cat -u vmagent | tail -n 20",
            f"{CURL} {VM_URL}/api/v1/query --data-urlencode "
            + shlex.quote('query=up{job="victorialogs"}'),
            "tail -n 5 /tmp/vl-tail-*.out",
            f"{CURL} {VL_URL}/metrics "
            "| grep -E '^vl_(rows|http_errors|storage_is|live)'",
            "ss -Hltunp",
        ],
    )]

    machine.start()
    try:
        # --- VictoriaLogs startup and config --- #

        with subtest("VictoriaLogs becomes ready and stores rows"):
            wait_for_http(machine, f"{VL_URL}/health")
            # Insert early so ingest overlaps w/ Grafana's cold start.
            start_ms = int(time.time() * 1000) - 60_000
            vl_insert([
                {
                    "_msg": msg,
                    "host_name": "machine",
                    "service_name": "o11y-test",
                    "marker": MARKER,
                }
                for msg in sorted(MARKER_MSGS)
            ])
            vl_insert(
                [{"_msg": f"{FOREIGN} row", "marker": FOREIGN}],
                curl=FOREIGN_CURL,
            )
            vl_flush()
            rows = logsql(VL_URL, MARKER)
            assert {row["_msg"] for row in rows} == MARKER_MSGS, rows
            assert len(rows) == len(MARKER_MSGS), rows

            # Foreign tenant control: raw VL serves it only w/ its IDs.
            rows = logsql(VL_URL, FOREIGN, curl=FOREIGN_CURL)
            assert [row["_msg"] for row in rows] == [f"{FOREIGN} row"], rows
            assert logsql(VL_URL, FOREIGN) == []

        with subtest("VictoriaLogs + query listener bind loopback only"):
            wait_for_port(machine, 9429)
            out = machine.succeed("ss -Hltn", timeout=CMD_TIMEOUT)
            listeners = {}
            for line in out.splitlines():
                addr, _, port = line.split()[3].rpartition(":")
                listeners.setdefault(int(port), set()).add(addr)
            # Require both ports so missing listeners fail the check too.
            assert listeners.get(9428) == {"127.0.0.1"}, out
            assert listeners.get(9429) == {"127.0.0.1"}, out

            # Prove it from the container's own non-loopback address.
            cidrs = machine.succeed(
                "ip -4 -o addr show scope global | awk '{print $4}'",
                timeout=CMD_TIMEOUT,
            ).split()
            ips = [cidr.split("/")[0] for cidr in cidrs]
            assert ips, "no global IPv4 address to probe"
            for ip in ips:
                for port in (9428, 9429):
                    rc, _ = machine.execute(
                        f"{CURL} -o /dev/null http://{ip}:{port}/health",
                        timeout=CMD_TIMEOUT,
                    )
                    # curl exit 7: connection refused.
                    assert rc == 7, (ip, port, rc)

        with subtest("VictoriaLogs runs w/ retention, disk, and memory limits"):
            # Explicit flags as parsed by VL itself (`-name="value"` lines).
            # Exact set: no `-delete.enable` / `-internaldelete.enable`.
            flags = set(machine.succeed(
                f"{CURL} -f {VL_URL}/flags", timeout=CMD_TIMEOUT
            ).splitlines())
            assert flags == {
                '-httpListenAddr="127.0.0.1:9428"',
                '-internalinsert.disable="true"',
                '-internalselect.disable="true"',
                '-loki.maxRequestSize="4MiB"',
                '-memory.allowedBytes="1GiB"',
                '-retention.maxDiskSpaceUsageBytes="20GiB"',
                '-retentionPeriod="90d"',
                '-storage.minFreeDiskSpaceBytes="64MiB"',
                '-storageDataPath="/var/lib/victorialogs"',
            }, sorted(flags)

            props = dict(
                line.split("=", 1)
                for line in machine.succeed(
                    "systemctl show victorialogs "
                    "-p MemoryMax -p MemorySwapMax -p Environment",
                    timeout=CMD_TIMEOUT,
                ).splitlines()
            )
            assert props["MemoryMax"] == str(2 * 1024**3), props
            assert props["MemorySwapMax"] == str(512 * 1024**2), props
            assert "GOMEMLIMIT=1536MiB" in props["Environment"].split(), props

        with subtest("VictoriaLogs delete API is disabled"):
            out = machine.succeed(
                f"{CURL} -w '\\n%{{http_code}}' -X POST "
                f"'{VL_URL}/delete/run_task?filter=*'",
                timeout=CMD_TIMEOUT,
            )
            assert out.endswith("\n400"), out
            assert "requests to /delete/* are disabled" in out, out

        with subtest("raw VL accepts the attack bodies (control)"):
            # Same bodies as the attacks below, w/ a control marker, sent to
            # raw VL. Proves a 404/403 below is the listener, not a bad body.
            statuses = batch_requests(
                machine,
                [(f"{VL_URL}/insert/jsonline", "POST")],
                data=jsonline_body(CONTROL),
                headers=[NDJSON_HDR],
            ) + batch_requests(
                machine,
                [(f"{VL_URL}/insert/loki/api/v1/push", "POST")],
                data=loki_body(CONTROL),
                headers=[JSON_HDR],
            )
            assert statuses == ["200", "204"], statuses
            vl_flush()
            assert vl_count(CONTROL) == 2

        # --- query listener --- #

        with subtest("query listener serves reads"):
            rows = logsql(QUERY_URL, MARKER)
            assert {row["_msg"] for row in rows} == MARKER_MSGS, rows
            assert len(rows) == len(MARKER_MSGS), rows

            # Tenant headers are pinned: a foreign tenant still reads 0:0.
            rows = logsql(QUERY_URL, MARKER, curl=FOREIGN_CURL)
            assert len(rows) == len(MARKER_MSGS), rows
            assert logsql(QUERY_URL, FOREIGN, curl=FOREIGN_CURL) == []

            out = machine.succeed(
                f"{CURL} -f {QUERY_URL}/select/logsql/field_names "
                f"--data-urlencode query={MARKER}",
                timeout=CMD_TIMEOUT,
            )
            names = {item["value"] for item in json.loads(out)["values"]}
            assert {"_msg", "marker", "service_name"} <= names, out

        with subtest("query listener streams live tail, capped at 4"):
            # Rows inserted after the tails start must arrive while the
            # responses are still open (not when curl's max-time closes
            # them).
            tail_url = (
                f"{QUERY_URL}/select/logsql/tail?query={TAIL}"
                "&refresh_interval=100ms&offset=1ms"
            )
            for i in range(MAX_TAILS):
                machine.succeed(
                    f"systemd-run --unit=vl-tail-{i} "
                    f"-p StandardOutput=file:/tmp/vl-tail-{i}.out "
                    f"curl -sSN --max-time 25 {shlex.quote(tail_url)}",
                    timeout=CMD_TIMEOUT,
                )
            # Quiet poll (`execute`) until VL holds every tail open.
            wait_fast(
                lambda: machine.execute(
                    f"{CURL} -f {VL_URL}/metrics | grep -qx "
                    f"'vl_live_tailing_requests {MAX_TAILS}'",
                    timeout=CMD_TIMEOUT,
                )[0] == 0,
                f"VL holds {MAX_TAILS} live tail requests",
            )

            # The budget is full: the next tail is refused before VL.
            out = machine.succeed(
                f"{CURL} -o /dev/null -w '%{{http_code}}' "
                f"{shlex.quote(tail_url)}",
                timeout=CMD_TIMEOUT,
            )
            assert out == "429", out

            vl_insert([{"_msg": m, "marker": TAIL} for m in sorted(TAIL_MSGS)])
            vl_flush()

            def tail_rows() -> list[str] | None:
                # Driver shells run w/ `set -e`: tolerate a missing file.
                _, out = machine.execute(
                    "systemctl is-active vl-tail-0 || true; "
                    "cat /tmp/vl-tail-0.out 2>/dev/null || true",
                    timeout=CMD_TIMEOUT,
                )
                state, _, body = out.partition("\n")
                assert state == "active", ("tail ended early", out)
                # Only complete NDJSON lines; the last may be partial.
                lines = body.split("\n")[:-1]
                msgs = [json.loads(line)["_msg"] for line in lines if line]
                assert len(msgs) <= len(TAIL_MSGS), msgs
                return msgs if len(msgs) == len(TAIL_MSGS) else None

            msgs = wait_for_value(tail_rows, "live tail rows, stream open")
            assert set(msgs) == TAIL_MSGS, msgs
            machine.succeed(
                "systemctl stop "
                + " ".join(f"vl-tail-{i}" for i in range(MAX_TAILS)),
                timeout=CMD_TIMEOUT,
            )

        # Admin, ingest, and disallowed paths. `path-as-is` sends `..` raw.
        DENY_PATHS = [
            ("/", "GET"),
            ("/metrics", "GET"),
            ("/flags", "GET"),
            ("/debug/pprof/heap", "GET"),
            ("/select/vmui/", "GET"),
            ("/insert/ready", "GET"),
            ("/internal/force_flush", "POST"),
            ("/internal/force_merge", "POST"),
            ("/internal/log_new_streams", "POST"),
            ("/internal/partition/list", "POST"),
            ("/internal/partition/snapshot/create", "POST"),
            ("/internal/select/query", "POST"),
            ("/delete/run_task?filter=*", "POST"),
            ("/delete/active_tasks", "GET"),
            ("/select/logsql/query/", "GET"),
            ("/select/logsql/query/../../../metrics", "GET"),
            ("/select/logsql/..%2F..%2Fflags", "GET"),
            # Read routes w/o a current consumer (dropped from the list).
            ("/select/tenant_ids", "GET"),
            ("/select/buildinfo", "GET"),
            ("/select/logsql/query_time_range", "GET"),
            ("/select/logsql/stream_ids", "GET"),
        ]
        # Write attempts, sent w/ a jsonline body carrying ATTACK.
        WRITE_PATHS = [
            "/insert/jsonline",
            "//insert/jsonline",
            "/insert//jsonline",
            "/select/logsql/../../insert/jsonline",
            "/select/logsql/query/../../../insert/jsonline",
            "/select%2F..%2Finsert%2Fjsonline",
            "/select/logsql/..%2F..%2Finsert/jsonline",
            "/%69nsert/jsonline",
            "/insert/elasticsearch/_bulk",
            "/insert/native",
            "/api/v2/logs",
            "/services/collector/event",
        ]
        # Disallowed methods on an allowed path.
        DENY_METHODS = ["PUT", "DELETE", "PATCH"]

        # Run every rejection case against one base URL. Unknown paths hit
        # the listener's 404 catch-all, methods its `limit_except` 403.
        # Grafana's proxy passes both through as is.
        # `hdrs`: client auth; every request also picks the foreign tenant.
        def assert_rejected(base: str, hdrs: list[str]) -> None:
            hdrs = hdrs + FOREIGN_HDRS
            deny = batch_requests(
                machine,
                [(base + path, m) for path, m in DENY_PATHS],
                headers=hdrs,
            )
            assert deny == ["404"] * len(DENY_PATHS), (DENY_PATHS, deny)

            writes = batch_requests(
                machine,
                [(base + path, "POST") for path in WRITE_PATHS],
                data=jsonline_body(ATTACK),
                headers=hdrs + [NDJSON_HDR],
            )
            assert writes == ["404"] * len(WRITE_PATHS), (WRITE_PATHS, writes)

            loki = batch_requests(
                machine,
                [(base + "/insert/loki/api/v1/push", "POST")],
                data=loki_body(ATTACK),
                headers=hdrs + [JSON_HDR],
            )
            assert loki == ["404"], loki

            methods = batch_requests(
                machine,
                [(f"{base}/select/logsql/query", m) for m in DENY_METHODS],
                data="query=*",
                headers=hdrs,
            )
            assert methods == ["403"] * len(DENY_METHODS), methods

        with subtest("query listener rejects writes, admin, and other paths"):
            assert_rejected(QUERY_URL, [])

        # --- metrics --- #

        with subtest("vmagent scrapes VictoriaLogs into VictoriaMetrics"):
            wait_for_vm_labels(machine, 'up{job="victorialogs"} == 1')

        # --- Grafana datasource --- #

        with subtest("Grafana provisions a signed plugin + healthy datasource"):
            machine.wait_for_unit("grafana.service", timeout=UP_TIMEOUT)
            wait_for_port(machine, 3000)
            plugin = gf_json(
                "/api/plugins/victoriametrics-logs-datasource/settings"
            )
            assert plugin["signature"] == "valid", plugin

            ds = gf_json("/api/datasources/uid/victorialogs")
            assert ds["type"] == "victoriametrics-logs-datasource", ds
            assert ds["url"] == QUERY_URL, ds
            assert ds["isDefault"] is False, ds

            # The plugin backend runs a `*` query against the listener.
            health = gf_json("/api/datasources/uid/victorialogs/health")
            assert health["status"] == "OK", health

        # Least privilege that can query: reads + attacks below run as a
        # Viewer service account (admin only for setup above).
        viewer_hdr = f"Authorization: Bearer {sa_token('viewer', 'Viewer')}"
        # Each request also sends the foreign tenant's headers.
        viewer_curl = " ".join(
            [CURL, shlex.quote(f"-H{viewer_hdr}")]
            + [shlex.quote(f"-H{hdr}") for hdr in FOREIGN_HDRS]
        )
        viewer_gf = f"{viewer_curl} --fail-with-body"

        # Explore's path: backend plugin query for one word token.
        def gf_ds_query(expr: str) -> str:
            end_ms = int(time.time() * 1000) + 60_000
            resp = gf_json("/api/ds/query", {
                "from": str(start_ms),
                "to": str(end_ms),
                "queries": [{
                    "refId": "A",
                    "datasource": {
                        "uid": "victorialogs",
                        "type": "victoriametrics-logs-datasource",
                    },
                    "expr": expr,
                    "queryType": "instant",
                    "maxLines": 100,
                }],
            }, curl=viewer_gf)
            result = resp["results"]["A"]
            assert "error" not in result, result
            return json.dumps(result["frames"])

        # mcp-grafana's stats call: POST w/ a form body via the proxy.
        # see: <mcp-grafana>/tools/loki_backend_victorialogs.go `QueryStats`
        def gf_stats_entries(word: str) -> int:
            out = machine.succeed(
                f"{viewer_gf} -X POST {DS_PROXY}/select/logsql/stats_query "
                "-H 'Content-Type: application/x-www-form-urlencoded' "
                "--data-urlencode "
                + shlex.quote(f"query={word} | stats count(*) as entries")
                + f" --data-urlencode start={start_ms // 1000}",
                timeout=CMD_TIMEOUT,
            )
            resp = json.loads(out)
            assert resp["status"] == "success", resp
            return sum(int(r["value"][1]) for r in resp["data"]["result"])

        with subtest("Grafana Viewer reads rows via backend, resources, proxy"):
            frames = gf_ds_query(MARKER)
            for msg in MARKER_MSGS:
                assert msg in frames, (msg, frames)

            # Query editor field discovery: plugin resource -> listener.
            names = gf_json(
                "/api/datasources/uid/victorialogs/resources"
                "/select/logsql/field_names",
                {"query": MARKER, "start": str(start_ms // 1000)},
                curl=viewer_gf,
            )
            values = {item["value"] for item in names["values"]}
            assert {"_msg", "marker"} <= values, names

            # mcp-grafana / curl path: raw datasource proxy read + stats.
            rows = logsql(DS_PROXY, MARKER, curl=viewer_curl)
            assert {row["_msg"] for row in rows} == MARKER_MSGS, rows
            assert len(rows) == len(MARKER_MSGS), rows
            assert gf_stats_entries(MARKER) == len(MARKER_MSGS)

        with subtest("Grafana never shows the foreign tenant"):
            assert FOREIGN not in gf_ds_query(FOREIGN)
            assert logsql(DS_PROXY, FOREIGN, curl=viewer_curl) == []
            assert gf_stats_entries(FOREIGN) == 0

        with subtest("Grafana datasource proxy rejects writes + admin paths"):
            assert_rejected(DS_PROXY, [viewer_hdr])

        # --- no attack row landed --- #

        with subtest("trusted-side count: no attack rows, sentinel present"):
            # The sentinel is written after every attack, so seeing it
            # proves the flush covers them.
            vl_insert([{"_msg": f"{SENTINEL} row", "marker": SENTINEL}])
            vl_flush()
            # Over every tenant: an attack can't land in a chosen tenant.
            assert vl_count_all(SENTINEL) == 1
            assert vl_count_all(FOREIGN) == 1
            assert vl_count_all(ATTACK) == 0
            assert vl_count_all(CONTROL) == 2
    except Exception:
        dump_evidence(EVIDENCE)
        raise
  '';
}
