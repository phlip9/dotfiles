# Reserve one physical core for a single-thread benchmark as phlip9.
#   bench-cpu [--wait SECONDS] [--[no-]pin-freq] -- COMMAND [ARG ...]
#
# Pinning alone leaves the SMT sibling open to competing work. The wrapper
# uses sudo systemd-run to start bench-run.service in an isolated cgroup v2
# partition (systemd 261+). Other slices lose both CPUs. The command runs
# on the first CPU, leaving its sibling idle. Exit or cancellation releases
# both CPUs before the next caller gets the lock.
#
# When pinFreq is enabled (or --pin-freq is passed), ExecStartPre/Post root
# hooks disable intel_pstate turbo on all CPUs and raise the benchmark CPU's
# scaling_min_freq to base_frequency, restoring saved values on exit.
#
# Build first. Each run has a 1 h limit. Only PATH is forwarded from the
# shell. Watch for thermal warnings and check cycles/ref-cycles == 1.00 to
# spot power or AVX throttling below base frequency.
# see: nixos/mods/bench-cpu/bench-cpu.py
{
  config,
  lib,
  phlipPkgs,
  ...
}:
let
  cfg = config.programs.phlip9-bench-cpu;
  cpus = lib.concatMapStringsSep "," toString cfg.cpus;
  systemdRun = lib.getExe' config.systemd.package "systemd-run";
  script =
    builtins.replaceStrings
      [ "@cpus@" "@systemd-run@" "@pin-freq@" "@cpufreq-root@" ]
      [
        cpus
        systemdRun
        (if cfg.pinFreq then "true" else "false")
        cfg.cpufreqRoot
      ]
      (builtins.readFile ./bench-cpu.py);
in
{
  options.programs.phlip9-bench-cpu = {
    enable = lib.mkEnableOption "on-demand SMT core isolation for bench-cpu";
    cpus = lib.mkOption {
      type = lib.types.listOf lib.types.ints.unsigned;
      example = [
        2
        3
      ];
      description = ''
        Two logical CPUs on the same core. Run the command on the first
        and leave its SMT sibling idle. Checked against sysfs at launch.
      '';
    };
    pinFreq = lib.mkEnableOption "base-freq pinning (no_turbo on all CPUs)";
    cpufreqRoot = lib.mkOption {
      type = lib.types.str;
      default = "/sys/devices/system/cpu";
      internal = true;
      description = "Sysfs root for intel_pstate/cpufreq files (test seam).";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = lib.length cfg.cpus == 2 && lib.allUnique cfg.cpus;
        message = "programs.phlip9-bench-cpu.cpus needs two distinct CPU IDs";
      }
    ];

    environment.systemPackages = [
      (phlipPkgs.writeTypedPython3Bin "bench-cpu" { } script)
    ];

    # A top-level partition excludes the pair from all sibling slices.
    systemd.slices.bench = {
      description = "Reserve one core for crypto benches";
      unitConfig.StopWhenUnneeded = true;
      sliceConfig = {
        AllowedCPUs = cpus;
        CPUSetPartition = "isolated";
        MemoryMax = "2G";
        # Fail oversized runs before they thrash shared swap.
        MemorySwapMax = 0;
        TasksMax = 64;
      };
    };
  };
}
