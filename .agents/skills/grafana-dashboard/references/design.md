# Dashboard design

Start with the questions the operator needs to answer. See
[nix-ci.json](../../../../nixos/sauna/grafana/nix-ci.json) for layout and
[overview.json](../../../../nixos/sauna/grafana/overview.json) for Services,
Host health and Status timeline.

## Layout and navigation

- Put current status and impact first. Follow with event history, latency,
  queues and errors. Collapse rarely used runtime and host rows.
- Use `RowsLayout` and a 24-column `GridLayout` per row. Start with six
  4x4 stats per line. Use 2-3 panels per detail line, 7-8 units high.
- Match the default range to event density (CI 7d, HTTP 24h). Give each
  panel a one-sentence description covering units, caveats or an anomaly.
- Use one y-axis per panel. Split different units across panels. Common
  unit ids include `s`, `bytes`, `Bps`, `reqps`, `percentunit` and `short`.
- `Dashboard.follow_overview()` copies `$instance` (one host, default
  `sauna`), reboots, deploys, page/warn alerts and OOM annotations, the
  `o11y` tag and dashboard dropdown (keeps time + vars), 1m refresh and
  shared crosshair. When those change on Overview, rerun it on all
  dashboards and run `just grafana-test`.
- For copied thresholds, oomd limits, names, probe URLs or label shapes,
  leave `Keep in sync: nixos/sauna/grafana/<name>.json "<panel>" (<what>)`
  at the source. Search for `Keep in sync` before changing a source.

## Status

Healthy states stay neutral. Reserve color for anomalies. Check contrast
against Gilded grove (`#1d2220` panels, white text).

- Use `Dashboard.UP_MAP` for UP/DOWN. Healthy tiles are unfilled
  (`colorMode: "background_solid"`, mapping or threshold `transparent`).
  Keep `graphMode: "none"` and show history on a timeline.
- Use dark fills. `dark-red` for down, failed or paging. `dark-orange` for
  warnings, `dark-yellow` for action (reboot), `dark-purple` for unknown.
- Missing data gets explicit UNKNOWN on a tile and a gap in a timeline.
  Only hide an inapplicable unit while the host's node-exporter is up.
  See Overview's `unless on()` and `present_over_time` checks on
  `node_systemd_unit_state`.
- Healthy timeline bars use `#323632`. `fillOpacity` replaces the color's
  alpha, so use solid hex at 100. Use `color.mode: "fixed"` with colored
  mappings. With `mergeValues`, threshold colors bucket values (tooltip
  "1+") and ignore mappings.

## Metrics and events

- Metrics tiles have a background sparkline. Color values with thresholds
  `text`, `orange` (warn), `red` (bad), including gauges and bar gauges.
  Dark neutral bars need `valueMode: "text"` for legible labels.
- Show a range total as per-interval counts with `calc: "sum"`. For means
  and ratios use `running_sum(a) / running_sum(b)` and `lastNotNull`.
  Instant totals over `[$__range]` lose the sparkline.
- For sparse event counts use stacked bars, >= 1h buckets
  (`BARS = {"interval": "1h", "maxDataPoints": 200}`) and a legend table
  with `sum`. For final outcomes use `STATUS_COLORS` (green success, red
  failure, gray cancelled/skipped). Hide a dominant series by default via
  `hidden` (`custom.hideFrom.viz`).
- Compact tiles use one stat panel with a query per tile (legend as tile
  name), `textMode: "value_and_name"`, `wideLayout: false`,
  `graphMode: "none"`, fixed `text` sizes and `byName` overrides for links,
  units and mappings. `byRegexp` is anchored unless written `/.../`.
- Text tiles (version, kernel) use instant `format: "table"`, a label as
  the value (`label_keep(label_copy(x, "release", "kernel"), "kernel")`)
  and `reduceOptions.fields: "/^(kernel|...)$/"`. In a mixed panel Grafana
  builds tables last, so numeric tiles appear first.
