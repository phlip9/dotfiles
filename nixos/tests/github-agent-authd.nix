# End-to-end NixOS container test for github-agent-authd socket integration.
#
# This test creates a container with:
# - github-agent-authd socket + service units
# - a fake local GitHub API server
# - local UDS auth checks and token mint/cache verification
{
  name = "github-agent-authd";

  globalTimeout = 300;

  containers.machine =
    {
      config,
      lib,
      phlipPkgs,
      pkgs,
      ...
    }:
    let
      fakeGitHubAPI = phlipPkgs.writeTypedPython3Bin "fake-github-api" { } ''
        import json
        from datetime import datetime, timedelta, timezone
        from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
        from pathlib import Path

        COUNTERS = {
            "install_repo": 0,
            "install_missing": 0,
            "token_mints": 0,
        }


        def write_counters() -> None:
            Path("/tmp/fake-gh-install-repo").write_text(
                str(COUNTERS["install_repo"]),
                encoding="utf-8",
            )
            Path("/tmp/fake-gh-install-missing").write_text(
                str(COUNTERS["install_missing"]),
                encoding="utf-8",
            )
            Path("/tmp/fake-gh-token-mints").write_text(
                str(COUNTERS["token_mints"]),
                encoding="utf-8",
            )


        def token_response(token: str) -> dict[str, str]:
            expires_at = (
                datetime.now(timezone.utc) + timedelta(hours=1)
            ).strftime("%Y-%m-%dT%H:%M:%SZ")
            return {"token": token, "expires_at": expires_at}


        class Handler(BaseHTTPRequestHandler):
            def log_message(self, format: str, *args: object) -> None:
                return

            def _auth_ok(self) -> bool:
                auth = self.headers.get("Authorization", "")
                return auth.startswith("Bearer ")

            def _send_json(self, status: int, payload: object) -> None:
                body = json.dumps(payload).encode("utf-8")
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def do_GET(self) -> None:
                if not self._auth_ok():
                    self.send_error(401, "missing bearer token")
                    return

                if self.path == "/repos/test/repo/installation":
                    COUNTERS["install_repo"] += 1
                    write_counters()
                    self._send_json(200, {"id": 101})
                    return

                if self.path == "/repos/test/missing/installation":
                    COUNTERS["install_missing"] += 1
                    write_counters()
                    self.send_error(404, "not found")
                    return

                self.send_error(404, "not found")

            def do_POST(self) -> None:
                if not self._auth_ok():
                    self.send_error(401, "missing bearer token")
                    return

                if self.path != "/app/installations/101/access_tokens":
                    self.send_error(404, "not found")
                    return

                content_length = int(self.headers.get("Content-Length", "0"))
                raw_body = self.rfile.read(content_length)
                body: object = json.loads(raw_body.decode("utf-8"))
                if (
                    not isinstance(body, dict)
                    or body.get("repositories") != ["repo"]
                ):
                    self.send_error(400, "missing repo downscope")
                    return

                COUNTERS["token_mints"] += 1
                write_counters()
                token = f"repo-token-{COUNTERS['token_mints']}"
                self._send_json(201, token_response(token))


        def main() -> None:
            write_counters()
            server = ThreadingHTTPServer(("127.0.0.1", 18080), Handler)
            server.serve_forever()


        if __name__ == "__main__":
            main()
      '';
    in
    {
      environment.systemPackages = [
        config.phlipPkgs.github-agent-gh
        config.phlipPkgs.github-agent-git-credential-helper
        config.phlipPkgs.github-agent-token
        pkgs.gitMinimal
      ];

      users.users.testuser = {
        isNormalUser = true;
        extraGroups = [ "github-agent" ];
      };

      users.users.blocked.isNormalUser = true;

      environment.etc."github-agent-app-key.pem".source =
        ./fixtures/github-agent-app-key.pem;

      systemd.services.fake-github-api = {
        description = "Fake GitHub API for github-agent-authd test";
        wantedBy = [ "multi-user.target" ];
        after = [ "network.target" ];

        serviceConfig = {
          ExecStart = lib.getExe fakeGitHubAPI;
          Restart = "on-failure";
          RestartSec = 1;
        };
      };

      services.github-agent-authd = {
        enable = true;
        appId = "123456";
        appKeyPath = "/etc/github-agent-app-key.pem";
        githubApiBase = "http://127.0.0.1:18080";
      };
    };

  testScript = ''
    from testlib import wait_for_http

    machine.start()
    machine.wait_for_unit("multi-user.target")
    machine.wait_for_unit("fake-github-api.service")
    wait_for_http(machine, "http://127.0.0.1:18080/", status=401)
    machine.wait_for_unit("github-agent-authd.socket")
    machine.wait_for_file("/run/github-agent-authd/socket")

    # Service should remain inactive until first client request.
    machine.fail("systemctl is-active github-agent-authd.service")

    print("Test 1: socket access denied for non-member user...")
    machine.fail(
        "runuser -u blocked -- "
        "curl --unix-socket /run/github-agent-authd/socket "
        "-fsS http://localhost/healthz"
    )
    print("✓ Test 1 passed")

    print("Test 2: health check via authorized user...")
    machine.succeed(
        "runuser -u testuser -- "
        "curl --unix-socket /run/github-agent-authd/socket "
        "-fsS http://localhost/healthz"
    )
    machine.wait_for_unit("github-agent-authd.service")
    print("✓ Test 2 passed")

    print("Test 3: token retrieval and cache reuse...")
    token1 = machine.succeed(
        "runuser -u testuser -- "
        "github-agent-token --repo test/repo"
    ).strip()
    assert token1 == "repo-token-1", f"unexpected token1: {token1}"

    token2 = machine.succeed(
        "runuser -u testuser -- "
        "github-agent-token --repo test/repo"
    ).strip()
    assert token2 == "repo-token-1", f"expected cache hit token, got {token2}"

    install_repo = int(machine.succeed("cat /tmp/fake-gh-install-repo").strip())
    token_mints = int(machine.succeed("cat /tmp/fake-gh-token-mints").strip())
    assert install_repo == 1, f"expected 1 install lookup, got {install_repo}"
    assert token_mints == 1, f"expected 1 token mint, got {token_mints}"
    print("✓ Test 3 passed")

    print("Test 4: git credential helper returns app credentials...")
    helper_output = machine.succeed(
        "runuser -u testuser -- bash -lc "
        "\"printf 'protocol=https\\nhost=github.com\\npath=test/repo.git\\n\\n' "
        "| github-agent-git-credential-helper get\""
    )
    helper_lines = helper_output.strip().splitlines()
    helper_fields = {}
    for line in helper_lines:
        key, value = line.split("=", 1)
        helper_fields[key] = value

    assert helper_fields["protocol"] == "https", helper_output
    assert helper_fields["host"] == "github.com", helper_output
    assert helper_fields["username"] == "x-access-token", helper_output
    assert helper_fields["password"] == "repo-token-1", helper_output
    print("✓ Test 4 passed")

    print("Test 5: github-agent-gh injects token and execs gh...")
    # Set up a git repo with origin so the wrapper auto-detects test/repo.
    machine.succeed(
        "runuser -u testuser -- bash -lc '"
        "cd /tmp && mkdir gh-test && cd gh-test && "
        "git init -q && "
        "git remote add origin https://github.com/test/repo.git"
        "'"
    )
    machine.succeed(
        "runuser -u testuser -- bash -lc '"
        "cd /tmp/gh-test && gh help >/dev/null"
        "'"
    )
    token_mints_after_gh = int(
        machine.succeed("cat /tmp/fake-gh-token-mints").strip()
    )
    assert token_mints_after_gh == 1, (
        "expected wrapper to reuse cached token for test/repo; "
        f"mint count was {token_mints_after_gh}"
    )
    print("✓ Test 5 passed")

    print("Test 6: helper cleanly misses unknown repo for git fallback...")
    missing_helper_output = machine.succeed(
        "runuser -u testuser -- bash -lc "
        "\"printf 'protocol=https\\nhost=github.com\\npath=test/missing.git\\n\\n' "
        "| github-agent-git-credential-helper get\""
    )
    assert missing_helper_output.strip() == "", missing_helper_output
    print("✓ Test 6 passed")

    print("Test 7: missing repo uses negative cache...")
    for _ in range(2):
        exit_code = machine.succeed(
            "runuser -u testuser -- bash -lc "
            "\"github-agent-token --repo test/missing >/dev/null 2>&1; "
            "echo \\$?\""
        ).strip()
        assert exit_code == "10", f"expected exit code 10, got {exit_code}"

    install_missing = int(
        machine.succeed("cat /tmp/fake-gh-install-missing").strip()
    )
    assert install_missing == 1, (
        "expected missing-installation negative cache hit; "
        f"lookup count was {install_missing}"
    )
    print("✓ Test 7 passed")

    print("Test 8: daemon emits structured JSON logs without leaking tokens...")
    import json

    journal_lines = [
        line
        for line in machine.succeed(
            "journalctl --no-pager -o cat -u github-agent-authd.service"
        ).splitlines()
        if line.startswith("{")
    ]
    assert journal_lines, "expected JSON log lines from github-agent-authd"
    records = [json.loads(line) for line in journal_lines]
    assert all("repo-token-1" not in line for line in journal_lines), (
        f"token leaked into journal: {journal_lines}"
    )
    assert any(
        r.get("msg") == "token issued"
        and r.get("repo") == "test/repo"
        and r.get("installation_id") == 101
        for r in records
    ), records
    assert any(
        r.get("msg") == "token request failed"
        and r.get("repo") == "test/missing"
        and r.get("kind") == "unknown_installation"
        for r in records
    ), records
    print("✓ Test 8 passed")

    print("✅ All tests passed!")
  '';
}
