# Package mcp-grafana ahead of nixpkgs for VictoriaLogs log queries.
#
# Pin 2.3.0 for two VictoriaLogs fixes in the `loki` tools. 2.2.0 instant
# queries return no rows, and label tools w/o start/end scan all retention.
# Drop the override once nixpkgs ships >= 2.3.0.
# see: .mcp.json
{
  fetchFromGitHub,
  mcp-grafana,
}:

mcp-grafana.overrideAttrs (
  finalAttrs: prev: {
    version = "2.3.0";

    src = fetchFromGitHub {
      owner = "grafana";
      repo = "mcp-grafana";
      tag = "v${finalAttrs.version}";
      hash = "sha256-T2/mFqlJFPc0eh3bhPMD87OYBYGLLBqzpZlxf6Rl6uo=";
    };

    vendorHash = "sha256-f11QYSBm6+2+hcHGoPIvV8xKsTFryQ+ecPJdS1ZxTsY=";
  }
)
