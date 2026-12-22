# Query Pyroscope from collector hosts without installing its server.
# Copy the pinned client. A symlink keeps both binaries in the closure.
{
  lib,
  pyroscope,
  runCommand,
}:
runCommand "pyroscope-profilecli-${pyroscope.version}"
  {
    disallowedReferences = [ pyroscope ];
    meta.mainProgram = "profilecli";
  }
  ''
    install -Dm755 ${lib.getExe' pyroscope "profilecli"} "$out/bin/profilecli"
  ''
