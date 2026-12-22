# Snapshot the two collectors for offline comparison with observed targets.
# Regenerate in this dir with nix eval --json -f inventory.nix | jq > inventory.json
let
  inherit (import ../../../.. { }) nixosConfigs;
  jobs =
    host:
    builtins.attrNames
      nixosConfigs.${host}.config.services.phlip9-o11y.collector.scrapeConfigs;
in
{
  sauna = jobs "sauna";
  phlipdesk = jobs "phlipdesk";
  inherit (nixosConfigs.sauna.config.services.phlip9-o11y.server) probes;
}
