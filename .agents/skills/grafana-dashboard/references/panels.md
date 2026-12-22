# Grafana panels

## Schema and editing

Git Sync manifests live in `nixos/sauna/grafana/<uid>.json`. Use
`apiVersion: dashboard.grafana.app/v2`, `kind: Dashboard`, `metadata.name` =
uid. [dash.py](../scripts/dash.py) writes Git Sync's JSON and checks layout
refs and row widths.

- `spec.elements.<key>` holds a `Panel`. `spec.layout` places panels by
  `ElementReference` via RowsLayout, GridLayout, TabsLayout or
  AutoGridLayout. `spec.variables[]` holds variables.
- For a viz without a builder (gauge, table, etc.), copy a nearby panel
  or use `node-exporter-full.json` for examples. Grafana ignores unknown
  options. A schema dry run misses invalid layout refs and some enums.
- MCP `get_dashboard_property` uses `$.elements["stat-up"]`. Patch an
  unmanaged Scratch copy only (`scratch-*` in `scratch`) with
  `update_dashboard {uid, operations}`. Use dot paths like
  `$.elements.stat-up.spec.vizConfig.spec.options.colorMode`. Adding
  `$.elements.panel-99` also needs a layout item, e.g.
  `$.layout.spec.rows[1].spec.layout.spec.items/-`.
- Each panel query in `.spec.data.spec.queries[]` wraps a `.spec.query`
  with `kind: DataQuery`, `version: v0`, plugin `group`, `datasource.name`
  and plugin-specific `spec`. `/api/ds/query` expands `$__interval` etc.
  server-side. `just grafana-queries` fills dashboard variables from saved
  values. Check variables against live options in Scratch.

## VictoriaMetrics

Group `victoriametrics-metrics-datasource`, datasource `${DS_PROMETHEUS}`
(default `victoriametrics`). Use `spec.expr` for MetricsQL. See
[metrics](../../o11y/references/metrics.md) for discovery and semantics.

- Use `add_matcher(expr)` to apply `instance=~"$instance"` to host series.
  Pin `job="<name>"` on shared metrics like `go_*` and `process_*`.
  Probes use the URL as `instance`. Label server-only panels explicitly
  when they ignore host selection, e.g. Pyroscope storage.
- Check history with `count_over_time(up{job="<job>"}[1d])` over 14d.
  For pending-only series, use `noValue` for idle. Only fill with
  `or vector(0)` when absence means zero and coverage is known.
- For event counts, exclude in-progress statuses. A shrinking gauge
  (e.g. DB row count after cleanup) needs `pos_delta` for positive 1m
  changes. Panel step must be >= 1m. Use `increase` for real counters.
- For work outside a process (e.g. GC oneshot), check
  `node_systemd_unit_state` and `node_systemd_timer_last_trigger_seconds`.

```promql
# Per interval
sum(increase(x_total[$__interval]))
# Per second
sum by (route) (rate(x_total[$__rate_interval]))
# Histogram p95
histogram_quantile(0.95, sum by (route, le) (rate(x_bucket[$__rate_interval])))
# Seconds since last trigger
time() - node_systemd_timer_last_trigger_seconds{name="foo.timer"}
```

## VictoriaLogs

Group `victoriametrics-logs-datasource`, fixed datasource `victorialogs`.
See `logs.json`, the Logs row of `nginx.json` and
[LogsQL](../../o11y/references/logs.md). A UI resave leaves query specs
alone.

- `spec.expr` holds LogsQL. Use `queryType: "instant"` with `maxLines` for
  lines, `stats` for one value over the range and `statsRange` for
  `| stats by (f) ...` per step (legend `{{f}}`). `hits` gives raw JSON
  legends. Builders include `Dashboard.logs` and `stat` / `timeseries`
  with `logs=...`.
- `statsRange` step = max(`queryOptions.interval`, range / `maxDataPoints`).
  It rounds the range out to whole steps, so totals can include extra rows.
  Use bars for empty buckets (gaps), 5m for volume, >= 15m for sparse
  errors. Cap noisy series via `f:in(<same filters> | top 10 by (f) |
  fields f)` before `| stats by (f)`. This rescans the panel range.
- For nginx 5xx use `count() if (http.response.status_code:range[500,600))`.
  A prefix regex in the conditional count missed rows in a sauna replay.
- End line queries with `" | delete " + LOG_DELETE` to hide noisy fields
  and retain `_stream` and `_stream_id` for context. Set `displayedFields`
  to `["service_name", "___LOG_LINE_BODY___"]`. `level` sets the color.
- `logs_units("nginx.service")` includes PID 1's `UNIT` events. Use
  templates like `getty@.service` for all instances. Keep `logs_stream`
  filters at top level for the stream index. Scope exclusions to the noisy
  unit, e.g. `NOT (service_name:="nixbot" ~"GET /(metrics)? HTTP")`.
- Use `logs_field_var` or `custom_var` with `allValue: "*"`. Write
  `f in($var)` for streams or `f:in($var)` for fields. They expand to
  `in("a","b")` or `in(*)` for All. Bare multi `$var` expands to `a OR b`.
  `text_var` with `(* $search)` allows empty input. Values are raw LogsQL,
  so unbalanced input can break parsing or change the filter.
- `logs_link(*service_names, level=...)` links to `/d/logs` keeping time
  and host while URL-encoding service names and levels.
- For OTLP push errors use Alloy's `http_client_request_duration_seconds_count`
  by `http_response_status_code` and `error_type` as in `logs.json`.
  `vl_http_errors_total` omits OTLP pushes and `/select/logsql/*` reads.
- `grafana-queries` skips regex substitutions (`:~"$var"`) and All when
  live options are required. Verify those in the UI.

## Pyroscope

Group `grafana-pyroscope-datasource`, fixed datasource `pyroscope`. See
`profiling.json` and [profile types](../../o11y/references/profiles.md).

- Set `spec.profileTypeId` and `labelSelector`, e.g.
  `{service_name=~"${service_name:raw}", host_name=~"$instance"}`. Set
  `allValue: ".+"`. The plugin interpolates raw values. `:regex` escapes
  `/` in labels like `user/firefox` as `\/`, which breaks selector parsing.
- Flamegraph uses `queryType: "profile"` with `groupBy: []`. Scope by unit.
  `maxNodes: 16384` can fold half a whole-host profile into `other`. Avoid
  huge limits (1M nodes can take ~1 GiB RSS).
- Timeseries uses `queryType: "metrics"`, e.g. `groupBy: ["exe"]` and
  `limit: 10`. CPU is in cores (CPU s/s). Missing samples yield gaps.
  Set `queryOptions.interval` (e.g. `1m`) or expect a 15s min step.
- For the service dropdown use `type: "labelValue"` and
  `labelName: "service_name"`. Its editor lacks a selector. In
  `profiling.json` the variable's `profileTypeId` is
  `"process_cpu:cpu:nanoseconds:cpu:nanoseconds\", host_name=\"$instance"`.
  The plugin interpolates `{__profile_type__="<profileTypeId>"}` so the
  options refresh per host. Picking the type in the UI drops the matcher.
  After plugin upgrades, check that the hosts offer different units.
