# o11y collector: whole-host eBPF profiler (Alloy `pyroscope.ebpf`).
#
#   Alloy (on/off-CPU eBPF) --push--> Pyroscope (local or `collector.remote`)
#
# Samples and symbolizes all host processes, labeled by systemd unit (kernel
# threads as `kernel`). Runs in the shared Alloy unit as the non-root `alloy`
# user with ambient capabilities.
#
# see: ./alloy.nix
# see: ../server/pyroscope.nix
# see: doc/o11y/README.md
{
  config,
  lib,
  ...
}:

let
  cfg = config.services.phlip9-o11y;
  cfgC = cfg.collector;
  cfgA = cfgC.alloy;
  cfgP = cfgC.profiling;

  cfgPyroSrv = config.services.pyroscope.settings.server;

  inherit (import ./lib.nix { inherit config; }) ingest serviceNameRules;

  cfgRemote = cfgC.remote;
  isLocal = cfgRemote == null;

  writeLabel = if isLocal then "local" else "remote";
  writeUrl =
    if isLocal then
      "http://${pyroscopeAddr}"
    else
      "${cfgRemote.url}${ingest.profilesPath}";

  # Alloy string/number literals follow JSON escaping.
  alloyLit = builtins.toJSON;

  alloyConfig = ''
    // Whole-host eBPF profiling (nixos/mods/o11y/collector/profiling.nix).
    // process -> relabel -> pyroscope.ebpf -> pyroscope.write

    // Userspace processes (full /proc scan; skips exe-less kernel threads).
    discovery.process "all" {
      refresh_interval = ${alloyLit cfgP.refreshInterval}

      discover_config {
        cgroup_path = true
        exe         = true
        // Unused; skip /proc reads.
        commandline  = false
        container_id = false
        cwd          = false
        uid          = false
        username     = false
      }
    }

    // Map cgroup -> service_name and exe -> basename (non-__ labels export).
    discovery.relabel "units" {
      targets = discovery.process.all.targets

    ${serviceNameRules {
      source = "__meta_process_cgroup_path";
      prefix = "0::";
      # Fallback for scopes, machine.slice, etc.; matches targets_only=false.
      fallback = "ebpf/unspecified";
    }}

      // Strip path, Nix `.foo-wrapped` wrapper, and ` (deleted)` suffix.
      rule {
        source_labels = ["__meta_process_exe"]
        regex         = `.*/(?:\.([^/]+)-wrapped|([^/]+?))(?: \(deleted\))?`
        target_label  = "exe"
        replacement   = "$1$2"
      }
    }

    // Kernel threads have no exe (skipped above) and live in root cgroup 0::/.
    discovery.process "kernel" {
      refresh_interval = ${alloyLit cfgP.refreshInterval}

      discover_config {
        cgroup_path  = true
        exe          = false
        commandline  = false
        container_id = false
        cwd          = false
        uid          = false
        username     = false
      }
    }

    discovery.relabel "kernel" {
      targets = discovery.process.kernel.targets

      rule {
        source_labels = ["__meta_process_cgroup_path"]
        regex         = "0::/"
        action        = "keep"
      }

      rule {
        target_label = "service_name"
        replacement  = "kernel"
      }
    }

    pyroscope.ebpf "host" {
      // Last target per pid wins, so "units" overrides "kernel".
      targets = array.concat(
        discovery.relabel.kernel.output,
        discovery.relabel.units.output,
      )
      forward_to = [pyroscope.write.${writeLabel}.receiver]

      // Undocumented flag: false profiles short-lived processes as
      // `ebpf/unspecified`; exited procs keep targets for 2 intervals
      // (our patch).
      targets_only = false

      sample_rate       = ${toString cfgP.sampleRate}
      collect_interval  = ${alloyLit cfgP.collectInterval}
      off_cpu_threshold = ${alloyLit cfgP.offCpuThreshold}

      // Drop pid label to avoid high cardinality (e.g. nix builds).
      pid_label = false
      // Patched flag (nixos/pkgs/grafana-alloy).
      per_pid_profile = ${lib.boolToString cfgP.perPidProfile}
      // Strip C++/Rust params and template args to merge overloads.
      demangle = "simplified"

      ${lib.optionalString cfgP.testHooks ''
        // Patched test-only HTTP endpoints.
        test_hooks = true
      ''}

      // Persist symbol cache across restarts (default /tmp/symb-cache is lost
      // to PrivateTmp).
      symb_cache_path = "/var/cache/alloy/symb-cache"
      // Unused; default true tries to pin /sys/fs/bpf/otel (root 0700 -> WARN).
      obi_process_context_enabled = false
    }

    // Synchronous batched push per interval (our patch) with no queue so slow
    // pushes don't pile up. Pyroscope can partially ingest a failed request, so
    // only retry failures unlikely to have stored data.
    pyroscope.write ${alloyLit writeLabel} {
      endpoint {
        url = ${alloyLit writeUrl}
    ${cfgA.remoteAuth}
        // Give the first attempt the full interval so timed-out pushes (which
        // may still have been stored) aren't retried.
        remote_timeout = ${alloyLit cfgP.collectInterval}
        // Skip retrying Connect ResourceExhausted (other series in the batch
        // may already be stored).
        retry_on_http_429 = false
        // Retry transient errors (5xx, restarts) up to 3x within the interval.
        max_backoff_retries = 3
        min_backoff_period  = "1s"
        max_backoff_period  = "4s"
      }
      external_labels = {
        host_name = ${alloyLit cfgP.hostLabel},
      }
    }
  '';

  pyroscopeAddr =
    "${cfgPyroSrv.http_listen_address}:" + toString cfgPyroSrv.http_listen_port;

  # Minimal non-root caps for eBPF profiling (CAP_SYS_RESOURCE is replaced by
  # LimitMEMLOCK=infinity). Note that BPF + PERFMON + SYS_PTRACE can read
  # arbitrary memory (~root-equivalent); running non-root still adds FS,
  # syscall, and namespace confinement.
  alloyCaps = [
    "CAP_BPF" # load BPF progs + maps (fatal without)
    "CAP_PERFMON" # perf events, tracepoints, kprobes (fatal without)
    "CAP_SYS_PTRACE" # /proc/<pid>/{exe,maps,root}, process_vm_readv
    "CAP_CHECKPOINT_RESTORE" # /proc/<pid>/map_files (else silent [unknown])
    "CAP_DAC_READ_SEARCH" # tracefs + map_files (else silent [unknown])
    "CAP_SYSLOG" # /proc/kallsyms with kptr_restrict=1 (fatal without)
  ];
in
{
  options.services.phlip9-o11y.collector.profiling = {
    enable = lib.mkEnableOption "host eBPF profiling (Alloy -> Pyroscope)";

    sampleRate = lib.mkOption {
      type = lib.types.ints.positive;
      default = 49;
      description = ''
        On-CPU samples per second per CPU (odd to avoid lockstep aliasing).
      '';
    };

    offCpuThreshold = lib.mkOption {
      type = lib.types.numbers.between 0 1;
      default = 0.02;
      description = ''
        Probability (0 to 1) of sampling blocked thread stacks, weighted by
        block time. Set to 0 to disable; CPU cost scales with context switch
        rate.
      '';
    };

    collectInterval = lib.mkOption {
      type = lib.types.str;
      default = "15s";
      description = ''
        Profile collection and push interval (also the per-push timeout).
      '';
    };

    perPidProfile = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Push one profile per (labels, pid) like upstream instead of merging by
        labels. Pyroscope merges them on ingest anyway; false avoids ~600-850
        short-lived nix-build series per 15s on sauna.
      '';
    };

    refreshInterval = lib.mkOption {
      type = lib.types.str;
      default = "2s";
      description = ''
        How often to rescan /proc for unit labels (~1.5ms/scan). Unseen
        processes land in `ebpf/unspecified` (~28% at 10s, ~5% at 2s, ~2.5%
        at 1s during sauna nix builds).
      '';
    };

    # `host_name` matches logs (OpenTelemetry resource names, underscore
    # spelling). Keep in sync with `host_name=~"$instance"` in Grafana
    # dashboards.
    #
    # see: nixos/sauna/grafana/profiling.json
    hostLabel = lib.mkOption {
      type = lib.types.str;
      default = config.networking.hostName;
      defaultText = lib.literalExpression "config.networking.hostName";
      description = "`host_name` label attached to every profile.";
    };

    testHooks = lib.mkOption {
      type = lib.types.bool;
      default = false;
      internal = true;
      description = ''
        Expose unauthenticated test-only flush/hold/inspect endpoints under
        `/api/v0/component/pyroscope.ebpf.host/` (our Alloy patch). Holding a
        flush stalls profiling.
      '';
    };
  };

  config = lib.mkIf (cfgC.enable && cfgP.enable) {
    assertions = [
      {
        assertion = cfg.server.profiling.enable || !isLocal;
        message = ''
          phlip9-o11y: collector.profiling.enable needs a sink:
          server.profiling.enable on the same host, or collector.remote.
        '';
      }
    ];

    services.phlip9-o11y.collector.alloy.pipelines.profiling = alloyConfig;

    # Profiler-only privileges and sandbox exceptions on the shared Alloy unit.
    systemd.services.alloy.serviceConfig = {
      AmbientCapabilities = alloyCaps;
      CapabilityBoundingSet = alloyCaps;
      # Needed to raise RLIMIT_MEMLOCK for BPF maps without CAP_SYS_RESOURCE.
      LimitMEMLOCK = "infinity";

      # Persistent symbol cache (`symb_cache_path`).
      CacheDirectory = "alloy";
      CacheDirectoryMode = "0700";

      # Required for /proc/kallsyms: ProtectKernelLogs drops CAP_SYSLOG and
      # ProtectKernelTunables masks kallsyms with 0000 (both fatal).
      # ProcSubset=pid (hides kallsyms) and PrivateUsers (userns-scoped caps)
      # also break profiling; ProtectProc=invisible is a no-op with
      # CAP_SYS_PTRACE.
      ProtectKernelLogs = false;
      ProtectKernelTunables = false;
      RestrictAddressFamilies = [
        # Receive kobject uevents on module load/unload (avoids stale syms).
        "AF_NETLINK"
      ];
      # Drop @privileged first, then re-allow bpf and perf_event_open.
      SystemCallFilter = [
        "@system-service"
        "~@privileged"
        "bpf perf_event_open"
      ];
      # Return EPERM instead of SIGSYS if Alloy attempts a tracefs mount(2).
      SystemCallErrorNumber = "EPERM";
    };
  };
}
