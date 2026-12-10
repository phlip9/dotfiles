# rbitcoin - Bitcoin full node + Electrum + Esplora server, written in Rust.
#
# Wraps upstream's crane package (`<rbitcoin>/nix/rbitcoin.nix`). We build
# against our nixos-unstable `pkgs`, so this is the dynamic glibc build, not
# upstream's static musl release build.
{
  callPackage,
  cmake,
  lib,
  pkg-config,
  pkgs,
  runCommandCC,
  sources,
  stdenv,
}:

let
  craneLib = import sources.crane { inherit pkgs; };

  # Keep symbols + frame pointers for the eBPF profiler (Alloy
  # `pyroscope.ebpf`). Function names come from the on-disk `.symtab`, and
  # upstream strips it (`-C strip=symbols`). Unwinding works w/o frame
  # pointers (`.eh_frame`), but FPs make it cheaper and match nixpkgs,
  # whose `buildRustPackage` sets them via `cargoSetupHook`; crane doesn't.
  #
  # Upstream's `commonRUSTFLAGS` is a `let` binding, so patch the RUSTFLAGS
  # env vars on every crane builder call instead. This covers both the deps
  # layer (`buildDepsOnly`) and the app layer (`buildPackage`), so the app
  # build reuses a deps layer w/ matching flags. `strip=debuginfo` keeps
  # `.symtab` but still drops DWARF.
  patchRustflags =
    flags:
    assert lib.assertMsg (lib.hasInfix "-C strip=symbols" flags)
      "rbitcoin: upstream RUSTFLAGS changed: ${flags}";
    builtins.replaceStrings [ "-C strip=symbols" ] [ profilingFlags ] flags;
  profilingFlags = "-C strip=debuginfo -C force-frame-pointers=yes";
  isRustflagsVar =
    name: builtins.match "(CARGO_TARGET_.*_)?RUSTFLAGS" name != null;
  patchArgs = lib.mapAttrs (
    name: value: if isRustflagsVar name then patchRustflags value else value
  );
  profilingCraneLib = craneLib.overrideScope (
    final: prev: {
      buildDepsOnly = args: prev.buildDepsOnly (patchArgs args);
      buildPackage = args: prev.buildPackage (patchArgs args);
    }
  );

  rbitcoin = callPackage (sources.rbitcoin + "/nix/rbitcoin.nix") {
    craneLib = profilingCraneLib;
  };

  # Our patches. They only touch workspace crate sources, not manifests, so
  # the crane deps layers (built from a dummy source) stay valid w/o them.
  patches = [
    # Report readiness + phase to systemd (`Type=notify`). See
    # nixos/mods/rbitcoin.nix.
    ./sd-notify.patch
    # Run `--startup-notify` once `/readyz` first answers ok and every
    # Electrum + Esplora listener is bound, not at tip entry. Pending
    # upstream commit 7b1b4971f, w/o its docs/, nix/, and TESTING.md hunks,
    # which the build source omits.
    ./startup-notify-ready.patch
  ];

  # Upstream's package skips tests. Run the product crates' tests in a
  # separate derivation, so package builds don't pay for a second compile.
  # Like upstream CI, use the `test` profile, since test-only helpers are gated
  # on `debug_assertions`. Own deps layer caches the `test` profile deps.
  cargoTestArgs = {
    inherit (rbitcoin) src version;
    pname = "rbitcoin";
    strictDeps = true;
    # Upstream's `nix/rbitcoin.nix` needs `cmake` (for `libmimalloc-sys2`) and
    # `pkg-config`.
    nativeBuildInputs = [
      cmake
      pkg-config
    ];
    CARGO_PROFILE = "test";
    cargoExtraArgs = toString [
      "--locked"
      "-p rbitcoin-node"
      "-p rbitcoin-cli"
      "-p rbitcoin-store"
    ];
  };
  cargo-test = craneLib.cargoTest (
    cargoTestArgs
    // {
      inherit patches;
      cargoArtifacts = craneLib.buildDepsOnly (
        cargoTestArgs // { pname = "rbitcoin-test"; }
      );

      # Only need the test result, not the `target/` dir.
      doInstallCargoArtifacts = false;

      meta.platforms = rbitcoin.meta.platforms;
      # Some rbitcoin tests intentionally `process.abort()`. These show up as
      # scary systemd-coredump logs. Silence these logs with this LD_PRELOAD.
      "CARGO_TARGET_${stdenv.hostPlatform.rust.cargoEnvVarTarget}_RUNNER" =
        "env LD_PRELOAD=${noCoredumpPreload}";
    }
  );

  # Marks each test process non-dumpable, so the kernel skips the coredump.
  noCoredumpPreload = runCommandCC "rbitcoin-test-no-coredump.so" { } ''
    $CC -shared -fPIC -x c -o $out - <<'EOF'
    #include <sys/prctl.h>
    __attribute__((constructor)) static void no_coredump(void) {
      prctl(PR_SET_DUMPABLE, 0, 0, 0, 0);
    }
    EOF
  '';
in
rbitcoin.overrideAttrs (prev: {
  patches = (prev.patches or [ ]) ++ patches;

  passthru = (prev.passthru or { }) // {
    # Sends `READY=1` to systemd. nixos/mods/rbitcoin.nix only sets
    # `Type=notify` for packages w/ this flag.
    sdNotify = true;
    tests = (prev.passthru.tests or { }) // {
      inherit cargo-test;
    };
  };
})
