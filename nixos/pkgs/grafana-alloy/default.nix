# Package Grafana Alloy for whole-host profiling on sauna.
#
# The profiling patches preserve labels across process exits, bound profile
# size, and batch pushes to Pyroscope. The journal patch caps Go field
# copies per journal entry.
# see: nixos/mods/o11y/collector/profiling.nix
# see: nixos/mods/o11y/collector/logs.nix
{
  grafana-alloy,
  lib,
}:

# Disable the embedded Beyla binary to skip its release-specific download.
(grafana-alloy.override { withBeyla = false; }).overrideAttrs (
  _finalAttrs: prev: {
    # Apply patches before nixpkgs' custom phase, which ignores the standard
    # patches attribute.
    # see: nixos/tests/o11y-profiling-ebpf.nix
    # see: nixos/tests/o11y-logs-collector.nix
    patchPhase =
      let
        patchFiles = [
          # Keep probes alive. GC can close off-CPU BPF links while Alloy still
          # reports healthy. Fixed upstream in #7688, which ships in 1.23.0
          # (not backported to 1.22.x). Drop the patch once we're on >= 1.23.0.
          # see: https://github.com/grafana/alloy/issues/7675
          # see: https://github.com/grafana/alloy/pull/7688
          ./ebpf-keep-probes-alive.patch

          # Retain exited targets for two report intervals w/ targets_only
          # disabled. Alloy resolves labels at flush. On sauna, ~25% of CPU
          # samples landed in ebpf/unspecified from exited or undiscovered PIDs.
          ./ebpf-keep-exited-targets.patch

          # Aggregate by label set w/ per_pid_profile = false. Per-PID fan-out
          # during Nix builds pushed requests past the collect deadline.
          ./ebpf-per-pid-profile.patch

          # Include source file and frame kind in the pprof location key.
          # Merged profiles can conflate interpreter frames across files.
          ./ebpf-location-source-file.patch

          # Compact equal sample rows and split oversized profiles. Pyroscope
          # validates size before merging rows. Defaults are 8,000 samples and
          # 1 MiB uncompressed per profile.
          ./ebpf-bound-profiles.patch

          # Batch an interval when all receivers support it. Pyroscope acks on
          # segment flush, so separate requests add latency. Split batches at
          # a soft 4 MiB target. Each request retries as a unit.
          ./pyroscope-batch-push.patch

          # Opt-in hooks let VM tests order manual flushes around discovery
          # updates and pending samples.
          ./ebpf-test-hooks.patch

          # Add max_field_size (truncate) + max_entry_size (drop, counted
          # as `NAME=value` after the cut) to loki.source.journal, capping
          # its Go field copies. Upstream copies + JSON-encodes every field
          # whole (journald allows 32 MiB entries, 770 MiB from root), so one
          # huge entry could OOM the shared Alloy unit and crash-loop on its
          # unadvanced cursor. Not capped: libsystemd still decompresses a
          # compressed field whole into a buffer it keeps per open file.
          ./journal-bound-entries.patch
        ];
      in
      lib.concatMapStrings (patch: "patch -p1 < ${patch}\n") patchFiles
      + prev.patchPhase;

    # Patch a local copy of the pinned profiler from nixpkgs' Go proxy.
    preBuild = ''
      profiler=go.opentelemetry.io/ebpf-profiler
      go mod download "$profiler"
      cp -r "$(go list -m -f '{{.Dir}}' "$profiler")" ./ebpf-profiler
      chmod -R u+w ./ebpf-profiler

      # Partial reads of /proc/PID/maps leaked executable refs and filled
      # sauna's stack delta map in ~3 days. Drop this patch once Alloy's
      # profiler includes OpenTelemetry commit 21056b17cbde.
      # see: https://github.com/open-telemetry/opentelemetry-ebpf-profiler/pull/2221
      patch -d ebpf-profiler -p1 < ${./ebpf-release-failed-mappings.patch}

      # A failed trie insert can truncate native stacks. Retry transient
      # failures on rescan and track missing and repaired prefixes.
      # see: https://github.com/open-telemetry/opentelemetry-ebpf-profiler/pull/2266
      patch -d ebpf-profiler -p1 < ${./ebpf-repair-partial-mappings.patch}
      patch -d ebpf-profiler -p1 < ${./ebpf-mapping-prefix-metrics.patch}

      go mod edit -replace="$profiler=./ebpf-profiler"
    '';

    # Run unit tests for our patched packages in-derivation (reuse warm GOCACHE
    # and vendor). `nodocker` to skip container tests.
    postCheck = ''
      go test -p "$NIX_BUILD_CORES" \
        -tags="nodocker,${lib.concatStringsSep "," (prev.tags or [ ])}" \
        github.com/grafana/alloy/internal/component/loki/source/journal/internal/sdjournal \
        github.com/grafana/alloy/internal/component/pyroscope \
        github.com/grafana/alloy/internal/component/pyroscope/ebpf \
        github.com/grafana/alloy/internal/component/pyroscope/ebpf/discovery \
        github.com/grafana/alloy/internal/component/pyroscope/ebpf/reporter \
        github.com/grafana/alloy/internal/component/pyroscope/write \
        go.opentelemetry.io/ebpf-profiler/processmanager
    '';
  }
)
