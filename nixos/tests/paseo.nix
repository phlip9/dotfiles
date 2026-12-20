# End-to-end NixOS container test for Paseo daemon, relay, CLI, and nginx.
#
#   paseo CLI / probe --WS/HTTP--> paseo.service (bash -lc, LoadCredential)
#                     --nginx----> paseo-relay.service (Noise NK E2EE)
#
# Verifies systemd/user-session wiring, enforced config merging, precompiled
# built-in plugins, disabled plugin installs/provider updates, env inheritance
# and secret scrubbing across agents + terminals, relay password auth, and
# cgroup cleanup on stop.
# see: nixos/tests/fixtures/paseo-rpc-probe.mjs
{
  name = "paseo";

  globalTimeout = 300;

  containers.machine =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      paseoPkg = config.services.paseo.package;

      # Stand-in for Home Manager's ~/.profile -> hm-session-vars.sh, w/ its
      # one-time guard and sessionPath prepend. Exercises derived session
      # exports without importing Home Manager or provisioning Postgres.
      hmProfile = pkgs.writeText "profile" ''
        if [ -n "''${__HM_SESS_VARS_SOURCED-}" ]; then return; fi
        export __HM_SESS_VARS_SOURCED=1
        export PATH="$HOME/.local/bin''${PATH:+:}$PATH"
        export PGHOST="$XDG_RUNTIME_DIR"
        export SSH_AUTH_SOCK="$XDG_RUNTIME_DIR/nix-ssh-agent.socket"
      '';

      # Fake ACP agent. Records the env seen by the agent process and by the
      # non-login (`bash -c`) and login (`bash -lc`) tool shells agents run.
      # Exits w/o speaking ACP; the test only needs the daemon to spawn it.
      agentEnvProbe = pkgs.writeShellScript "paseo-agent-env-probe" ''
        set -eu
        cd /tmp/paseo-agent-env
        # Write then rename, since the daemon may spawn concurrent probes.
        env > "agent-env.$$"
        bash -c env > "nonlogin-env.$$"
        bash -lc env > "login-env.$$"
        mv "agent-env.$$" agent-env
        mv "nonlogin-env.$$" nonlogin-env
        mv "login-env.$$" login-env
      '';

      # Pre-existing, UI-managed config.json, like sauna's. Includes stale
      # CORS, external MCP and plugin settings that conflict w/ our policy.
      seedConfig = pkgs.writeText "paseo-seed-config.json" (
        builtins.toJSON {
          version = 1;
          daemon = {
            cors.allowedOrigins = [ "https://app.paseo.sh" ];
            mcpServer = {
              enabled = true;
              auth.oauth = true;
            };
          };
          pluginsEnabled = true;
          agents.providers = {
            muse.enabled = true;
            env-probe = {
              extends = "acp";
              label = "Env probe";
              command = [ "${agentEnvProbe}" ];
            };
          };
        }
      );
    in
    {
      environment.systemPackages = [
        paseoPkg
        pkgs.curl
        pkgs.git
        (pkgs.writeShellScriptBin "paseo-rpc-probe" ''
          exec ${lib.getExe pkgs.nodejs_22} ${./fixtures/paseo-rpc-probe.mjs} \
            ${paseoPkg}/lib/paseo/packages ${lib.getExe paseoPkg} "$@"
        '')
      ];

      users.users.testuser = {
        isNormalUser = true;
        # Match headless startup and catch hardcoded UID 1000 runtime paths.
        uid = 1234;
        linger = true;
        shell = pkgs.bashInteractive;
      };

      # pam_unix checks shadowed accounts via the setuid unix_chkpwd wrapper,
      # which can't exist in the Nix build sandbox. Skip the account check so
      # testuser's lingering user@.service can start in the container.
      security.pam.services.systemd-user.rules.account.unix.modulePath =
        lib.mkForce "${lib.getLib pkgs.linux-pam}/lib/security/pam_permit.so";

      systemd.tmpfiles.rules = [
        "L+ /home/testuser/.profile - - - - ${hmProfile}"
        "C /home/testuser/.paseo/config.json 0600 testuser users - ${seedConfig}"
      ];

      # Resolve nginx vhosts locally, so pairing offers reach the relay.
      networking.hosts."127.0.0.1" = [
        "paseo.test"
        "relay.test"
      ];

      # NixOS set-environment var, only loaded by login shells.
      environment.variables.TEST_SYSTEM_VAR = "1";

      services.paseo = {
        enable = true;
        user = "testuser";
        group = "users";
        relay = {
          enable = true;
          mode = "remote";
          host = "[::1]";
          port = 8411;
          publicEndpoint = "relay.test:80";
          useTls = false;
          publicUseTls = false;
        };
        relayServer = {
          enable = true;
          domain = "relay.test";
        };
        webUi = {
          enable = true;
          domain = "paseo.test";
          publicBaseUrl = "http://paseo.test";
        };
        # Match the trailing newline in production sops secret files.
        auth.passwordFile = "${pkgs.writeText "paseo-daemon-password" "correct-password\n"}";
        hostnames = [
          "paseo.test"
        ];
        nginx = {
          forceSSL = false;
          enableACME = false;
        };
      };

      services.openssh.enable = lib.mkForce false;
    };

  testScript = ''
    import json
    import shlex

    from testlib import (
        CMD_TIMEOUT,
        UP_TIMEOUT,
        dump_evidence,
        wait_for_cmd,
        wait_for_http,
        wait_for_value,
    )

    PASSWORD_FILE = "/run/credentials/paseo.service/daemon-password"
    CONFIG_FILE = "/home/testuser/.paseo/config.json"
    SESSION_PATH_ENTRY = "/home/testuser/.local/bin"

    EVIDENCE = [(
        machine,
        [
            "journalctl --no-pager -o cat -u paseo.service | tail -n 80",
            "journalctl --no-pager -o cat -u paseo-relay.service | tail -n 30",
            "journalctl --no-pager -o cat -u nginx.service | tail -n 30",
            "ss -Hltunp",
            f"cat {CONFIG_FILE}",
        ],
    )]

    # Parse `KEY=VAL` lines into a dict, tolerating values containing `=`.
    def parse_env(text: str) -> dict[str, str]:
        env: dict[str, str] = {}
        for line in text.splitlines():
            key, sep, value = line.partition("=")
            if sep:
                env[key] = value
        return env

    # Verify required session vars and HM sessionPath are present.
    def assert_session_env(
        env: dict[str, str],
        expected: dict[str, str],
        label: str,
    ) -> None:
        for key, value in expected.items():
            assert env.get(key) == value, f"{label}: {key}={env.get(key)!r}"
        # A child login shell that re-runs NixOS set-environment resets PATH,
        # then skips the already-sourced HM session vars.
        path_val = env.get("PATH", "")
        assert SESSION_PATH_ENTRY in path_val.split(":"), (
            f"{label}: PATH={path_val}"
        )

    # Daemon children must not inherit the daemon password env.
    def assert_no_secret_env(env: dict[str, str], label: str) -> None:
        leaked = [
            key
            for key in ("PASEO_PASSWORD", "PASEO_PASSWORD_FILE")
            if key in env
        ]
        assert not leaked, f"{label}: leaked secret env {leaked}"

    machine.start()
    try:
        # --- Pre-listen checks (overlap w/ paseo-server cold start) --- #

        with subtest("relay and nginx proxy health"):
            machine.wait_for_unit("paseo-relay.service", timeout=UP_TIMEOUT)
            relay_health = json.loads(
                wait_for_http(machine, "http://[::1]:8411/health")
            )
            assert relay_health["status"] == "ok", relay_health

            machine.wait_for_unit("nginx.service", timeout=UP_TIMEOUT)
            proxied_relay = json.loads(
                wait_for_http(
                    machine,
                    "http://127.0.0.1/health",
                    headers=["Host: relay.test"],
                )
            )
            assert proxied_relay["status"] == "ok", proxied_relay

        with subtest("enforced settings and daemon runtime env"):
            machine.wait_for_unit("paseo.service", timeout=UP_TIMEOUT)
            user_uid = machine.succeed(
                "id -u testuser", timeout=CMD_TIMEOUT
            ).strip()
            runtime_dir = f"/run/user/{user_uid}"
            expected_env = {
                "HOME": "/home/testuser",
                "XDG_RUNTIME_DIR": runtime_dir,
                "DBUS_SESSION_BUS_ADDRESS": f"unix:path={runtime_dir}/bus",
                "PGHOST": runtime_dir,
                "SSH_AUTH_SOCK": f"{runtime_dir}/nix-ssh-agent.socket",
                "TEST_SYSTEM_VAR": "1",
            }

            machine.succeed(
                f"systemctl show paseo.service -p ExecStart --value "
                f"| grep -E 'bash.*-lc' && "
                f"test -f {PASSWORD_FILE} && "
                f"systemctl is-active user@{user_uid}.service && "
                f"test -S {runtime_dir}/bus && "
                f"test \"$(stat -c %a:%U {CONFIG_FILE})\" = 600:testuser",
                timeout=CMD_TIMEOUT,
            )
            cfg = json.loads(
                machine.succeed(f"cat {CONFIG_FILE}", timeout=CMD_TIMEOUT)
            )
            assert cfg["daemon"]["cors"]["allowedOrigins"] == [], cfg
            assert cfg["pluginsEnabled"] is False, cfg
            assert cfg["agents"]["providers"]["muse"]["enabled"] is False, cfg
            assert (
                cfg["daemon"]["relay"]["requireProtectedSecurity"] is True
            ), cfg
            assert (
                cfg["agents"]["providers"]["env-probe"]["label"] == "Env probe"
            ), cfg

            # Wait until `bash -lc` sources profile and execs paseo-server.
            def read_daemon_env() -> dict[str, str] | None:
                rc, out = machine.execute(
                    "pid=$(systemctl show paseo.service -p MainPID --value) && "
                    "[ \"$pid\" -gt 0 ] && tr '\\0' '\\n' < /proc/$pid/environ",
                    timeout=CMD_TIMEOUT,
                )
                if rc != 0:
                    return None
                env = parse_env(out)
                return env if "TEST_SYSTEM_VAR" in env else None

            daemon_env = wait_for_value(
                read_daemon_env, "paseo.service login env"
            )
            assert (
                daemon_env.get("PASEO_PASSWORD_FILE") == PASSWORD_FILE
            ), daemon_env
            assert daemon_env.get("PASEO_RELAY_ENABLED") == "true", daemon_env
            assert "PASEO_PASSWORD" not in daemon_env, daemon_env
            assert_session_env(daemon_env, expected_env, "paseo.service")

            machine.succeed(
                "install -d -m 0777 "
                "/tmp/paseo-agent-env /tmp/paseo-terminal-test",
                timeout=CMD_TIMEOUT,
            )

        # --- HTTP/CORS/nginx, RPCs, plugins, agent/terminal, relay auth --- #

        with subtest("daemon HTTP, RPCs, plugins, terminal, and relay auth"):
            # Launch immediately so Node module import overlaps w/ paseo-server
            # cold start; the probe waits for /api/health and WS readiness.
            machine.succeed(
                f"paseo-rpc-probe {PASSWORD_FILE}", timeout=UP_TIMEOUT
            )

            # Local CLI gets passwordless owner access via private IPC.
            owner_dir = f"{runtime_dir}/paseo"
            perms = machine.succeed(
                f"stat -c %a:%U {owner_dir} {owner_dir}/owner-*.sock",
                timeout=CMD_TIMEOUT,
            )
            assert perms.splitlines() == ["700:testuser", "600:testuser"], perms

            ss_out = machine.succeed("ss -Hltnp", timeout=CMD_TIMEOUT)
            daemon_addrs = [
                line.split()[3]
                for line in ss_out.splitlines()
                if "Paseo Daemon" in line
            ]
            assert "[::1]:6767" in daemon_addrs, (daemon_addrs, ss_out)
            for addr in daemon_addrs:
                host, _, _ = addr.rpartition(":")
                assert host in {"127.0.0.1", "[::1]"}, (daemon_addrs, ss_out)

        # --- Child env inheritance and secret scrubbing --- #

        with subtest("agent and terminal inherit session env without secrets"):
            env_files = [
                "/tmp/paseo-agent-env/agent-env",
                "/tmp/paseo-agent-env/nonlogin-env",
                "/tmp/paseo-agent-env/login-env",
                "/tmp/paseo-terminal-test/terminal-env",
            ]
            for env_file in env_files:
                raw_env = machine.succeed(
                    f"cat {shlex.quote(env_file)}",
                    timeout=CMD_TIMEOUT,
                )
                parsed_env = parse_env(raw_env)
                assert_session_env(parsed_env, expected_env, env_file)
                assert_no_secret_env(parsed_env, env_file)

        # --- Stop cleanup and restart config merge --- #

        with subtest("stop kills terminal children and restart merges config"):
            pids = machine.succeed(
                "cat /tmp/paseo-terminal-test/shell-pid "
                "/tmp/paseo-terminal-test/child-pid",
                timeout=CMD_TIMEOUT,
            ).splitlines()
            terminal_pid, child_pid = pids[0].strip(), pids[1].strip()
            # Prove both the PTY shell and detached sleep are live in the unit
            # cgroup before stopping it.
            machine.succeed(
                f"grep -q '/paseo[.]service$' /proc/{terminal_pid}/cgroup "
                f"&& grep -q '/paseo[.]service$' /proc/{child_pid}/cgroup",
                timeout=CMD_TIMEOUT,
            )
            wait_for_cmd(
                machine,
                f"test \"$(cat /proc/{child_pid}/comm)\" = sleep",
            )
            machine.succeed("systemctl stop paseo.service", timeout=CMD_TIMEOUT)
            wait_for_cmd(
                machine,
                f"test ! -e /proc/{terminal_pid} "
                f"&& test ! -e /proc/{child_pid}",
            )
            machine.succeed(
                f"systemctl is-active user@{user_uid}.service",
                timeout=CMD_TIMEOUT,
            )

            # Simulate a UI edit while stopped; ExecStartPre re-enforces policy
            # before `systemctl start` returns, so no second health wait needed.
            edited_cfg = json.loads(
                machine.succeed(f"cat {CONFIG_FILE}", timeout=CMD_TIMEOUT)
            )
            edited_cfg["daemon"]["autoArchiveAfterMerge"] = True
            edited_cfg["pluginsEnabled"] = True
            edit_cmd = (
                f"umask 077 && printf '%s\\n' "
                f"{shlex.quote(json.dumps(edited_cfg))} "
                f"> {CONFIG_FILE}.edit && mv {CONFIG_FILE}.edit {CONFIG_FILE}"
            )
            machine.succeed(
                f"runuser testuser -c {shlex.quote(edit_cmd)}",
                timeout=CMD_TIMEOUT,
            )
            machine.succeed("systemctl start paseo.service", timeout=CMD_TIMEOUT)
            restarted_cfg = json.loads(
                machine.succeed(f"cat {CONFIG_FILE}", timeout=CMD_TIMEOUT)
            )
            assert (
                restarted_cfg["daemon"]["autoArchiveAfterMerge"] is True
            ), restarted_cfg
            assert restarted_cfg["pluginsEnabled"] is False, restarted_cfg
    except Exception:
        dump_evidence(EVIDENCE)
        raise
  '';
}
