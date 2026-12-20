# niks3 cache server
{
  callPackage,
  sources,
}:
(callPackage (sources.niks3 + "/nix/packages/niks3-server.nix") { })
.overrideAttrs
  (old: {
    patches = (old.patches or [ ]) ++ [
      # Cleanup spurious Postgres ERROR logs. Drop once upstream handles
      # `claimNarinfos` contention without raising `NK301` errors. Keep it
      # simple and just run claim in a transaction.
      #
      # See: <https://github.com/Mic92/niks3/blob/51e30e3dfbd46b0954a885267737a8b1fe30cb6e/server/uploads.go#L559-L603>
      ./claim-transaction.patch
    ];
  })
