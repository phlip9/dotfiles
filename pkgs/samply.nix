# `samply` - command-line sampling profiler for macOS and Linux
{
  rustPlatform,
  fetchFromGitHub,
  nix-update-script,
}:
rustPlatform.buildRustPackage (finalAttrs: {
  pname = "samply";
  version = "0.13.1-unstable-${builtins.substring 0 8 finalAttrs.src.rev}";

  src = fetchFromGitHub {
    owner = "mstange";
    repo = "samply";
    rev = "0827c70836c30697aca6adec0c038ed9e2fe78a1";
    hash = "sha256-KkG088vTGKtqOMBoBe+4GrKlyy1arUEWaCgWD/KFzQs=";
  };

  cargoHash = "sha256-Jn/iihxhCbWJCGcP2AuR588p5bY+DFD9iz7T7cn/e9o=";

  cargoBuildFlags = "-p samply --bin samply";

  passthru.updateScript = nix-update-script {
    extraArgs = [ "--version=branch=main" ];
  };
})
