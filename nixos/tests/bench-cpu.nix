# Exercise bench-cpu as an unprivileged caller through sudo-rs and systemd.
# why VM: need a private kernel w/ SMT topology and root cpuset partitions.
{
  name = "bench-cpu";
  globalTimeout = 120;

  nodes.machine =
    { pkgs, ... }:
    {
      programs.phlip9-bench-cpu = {
        enable = true;
        cpus = [
          2
          3
        ];
        pinFreq = true;
        cpufreqRoot = "/run/fake-cpufreq";
      };
      boot.kernelPackages = pkgs.linuxPackages_latest;
      virtualisation.cores = 4;
      virtualisation.qemu.options = [ "-smp 4,cores=2,threads=2" ];

      security.sudo-rs = {
        enable = true;
        wheelNeedsPassword = false;
      };
      users.users.phlip9 = {
        uid = 1234;
        isNormalUser = true;
        extraGroups = [ "wheel" ];
        linger = true;
      };
    };

  testScript = ''
    from testlib import CMD_TIMEOUT, UP_TIMEOUT, dump_evidence

    try:
        machine.wait_for_unit("user@1234.service", timeout=UP_TIMEOUT)
        # Observe the same unrelated process before, during and after each run.
        machine.succeed(
            "systemd-run --service-type=exec --unit=peer "
            "/run/current-system/sw/bin/sleep infinity", timeout=CMD_TIMEOUT
        )
        pid = machine.succeed(
            "systemctl show -p MainPID --value peer", timeout=CMD_TIMEOUT
        ).strip()
        peer = f"/proc/{pid}/status"
        check = f"grep -Fx $'Cpus_allowed_list:\\t0-3' {peer}"
        machine.succeed(check, timeout=CMD_TIMEOUT)

        # Fake intel_pstate tree on tmpfs so ExecStartPre/Post run for real.
        freq = "/run/fake-cpufreq"
        no_turbo = f"{freq}/intel_pstate/no_turbo"
        min_freq = f"{freq}/cpu2/cpufreq/scaling_min_freq"
        machine.succeed(
            f"mkdir -p {freq}/intel_pstate {freq}/cpu2/cpufreq && "
            f"printf active > {freq}/intel_pstate/status && "
            f"printf 0 > {no_turbo} && "
            f"printf intel_pstate > {freq}/cpu2/cpufreq/scaling_driver && "
            f"printf 3700000 > {freq}/cpu2/cpufreq/base_frequency && "
            f"printf 800000 > {min_freq} && "
            f"printf 3700000 > {freq}/cpu2/cpufreq/scaling_max_freq",
            timeout=CMD_TIMEOUT,
        )
        freq_restored = (
            f'test "$(cat {no_turbo})" = 0 '
            f'&& test "$(cat {min_freq})" = 800000 '
            "&& test ! -e /run/bench-cpu-freq.json"
        )

        for finish, status in (
            ("exit 0", 0),
            ("exit 23", 23),
            # systemd normally treats SIGTERM as a clean exit.
            ("sudo -n systemctl stop bench-run.service", 143),
        ):
            rc, out = machine.execute(
                "cd /tmp && runuser -u phlip9 -- bench-cpu -- bash -ec '"
                r'test "$UID:$PWD:$1" = "1234:/tmp:\$arg two"; '
                f'test "$(cat {no_turbo})" = 1; '
                f'test "$(cat {min_freq})" = 3700000; '
                "test -f /run/bench-cpu-freq.json; "
                "cd /sys/fs/cgroup; cat cpuset.cpus.isolated; "
                "cat bench.slice/cpuset.cpus.partition; "
                f"grep Cpus_allowed_list /proc/self/status {peer}; "
                f"{finish}' bash '$arg two'",
                timeout=CMD_TIMEOUT,
            )
            assert rc == status, (rc, out)
            assert "2-3\nisolated\n" in out, out
            assert "/proc/self/status:Cpus_allowed_list:\t2\n" in out, out
            assert f"{peer}:Cpus_allowed_list:\t0-1\n" in out, out
            machine.succeed(
                "test ! -d /sys/fs/cgroup/bench.slice",
                check,
                freq_restored,
                timeout=CMD_TIMEOUT,
            )
        # exec keeps $$ as the client PID. Interrupt it from the live job.
        rc, out = machine.execute(
            """cd /tmp && runuser -u phlip9 -- bash -c '
                exec bench-cpu -- bash -c "kill -INT $$; exec sleep infinity"
            '""",
            timeout=CMD_TIMEOUT,
        )
        assert rc == 130, (rc, out)
        machine.succeed(
            "test ! -d /sys/fs/cgroup/bench.slice",
            check,
            freq_restored,
            timeout=CMD_TIMEOUT,
        )
    except Exception:
        dump_evidence([(machine, [
            "journalctl -b -u bench.slice -u bench-run --no-pager",
            "cat /sys/fs/cgroup/cpuset.cpus.*",
            "cat /sys/devices/system/cpu/cpu2/topology/thread_siblings_list",
        ])])
        raise
  '';
}
