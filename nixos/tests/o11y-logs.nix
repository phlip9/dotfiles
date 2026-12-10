# Exercise the VictoriaLogs storage and Grafana read path in one container.
#
#   Grafana -> loopback nginx (read-only, tenant 0:0) -> VictoriaLogs
#
# The backend plugin, resource handler, and raw datasource proxy serve
# production consumers. The listener also streams live tails w/ a shared
# cap. A Viewer can query but cannot write, reach admin routes, or pick a
# different tenant.
# see: nixos/mods/o11y/server/logs.nix
{
  name = "o11y-logs";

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
        batch_requests,
        dump_evidence,
        wait_for_cmd,
        wait_for_http,
    )
    from testlib.o11y import (
        VL_URL,
        VM_URL,
        vl_query,
        vl_tenants,
        wait_for_vm_labels,
    )

    QUERY = "http://127.0.0.1:9429"
    GF = "http://127.0.0.1:3000"
    DS = "/api/datasources/uid/victorialogs"
    PROXY = f"{GF}/api/datasources/proxy/uid/victorialogs"
    ADMIN = f"{CURL} -f -u admin:gf-admin-testpwd"
    JSON_HDR = "Content-Type: application/json"
    NDJSON = "Content-Type: application/x-ndjson"
    MARKER = "o11ylogsmarker"
    FOREIGN = "o11ylogsforeign"
    TENANT = (7, 9)
    TENANT_HEADERS = [f"AccountID: {TENANT[0]}", f"ProjectID: {TENANT[1]}"]
    WRITE = "o11ylogsdeniedwrite"
    TAIL = "o11ylogstail"

    # Use the same well-formed insert for seeding and rejected proxy writes.
    def insert(base: str, message: str, headers: list[str]) -> str:
        (status,) = batch_requests(
            machine,
            [(f"{base}/insert/jsonline", "POST")],
            data=json.dumps({"_msg": message, "fixture": "logs"}),
            headers=[NDJSON, *headers],
        )
        return status

    # Call a Grafana API as admin for setup or a Viewer for queries.
    def gf_json(path: str, body: dict, curl: str = ADMIN) -> dict:
        payload = shlex.quote(json.dumps(body))
        cmd = f"{curl} -H '{JSON_HDR}' --data-binary {payload} {GF}{path}"
        return json.loads(machine.succeed(cmd, timeout=CMD_TIMEOUT))

    EVIDENCE = [(machine, [
        "journalctl --no-pager -o cat -u victorialogs | tail -n 40",
        "journalctl --no-pager -o cat -u nginx | tail -n 40",
        "journalctl --no-pager -o cat -u grafana | tail -n 40",
        "journalctl --no-pager -o cat -u vmagent | tail -n 20",
        "tail -n 5 /tmp/vl-tail.out",
        "ss -Hltunp",
    ])]

    try:
        machine.start()
        wait_for_http(machine, f"{VL_URL}/health")
        # Seed before checking the listeners so Grafana can boot in parallel.
        start_ms = int(time.time() * 1000) - 60_000
        assert insert(VL_URL, MARKER, []) == "200"
        assert insert(VL_URL, FOREIGN, TENANT_HEADERS) == "200"
        (foreign,) = vl_query(machine, FOREIGN, tenant=TENANT)
        assert foreign["_msg"] == FOREIGN, foreign

        with subtest("VictoriaLogs and the read-only listener bind loopback"):
            wait_for_http(machine, f"{QUERY}/", status=404)
            out = machine.succeed("ss -Hltn", timeout=CMD_TIMEOUT)
            endpoints = [line.split()[3] for line in out.splitlines()]
            assert sorted(
                addr for addr in endpoints if addr.endswith((":9428", ":9429"))
            ) == ["127.0.0.1:9428", "127.0.0.1:9429"], out

        with subtest("VictoriaLogs delete API stays disabled"):
            out = machine.succeed(
                f"{CURL} -w '\\n%{{http_code}}' -X POST "
                f"'{VL_URL}/delete/run_task?filter={MARKER}'",
                timeout=CMD_TIMEOUT,
            )
            assert out.endswith("\n400"), out
            assert "requests to /delete/* are disabled" in out, out

        with subtest("listener pins tenant and limits paths and methods"):
            rows = vl_query(
                machine, f"{MARKER} OR {FOREIGN}", url=QUERY,
                flush=False, tenant=TENANT,
            )
            assert [row["_msg"] for row in rows] == [MARKER], rows
            assert insert(QUERY, WRITE, TENANT_HEADERS) == "404"
            statuses = batch_requests(machine, [
                (f"{QUERY}/internal/force_flush", "POST"),
                (f"{QUERY}/select/tenant_ids", "GET"),
                (f"{QUERY}/select/logsql/query", "PUT"),
            ])
            assert statuses == ["404", "404", "403"], statuses

        with subtest("listener streams live tails and caps concurrent clients"):
            url = (
                f"{QUERY}/select/logsql/tail?query={TAIL}"
                "&refresh_interval=100ms&offset=1ms"
            )
            max_tails = 4
            for index in range(max_tails):
                output = "/tmp/vl-tail.out" if index == 0 else "/dev/null"
                machine.succeed(
                    f"systemd-run --quiet --unit=vl-tail-{index} "
                    f"-p StandardOutput=file:{output} "
                    f"curl -fsSN --max-time 25 {shlex.quote(url)}",
                    timeout=CMD_TIMEOUT,
                )
            wait_for_cmd(
                machine,
                f"{CURL} -f {VL_URL}/metrics | grep -Fx "
                f"'vl_live_tailing_requests {max_tails}'",
            )
            assert batch_requests(machine, [(url, "GET")]) == ["429"]

            assert insert(VL_URL, TAIL, []) == "200"
            # Flush VictoriaLogs while the tail responses are still open.
            (row,) = vl_query(machine, TAIL)
            assert row["_msg"] == TAIL, row
            wait_for_cmd(
                machine,
                f"jq -e --arg msg {TAIL} 'select(._msg == $msg)' "
                "/tmp/vl-tail.out && systemctl is-active vl-tail-0",
            )
            machine.succeed(
                "systemctl stop 'vl-tail-*.service'", timeout=CMD_TIMEOUT
            )

        with subtest("vmagent scrapes VictoriaLogs"):
            wait_for_http(machine, f"{VM_URL}/ping")
            wait_for_vm_labels(machine, 'up{job="victorialogs"} == 1')

        wait_for_http(machine, f"{GF}/api/health")
        sa = gf_json(
            "/api/serviceaccounts", {"name": "viewer", "role": "Viewer"}
        )
        token = gf_json(
            f"/api/serviceaccounts/{sa['id']}/tokens", {"name": "viewer"}
        )["key"]
        viewer = f"Authorization: Bearer {token}"
        headers = [viewer, *TENANT_HEADERS]
        viewer_curl = f"{CURL} -f " + " ".join(
            f"-H {shlex.quote(header)}" for header in headers
        )

        with subtest("Grafana Viewer reads via backend, resources, and proxy"):
            result = gf_json("/api/ds/query", {
                "from": str(start_ms),
                "to": str(int(time.time() * 1000) + 60_000),
                "queries": [{
                    "refId": "A",
                    "datasource": {
                        "uid": "victorialogs",
                        "type": "victoriametrics-logs-datasource",
                    },
                    "expr": f"{MARKER} OR {FOREIGN}",
                    "queryType": "instant",
                    "maxLines": 100,
                }],
            }, curl=viewer_curl)["results"]["A"]
            values = [
                value
                for frame in result["frames"]
                for column in frame["data"]["values"]
                for value in column
            ]
            assert MARKER in values and FOREIGN not in values, result

            # Explore's field picker goes through the plugin resource handler.
            names = gf_json(
                f"{DS}/resources/select/logsql/field_names",
                {"query": MARKER, "start": str(start_ms // 1000)},
                curl=viewer_curl,
            )
            assert {"_msg", "fixture"} <= {
                item["value"] for item in names["values"]
            }, names

            # mcp-grafana's stats path uses a form POST through the raw proxy.
            query = shlex.quote(
                f"query=({MARKER} OR {FOREIGN}) | stats count(*) as entries"
            )
            out = machine.succeed(
                f"{viewer_curl} {PROXY}/select/logsql/stats_query "
                f"--data-urlencode {query} "
                f"--data-urlencode start={start_ms // 1000}",
                timeout=CMD_TIMEOUT,
            )
            stats = json.loads(out)
            counts = [row["value"][1] for row in stats["data"]["result"]]
            assert counts == ["1"], stats
            rows = vl_query(
                machine, f"{MARKER} OR {FOREIGN}", url=PROXY, flush=False,
                tenant=TENANT, headers=[viewer],
            )
            assert [row["_msg"] for row in rows] == [MARKER], rows

        with subtest("Grafana Viewer cannot write or reach admin routes"):
            assert insert(PROXY, WRITE, headers) == "404"
            assert batch_requests(
                machine, [(f"{PROXY}/internal/force_flush", "POST")],
                headers=headers,
            ) == ["404"]
            # Flush and check both the default and requested tenant.
            for tenant in vl_tenants(machine):
                rows = vl_query(machine, WRITE, tenant=tenant, flush=False)
                assert rows == [], (tenant, rows)
    except Exception:
        dump_evidence(EVIDENCE)
        raise
  '';
}
