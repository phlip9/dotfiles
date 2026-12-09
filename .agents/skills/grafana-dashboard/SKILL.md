---
name: grafana-dashboard
description: Use before any Grafana work on grafana.phlip9.com, incl. every mcp-grafana tool call - querying metrics, profiles, or logs, reading dashboards, and designing, building, updating, or promoting dashboards (nixos/sauna/grafana/*.json, Git Sync from master, Scratch-folder previews)
---

# grafana

`grafana.phlip9.com`: Grafana 13 OSS, VictoriaMetrics (metrics) + Pyroscope
(profiles, see [Profiles](#profiles)) + VictoriaLogs (logs, see
[Logs](#logs)) datasources, dashboards Git Sync'd from `master`. Basics apply
to any Grafana work; the rest is for building and changing dashboards.

Hosts (`instance=<host>` on metrics, `host_name=<host>` on profiles and
logs):

- `sauna`: the server (VictoriaMetrics, Pyroscope, VictoriaLogs, Grafana,
  vmalert, Alertmanager, blackbox, all services) + its own collector.
- `phlipdesk`: NAT'd desktop, collector only (jobs `node-exporter`,
  `nixos-exporter`, `vmagent`, `alloy`), no alerts, may be off/suspended:
  gaps are normal. Data since 2026-11-21.
- Collector: each host's `vmagent` scrapes its jobs and remote-writes to
  VictoriaMetrics (no VM-side scraping); Alloy pushes profiles to Pyroscope
  and its journal to VictoriaLogs.

## Basics

- **Never write outside Scratch.** Every server-side save of a synced dashboard
  (UI, API, mcp `update_dashboard`) is a commit on `master`. Only write
  unmanaged `scratch-*` copies in the folder uid `scratch`. The `just
  grafana-*` tools enforce this; for mcp writes, you do.
- Metrics datasource: `{"type": "victoriametrics-metrics-datasource", "uid":
  "victoriametrics"}` (PromQL + MetricsQL). `victoriametrics` is the
  `datasourceUid` for mcp `query_prometheus` / `list_prometheus_*`.
- Logs datasource: `{"type": "victoriametrics-logs-datasource", "uid":
  "victorialogs"}` (LogsQL, not LogQL), see [Logs](#logs).
- Schema: v2 only. Panels in `spec.elements.<key>` (kind `Panel`), placed by
  `spec.layout` (RowsLayout, GridLayout, TabsLayout, AutoGridLayout items ->
  `ElementReference`), variables in `spec.variables[]`. A panel query:
  `{"kind": "DataQuery", "group": "victoriametrics-metrics-datasource",
  "version": "v0", "datasource": {"name": "${DS_PROMETHEUS}"}, "spec": {"expr":
  "..."}}` (the dashboard's datasource variable).
- Manifests: one per dashboard, `nixos/sauna/grafana/<name>.json` =
  `{"apiVersion": "dashboard.grafana.app/v2", "kind": "Dashboard", "metadata":
  {"name": <uid>}, "spec": ...}` in Git Sync's Go-style JSON. A push to
  `master` updates the live dashboard within seconds.
- Reading: map first w/ `just grafana-outline [--queries] FILE|UID` (or mcp
  `get_dashboard_summary`), then `jq` on repo files, or mcp
  `get_dashboard_property` / `get_dashboard_panel_queries` on live ones. Avoid
  `get_dashboard_by_uid` on big dashboards (node-exporter-full is 750 KiB).
- Links for the user: mcp `generate_deeplink` or
  `https://grafana.phlip9.com/d/<uid>`.

## Workflow

New or reworked dashboard:

1. discover: metrics, labels, semantics, history
2. design: questions -> rows -> panels; confirm scope w/ user if fuzzy
3. build: generator script -> manifest -> `just grafana-push`
4. verify: `just grafana-queries`, `just grafana-screenshot`, look at it
5. iterate w/ the user on the Scratch copy
6. `just grafana-resave` -> `just grafana-promote` -> commit

Changing an existing dashboard (one query, a new panel, a new row): see
[Update an existing dashboard](#update-an-existing-dashboard).

## Tools

| what | how |
|---|---|
| map a dashboard | `just grafana-outline [--queries] FILE\|UID...` (rows -> id, key, viz, geometry, title, exprs) |
| explore metrics | mcp-grafana `list_prometheus_metric_names`, `query_prometheus`, `list_prometheus_metric_metadata` (TYPE/HELP) |
| seed/replace Scratch copy | `just grafana-push [--force] FILE [scratch-uid]` (default `scratch-<stem>`; any size; creates folder; refuses if someone saved the copy since FILE's last push/promote, or FILE was never synced w/ it) |
| edit a manifest file | `dash.py`: `Dashboard.load(FILE)` ... `.write(FILE)` (diff = only your edits) |
| patch Scratch copy | mcp `update_dashboard {uid, operations}` (keeps the user's UI edits) |
| run all panel queries | `just grafana-queries [--from now-7d] FILE\|UID...` (ok / EMPTY / FAIL) |
| look at it | `just grafana-screenshot UID [--from now-7d] [--expand] [--panel ID] -o tmp/x.png`, then Read the PNG |
| fill in UI defaults | `just grafana-resave scratch-<x>` (headless UI Save of the copy) |
| schema dry-run | `just grafana-check FILE` |
| keep result | `just grafana-promote scratch-<x> nixos/sauna/grafana/<x>.json` |

Scratch work lives in `tmp/<name>/` (gitignored). Auth for all `just
grafana-*`: `~/.config/grafana/mcp-sa-token` (Editor service account).

## 1. Discover

- List the job's metrics: `count by (__name__) ({job="<job>"})`, instant.
  Scrape jobs: `phlip9-o11y.collector.scrapeConfigs.<job>`, defined in
  `nixos/mods/o11y/{collector,server}/*.nix` (1m interval).
- Check TYPE/HELP w/ `list_prometheus_metric_metadata`. Don't trust names:
  read the exporter source when semantics matter. Pinned sources:
  `nix eval --raw -f . sources.<name>.outPath`, then grep for the metric.
- Watch for:
  - gauges that act like counters but shrink (DB row counts w/ retention
    cleanup, ex: nixbot): use `pos_delta` (below), never `increase()`.
  - metrics w/o samples when idle (ex: `*_oldest_age_seconds` only while
    work is pending): `noValue` text, or `or vector(0)` for stats.
  - transient status labels (`pending`, `running`, `building`): filter
    them out of "results per interval" charts.
  - in-process metrics that don't cover out-of-process work (ex: a GC
    oneshot unit): use node-exporter systemd metrics
    (`node_systemd_unit_state`, `node_systemd_timer_last_trigger_seconds`).
- Check history depth: `count_over_time(up{job="<job>"}[1d])` over 14d.
- Run candidate queries w/ `query_prometheus` and sanity-check numbers
  before building panels on them.

## 2. Design

Answer the operator's questions top-down: "is it up / healthy?" (stat
row), "what happened?" (events over time), "why?" (latency, queues,
errors), "is the host OK?" (runtime row, collapsed).

Conventions (see `nixos/sauna/grafana/nix-ci.json` as the reference):

- Shared by every dashboard, copied from `overview.json` (the source of
  truth) by `d.follow_overview()`: `$instance` var (one host, default
  `sauna`), overview's annotations (reboots, deploys, page/warn alerts, OOM
  kills), `o11y` tag + "Dashboards" dropdown (keeps time + vars), 1m
  refresh, shared crosshair. Every series selector filters
  `instance=~"$instance"` (`add_matcher(expr)` adds it). Pin a job w/
  `job="<name>"`, no job picker: `process_*`/`go_*` exist on every job.
  Exception: server-only parts on a per-host dashboard (ex: Pyroscope on
  profiling) select by `job` w/o `instance`, so they show the server for
  any host; say so in the title/legend (`(server)`, `all hosts`).
  Overview's shared parts changed? Rerun `follow_overview()` on every
  dashboard: `just grafana-test` fails until they all match.
- `RowsLayout`; each row a `GridLayout`, 24 columns. Overview row first:
  stat tiles w=4 h=4, 6 per line. Detail rows: 2-3 panels per line, h=7-8.
  Collapse rarely used rows (runtime/host).
- Every panel gets a 1-sentence `description` (units, caveats, what an
  anomaly looks like).
- Stats: background sparkline on metric tiles. Metric tiles color the
  value, not the fill: thresholds `text`, then `orange` warn, `red` bad;
  never green (also for gauges, bar gauges).
- Status displays (UP/DOWN tiles, health strips, state timelines):
  neutral when healthy, color only for anomalies. A glance w/ no color
  anywhere = all OK.
  - Healthy: no color. Tiles unfilled (mapping/threshold color
    `transparent` + `colorMode: "background_solid"`), plain values
    (`text`). Timeline bars `#323632` (the Gilded grove selected-nav gray)
    w/ `fillOpacity: 100` + `color.mode: "fixed"`.
  - Anomalies: the palette's dark shades, readable w/ white text:
    `dark-red` down/failed/paging, `dark-orange` warn, `dark-yellow` needs
    action (ex: reboot), `dark-purple` unknown/no data. No bright `orange`
    or `yellow` fills: white text on them is unreadable.
  - No data is never healthy: an explicit UNKNOWN (purple) on tiles; on
    timelines, leave the step empty.
  - Absent on the host = hidden, no data = UNKNOWN: drop a check whose
    unit the host doesn't have, but only while its node-exporter is up
    (overview's per-check `unless on()` gate on
    `present_over_time(node_systemd_unit_state{name=...})`).
  - Status tiles: `graphMode: "none"`, history lives in a timeline.
  - Reference: `nixos/sauna/grafana/overview.json` (Services, Host health,
    Status timeline). `Dashboard.UP_MAP` follows this.
- Range totals in stats: per-interval counts + `calc: "sum"`; ratios and
  means as running ratios (`running_sum(a) / running_sum(b)`) w/
  `lastNotNull`. Don't use `[$__range]` instant queries: no sparkline.
- Event counts: stacked bars, >= 1h buckets (`queryOptions: {interval:
  "1h", maxDataPoints: 200}`), legend table w/ `sum`.
- Event-count series (charts, not status displays): succeeded green,
  failed red, cancelled/skipped gray (`STATUS_COLORS`). Hide a dominating
  series by default (`custom.hideFrom.viz`).
- One y-axis per panel; different units -> separate panels.
- Units: `s`, `bytes`, `Bps`, `reqps`, `percentunit`, `short`.
- Datasource via the `DS_PROMETHEUS` DatasourceVariable, like the others.
- Default time range matches event density (CI: 7d; HTTP: 24h).
- Values copied from config (alert thresholds, oomd limits, unit/job
  names, probe URLs, metric label shapes): dashboard JSON can't hold
  comments, so add `Keep in sync: nixos/sauna/grafana/<x>.json "<panel>"
  (<what>)` at the source. When changing such a source, `rg 'Keep in sync'`
  near it and update the dashboard too.

## 3. Build

Write `tmp/<name>/gen.py` using the builder library:

```python
import sys
sys.path.insert(0, ".agents/skills/grafana-dashboard/scripts")
from dash import BARS, STATUS_COLORS, Dashboard, add_matcher, color, hidden, pos_delta, thresholds
```

See the `scripts/dash.py` docstrings: `Dashboard.follow_overview`, `.stat`,
`.timeseries`, `.panel` (any other viz, raw options), `.row`, `.write(path,
uid=...)`, and `add_matcher`. For logs: [Logs panels](#logs-panels). It
validates element refs + row widths and writes Grafana's own JSON formatting.
Then:

```bash
$ python3 tmp/<name>/gen.py           # writes tmp/<name>/<name>.json
$ just grafana-check tmp/<name>/<name>.json
$ just grafana-push tmp/<name>/<name>.json
```

Never hand-write a big spec into a tool call, and never pass large JSON
via curl `-d "$(...)"` (argv limit): use files + `--data-binary @file`.

MetricsQL patterns (VictoriaMetrics):

```promql
# events from a shrinking gauge, per panel interval (dash.pos_delta)
sum by (status) (sum_over_time(clamp_min(delta(x{status=~"ok|failed"}[1m]), 0)[$__interval:1m]))
# running success rate over the dashboard range (stat sparkline + value)
running_sum(sum(OK_EVENTS)) / running_sum(sum(ALL_EVENTS))
# real counter, per interval / per second
sum(increase(x_total[$__interval]))
sum by (route) (rate(x_total[$__rate_interval]))
# latency quantile from a histogram
histogram_quantile(0.95, sum by (route, le) (rate(x_bucket[$__rate_interval])))
# time since a systemd timer fired
time() - node_systemd_timer_last_trigger_seconds{name="foo.timer"}
```

## 4. Verify (before showing the user)

```bash
$ just grafana-queries --from now-7d scratch-<name>
$ just grafana-screenshot scratch-<name> --from now-7d --expand -o tmp/<name>/full.png
$ just grafana-screenshot scratch-<name> --panel 14 -o tmp/<name>/p14.png
```

- No `FAIL`. Explain every `EMPTY` (idle metric -> `noValue`; else fix).
- Read the PNGs. Check: tile values plausible, legends not truncated, colors
  match status meaning, no near-empty panels, bars readable, row heights
  balanced. Tall full-page shots get downscaled when read; use `--panel ID`
  (element `.spec.id`) for detail.
- The default `--width` (2172) renders the panel layout phlip9 sees on
  phlipdesk. Screenshot at the default only. W/o `--from`, shots use the
  dashboard's own default range. The default `--theme` is phlip9's Grafana
  theme (`gildedgrove`: `#1d2220` panels), not the stock dark theme: pick
  colors against it.
- Cross-check headline numbers against a direct `query_prometheus`.

## 5. Iterate

Share the link. The user's open tab auto-reloads on every save.

- While only you write the copy: regenerate + `just grafana-push`
  freely.
- Once anyone else saved it (the user in the UI, your own
  `update_dashboard` patches, `grafana-resave`), `grafana-push` refuses:
  it would discard those edits. Pull the copy into the file you push
  (`just grafana-promote scratch-<name> tmp/<name>/<name>.json`), switch
  to editing that file in place (see Update below), then push. `--force`
  only to discard edits on purpose.
- Sync state is per file: a file never pushed/promoted w/ the copy
  (another file, session, or worktree) is refused too. Promote into it
  first, or `--force` if the copy is stale.
- One-off tweaks: `update_dashboard` patch operations (paths in dot
  notation, ex: `$.elements.stat-up.spec.vizConfig.spec.options.colorMode`).

## 6. Promote

1. `just grafana-resave scratch-<name>`: saves the copy through the UI
   in headless Firefox, like a user clicking Save. The UI fills in panel
   defaults (`hideFrom`, `axis*`, threshold base `0`, plugin `version`,
   ...) and compacts the grid; without this, the user's first UI save of
   the real dashboard becomes a big noise diff. It keeps the copy's row
   collapse state (it opens collapsed rows so their panels get defaults,
   then closes them again).
2. `just grafana-promote scratch-<name> nixos/sauna/grafana/<name>.json`
   (new dashboard: the uid is the file stem).
3. `just grafana-check nixos/sauna/grafana/<name>.json`, show `git diff
   --stat`, commit: `grafana: <name>: <change>`. Don't push unless asked;
   a push to `master` makes Git Sync create/update the real dashboard.

## Update an existing dashboard

The committed manifest is the source of truth (UI saves land in it via Git
Sync; old generator scripts are gone): edit it in place, never regenerate it.

1. Resave first, as its own commit. A UI save after a Grafana upgrade
   rewrites plugin `version`s, fills new defaults, and compacts the grid.
   Commit that churn alone, so the real change's diff is only the edit:

   ```bash
   $ just grafana-push --force nixos/sauna/grafana/<x>.json
   $ just grafana-resave scratch-<x>
   $ just grafana-promote scratch-<x> nixos/sauna/grafana/<x>.json
   $ git diff --stat   # empty: nothing to commit
   $ nix eval --raw -f . nixosConfigs.sauna.config.services.grafana.package.version
   ```

   Commit: `grafana: <x>: resave w/ Grafana <version>`.
2. Map it: `just grafana-outline --queries nixos/sauna/grafana/<x>.json`.
   Panel details: `jq '.spec.elements["panel-15"]' FILE`. New metrics:
   Discover (step 1) first.
3. Edit w/ a throwaway `tmp/<x>/edit.py`:

   ```python
   import sys
   sys.path.insert(0, ".agents/skills/grafana-dashboard/scripts")
   from dash import Dashboard, pos_delta, thresholds

   d = Dashboard.load("nixos/sauna/grafana/<x>.json")
   d.query("Total requests")["expr"] = "..."  # element key or unique title
   d.find("panel-10")["description"] = "..."  # panel spec, edit in place
   ts = d.timeseries("ts-req-rate", ...)      # same builders as new ones
   d.extend_row("Metrics", [(8, [(ts, 24)])]) # below the row's panels
   d.remove("panel-12")                       # + its layout items
   d.write("nixos/sauna/grafana/<x>.json")
   ```

   - `write` keeps Grafana's formatting: `git diff` shows only your edits.
   - `remove` leaves a hole: widen/move neighbors (layout item `spec`).
   - Match the dashboard's existing style (units, legends, key names) over
     the conventions above.
   - Viz types w/o a builder (gauge, bargauge, table, ...): copy an
     existing panel of that type (`node-exporter-full.json` has most) and
     edit it. Don't guess option names: Grafana ignores unknown ones.
4. Check: `just grafana-check FILE`, `just grafana-queries FILE`, `git
   diff`.
5. Visual changes (new/re-laid-out panels, viz options, annotations): `just
   grafana-push FILE`, then screenshot `scratch-<x>` as in Verify. If the
   user edits the Scratch copy, `just grafana-promote scratch-<x> FILE`
   before your next edit script.
6. Commit the manifest: `grafana: <x>: <change>`. New panels: push,
   `just grafana-resave scratch-<x>`, and promote back into FILE first
   (Promote steps 1-2); after step 1, that diff is only your edit.

## Logs panels

LogsQL panels on VictoriaLogs (data shape: [Logs](#logs)). Reference:
`nixos/sauna/grafana/logs.json`; per-unit rows: `nginx.json` "Logs",
overview "Logs" row. Builders in `dash.py` (`Dashboard.logs`, `stat` /
`timeseries` w/ `logs=...`, `logs_field_var`, `custom_var`, `text_var`,
`logs_stream`, `logs_units`, `logs_link`, `LEVEL_ERRORS`, `LOG_DELETE`).

- Query: fixed datasource, no DS var: `{"kind": "DataQuery", "group":
  "victoriametrics-logs-datasource", "version": "v0", "datasource":
  {"name": "victorialogs"}, "spec": {"expr": "...", "queryType":
  "instant", "maxLines": 200}}`. `queryType`: `instant` = lines,
  `statsRange` = series of a `| stats by (f) ...` pipe per step (legend
  `{{f}}`), `stats` = one value over the range (no sparkline). Avoid
  `hits`: its legend is raw JSON. A UI resave doesn't touch query specs.
- `statsRange` step = max(`queryOptions.interval`, range /
  `maxDataPoints`). Empty buckets are gaps, not 0: use bars. Volume
  (dense): 5m; error-level entries (sparse): 15m+. It rounds the range
  out to whole steps: totals can include a few rows outside the range.
- Top-N series: `f:in(<same filters> | top 10 by (f) | fields f)` before
  `| stats by (f)` (subquery gets the panel range; a second scan). Skip
  it where few values match (overview error-level chart).
- Lines: `d.logs(...)`, expr ends `| delete ` + `LOG_DELETE` (keeps
  `_stream` + `_stream_id` for "Show context" and exposes unpacked structured
  fields while hiding `COREDUMP_ENVIRON`, `_BOOT_ID`, `PRIORITY`, `_TRANSPORT`,
  and historical pre-OTLP `_CMDLINE` & co). `displayedFields: ["service_name",
  "___LOG_LINE_BODY___"]` prints the unit before each line; `level` colors it.
- One unit's logs: `logs_units("nginx.service")` = its stream + PID 1's
  lines about it (start/stop/exit status, stream `service_name="systemd"`,
  field `UNIT`). Keep stream filters top-level, never under `OR`: only
  a top-level `{...}` uses the stream index (~10x fewer blocks scanned).
  Hide chatty lines explicitly, scoped to their unit (nix-ci:
  `NOT (service_name:="nixbot" ~"GET /(metrics)? HTTP")`).
- Variables: `logs_field_var` (plugin field_values over the range,
  `allValue: "*"`) and `custom_var`: write `f in($var)` / `f:in($var)`
  -> `in("a","b")`, All -> `in(*)`. Bare multi `$var` -> `a OR b`.
  Free text: `(* $search)` keeps an empty box valid. It does not sandbox
  the input: the plugin substitutes raw text, so `a) OR (b` escapes the
  group and unbalanced input is a parse error.
- Links to the logs dashboard: `logs_link(*service_names, level=...)` ->
  `/d/logs?${__url_time_range}&${instance:queryparam}&var-service_name=..`
  (values URL-encoded, ex: `nix-daemon%40`).
- Pipeline counters that only exist after their first event (Alloy
  `otelcol_exporter_send_failed_log_records_total`,
  `otelcol_exporter_enqueue_failed_log_records_total`,
  `loki_source_journal_target_parsing_errors_total`): `or vector(0)` in
  stats; else EMPTY in `grafana-queries` (legit).
- VictoriaLogs `vl_http_errors_total` has no series for OTLP pushes or
  `/select/logsql/*` reads (only other ingest + internal paths): no
  failure signal for our traffic. Push failures: Alloy
  `http_client_request_duration_seconds_count` by `http_response_status_code`
  and `error_type`.
- Structured JSON services (nginx, nixbot, paseo, github-agent-authd, VM
  suite) are parsed by Alloy: `msg`/`message`/`MESSAGE` becomes `_msg` and
  all other keys become unprefixed top-level fields. Historical pre-OTLP JSON
  lines keep raw escapes in `_msg`.
- `grafana-queries` mimics the plugin's variable expansion (`in($var)`,
  `OR`). It skips panels w/ a regex-context var (`:~"$var"` -> `(a|b)`)
  or All w/o allValue (live options).

## Profiles

Continuous profiling: Alloy eBPF on every host samples all its processes
-> one batched push per 15s collect window -> Pyroscope on sauna.

- Datasource: `{"type": "grafana-pyroscope-datasource", "uid":
  "pyroscope"}`. `pyroscope` is the `data_source_uid` for the mcp tools.
- Profile type ids:
  - on-CPU (49 Hz): `process_cpu:cpu:nanoseconds:cpu:nanoseconds`
  - off-CPU (blocked time, sampled): `offcpu:offcpu:nanoseconds::`
- Labels: `service_name` = systemd unit (`nginx`, `nix-daemon`,
  `getty@` for templates, `user-<name>` for sessions, `systemd` = PID 1,
  `ebpf/unspecified` = kernel threads + procs younger than one discovery
  scan), `exe` = exe basename (`.foo-wrapped` -> `foo`), `host_name` =
  host name (metrics' `instance`). No pid. Older profiles carry `host`
  instead (renamed 2026-12, no backfill, 30d retention ages them out).
- UI: Profiles Drilldown,
  `https://grafana.phlip9.com/a/grafana-pyroscope-app/explore?explorationType=flame-graph&var-dataSource=pyroscope&var-serviceName=<unit>&var-profileMetricId=<type id>`
  (+ `&from=..&to=..`; `explorationType=all` = service list). One unit
  only.
- mcp tools (`pyroscope` group):
  - `list_pyroscope_profile_types {data_source_uid}`
  - `list_pyroscope_label_names` / `list_pyroscope_label_values {name}`,
    `matchers` ex: `{service_name="nix-daemon"}`
  - `query_pyroscope {data_source_uid, profile_type, matchers, query_type:
    "profile"|"metrics"|"both", group_by, max_node_depth}`: `profile` =
    top-N fns flat/cum table (`format: "dot"` = call graph), `metrics` =
    time series (ex: `group_by: ["exe"]`).
  - times: `start_rfc_3339`/`end_rfc_3339`, default last 1h.
- Panel query (viz `flamegraph` w/ `queryType: "profile"`, or `timeseries`
  w/ `"metrics"`): `{"kind": "DataQuery", "group":
  "grafana-pyroscope-datasource", "version": "v0", "datasource": {"name":
  "pyroscope"}, "spec": {"queryType": "profile", "profileTypeId": "...",
  "labelSelector": "{service_name=\"nginx\"}", "groupBy": [], "maxNodes":
  16384}}`. Reference: `nixos/sauna/grafana/profiling.json`.
  - `metrics`: `groupBy: ["exe"]` + `limit: 10` = top-10 series; values in
    `cores` (CPU s/s); no point when a series has no samples (gaps, not
    0). Set `queryOptions.interval` (ex: `1m`), else the step is
    `minStep` 15s.
  - `profile`: `maxNodes` truncates into `other` nodes; whole-host
    profiles are huge (16384 nodes -> ~50% `other`), per unit is fine.
  - Variables: label-values query variable, spec `{"type": "labelValue",
    "profileTypeId": "...", "labelName": "service_name"}` (also
    `profileType`, `label`).
    The editor has no selector field. To scope it to a host, append a
    matcher to the profile type: `"profileTypeId":
    "process_cpu:cpu:nanoseconds:cpu:nanoseconds\", host_name=\"$instance"`
    (profiling.json `service_name`). Works b/c the DS (plugin 13.0.10)
    builds `{__profile_type__="<profileTypeId>"}` and runs
    `templateSrv.replace` on it; the var refreshes on `$instance` change.
    Plugin-internal: recheck on plugin upgrades (options must differ per
    host). Re-picking the profile type in the editor drops the matcher.
  - The DS doesn't escape variables: use `service_name=~"${var:raw}"` w/
    `allValue: ".+"`. `:regex` breaks: the selector parser rejects its
    `\/` (`ebpf\/unspecified`).
- Health metrics (VictoriaMetrics): per host, job `alloy`:
  `pyroscope_write_*` (`pyroscope_write_latency` = one sample per batched
  push), `pyroscope_ebpf_*`; server only: job `pyroscope`
  (`pyroscope_distributor_*`, `pyroscope_segment_writer_*`),
  `pyroscope_data_bytes` (node-exporter textfile). Drops:
  `pyroscope_write_dropped_profiles_total` (only exists after the first
  drop: `or vector(0)`); `pyroscope_ebpf_pprofs_dropped_total` stays 0
  since batching.
- Don't query huge `maxNodes` (>= 1e6) by hand: Pyroscope RSS jumps to
  ~1 GiB.

## Logs

Journal logs (system + user journals) of every collector host: Alloy
`loki.source.journal` -> `otelcol.processor.transform` (JSON parse + `level`
normalization) -> OTLP/HTTP push (`protobuf` + `zstd`; sauna: loopback;
others: HTTPS ingest) -> VictoriaLogs on sauna (127.0.0.1:9428, 90d).
Dashboard panels: see [Logs panels](#logs-panels).

- Datasource: `{"type": "victoriametrics-logs-datasource", "uid":
  "victorialogs"}` (also the mcp `datasourceUid`). LogsQL, not LogQL.
- One row per journal entry: `_time` = journal receive time (UTC), `_msg`
  = promoted `msg`/`message`/`MESSAGE` for JSON lines else raw `MESSAGE`,
  `level` = normalized `emerg alert crit error warning notice info debug
  trace` (from JSON/logfmt level, else journald PRIORITY 0-7), `host_name`
  (pinned from the ingest login), `service_name` (profiles' values + `kernel`,
  `journal/unspecified`), 16 allowlisted journald fields (`_SYSTEMD_UNIT`,
  `_SYSTEMD_USER_UNIT`, `UNIT`, `USER_UNIT`, `SYSLOG_IDENTIFIER`, `_PID`,
  `_BOOT_ID`, `_TRANSPORT`, `PRIORITY`, `ERRNO`, `EXIT_*`, `COREDUMP_*`), and
  unprefixed parsed JSON fields. `COREDUMP_ENVIRON` and other journald
  internals are dropped at source (older pre-OTLP rows keep them until 90d
  expiry). Values come back as strings.
- Streams = `{host_name, service_name}`; `{...}` matches only these
  (`{_SYSTEMD_UNIT="x"}` is silently empty: use `_SYSTEMD_UNIT:="x"`).
- `=`, `!=`, `=~`, `!~` are only valid inside `{...}` (regex anchored);
  `service_name=~"a|b"` outside is a parse error. Any field outside:
  `f:="x"`, `f:in("a","b")`, `f:~"re"` (RE2, unanchored: `^(a|b)$`).
- Joins: `host_name` = metrics `instance`; `host_name` + `service_name`
  = profiles' labels.
- Health (VictoriaMetrics): job `alloy` `loki_source_journal_*`,
  `otelcol_exporter_*`, `http_client_request_*`; job `victorialogs` `vl_*`.
  Field values > 256 KiB are cut to 256 KiB
  (`loki_source_journal_target_truncated_entries_total`). Not shipped (still
  in the host's journal): entries w/ > 1 MiB of `NAME=value` fields after
  that cut (`loki_source_journal_target_parsing_errors_total{error=
  "entry_too_large"}`), metadata-only entries w/ missing/empty `MESSAGE`
  (`error="no_message"`), backlog > 12h at Alloy (re)start. None of those
  counters are part of `LogsDropped`. Crash -> duplicates since the last
  saved cursor (~10s).
- Cost: no default time range (all 90d). Pass both HTTP `start` + `end`
  (they intersect any `_time:` filter), then a stream filter, words, regex
  last, `| fields` early. HTTP `limit` w/ auto time ordering (see Order)
  stops after the newest N; else it bounds output only, not scan work.
  Concurrent `stats`/`sort`/`uniq` pipes share 512 MiB; past it a query
  fails w/ a memory error: retry, or narrow the range.
- Order: HTTP `limit=N` appends `| sort by (_time) desc | limit N` (newest
  first) unless a pipe blocks it: `stats`, `sort`, `uniq`, `top`,
  `stream_context`, `| limit`, `| offset`, `| fields` w/o `_time`, ...;
  then the order is arbitrary: add your own `| sort`.
  `sort_direction=asc` (needs `limit`) returns the oldest N, under the
  same condition only.
- Paths:
  1. sauna loopback, NDJSON: `VL=http://127.0.0.1:9428/select/logsql`.
     `query` (`query start end limit timeout`; time = RFC3339 `Z`, unix s,
     `now`, `-1h`; `[start, end)`), `hits` + `stats_query_range` (need
     `step`; bounds round out to whole buckets, so bound w/ `_time:`;
     `hits` `field=`), `stats_query`, `field_names`, `field_values`
     (`field`, `limit`), `streams`.
  2. mcp `loki` tools (2.3.0, LogsQL in `logql`, pass `startRfc3339` +
     `endRfc3339`, default 1h): `query_loki_logs {limit}` (newest N first,
     default 10, max 500; `forward` only reverses that newest page, minus
     its newest row on a full page, never the oldest matches: keep the
     default, reverse locally, narrow `endRfc3339` for older rows),
     `list_loki_label_{names,values}` (any field), `query_loki_stats`
     (`entries` = rows of a filter-only query; w/ your own `| stats`, the
     sum of its numbers). No patterns; avoid `analyze_loki_labels`.
  3. elsewhere: Grafana proxy `/api/datasources/proxy/uid/victorialogs` +
     the `VL` path, `Authorization: Bearer` mcp-sa-token; read-only
     allowlist, tenant 0:0 (`nixos/mods/o11y/server/logs.nix`).

```logsql
_time:1h   _time:[2026-11-23T03:00Z, 2026-11-23T04:00Z)  # last 1h; window
{host_name="sauna",service_name="nginx"}  # stream filter (fast)
{service_name=~"nginx|sshd"}              # or: in ("nginx","sshd")
failed   i(failed)   fail*                # word (case-sens.); any case; prefix
"conn refused"   ~"row [0-9]+"   *efuse*  # phrase; RE2 regex, substr (slow)
level:in(crit,error)   _SYSTEMD_UNIT:="nginx.service"   PRIORITY:<=3
field:*   level:""   (a OR b) NOT c       # present; absent; logic
| fields _time, service_name, level, _msg
| sort by (_time desc) | limit 20
| stats by (service_name) count() as rows, count() if (level:=error) as errs
| stats by (_time:5m) count() as rows | sort by (_time)
| top 10 by (service_name)
| unpack_json fields (msg, code) result_prefix "j."   # JSON _msg
| extract "from <ip> port <port> "                    # pattern -> fields
| stream_context before 3 after 3 time_window 5m      # first pipe
```

```bash
# one unit's errors in a window
$ curl -sS $VL/query -d limit=100 \
    -d start=2026-11-23T03:00:00Z -d end=2026-11-23T04:00:00Z \
    --data-urlencode 'query={host_name="sauna",service_name="nginx"}
      level:in(emerg,alert,crit,error) | fields _time, level, _msg'
# noisiest units over 1d w/ error counts
$ curl -sS $VL/query -d start=-1d -d end=now \
    --data-urlencode 'query={host_name="sauna"}
      | stats by (service_name) count() as rows,
          count() if (level:in(emerg,alert,crit,error)) as errs
      | sort by (rows desc) | limit 15'
# context around one unit's errors (minutes, small window)
$ curl -sS $VL/query -d start=-10m -d end=now \
    --data-urlencode 'query={host_name="sauna",service_name="nginx"}
      level:=error | stream_context before 3 after 3 time_window 5m
      | fields _time, _msg'
# error counts per hour per unit, exactly the last day
$ curl -sS $VL/hits -d step=1h -d field=service_name \
    --data-urlencode 'query=_time:1d {host_name="sauna"}
      level:in(emerg,alert,crit,error)' | jq -c '.hits[] | {fields, total}'
```

## Gotchas

- `get_dashboard_property` needs bracket-quoted names w/ dashes:
  `$.elements["stat-up"]`; `update_dashboard` patch paths use dot notation.
  Add a panel: `$.elements.panel-99` + append its item to
  `$.layout.spec.rows[1].spec.layout.spec.items/-`.
- `/api/ds/query` expands `$__interval` etc. server-side but not dashboard
  variables; `grafana-queries` substitutes saved `current` values.
- No Grafana image renderer: `/render/...` returns 500. Use
  `grafana-screenshot`.
- `grafana-resave` only opens collapsed rows: panels on inactive tabs
  (TabsLayout) don't get their defaults filled in.
- A resave changes the copy: promote before the next push, else
  `grafana-push` refuses.
- `byRegexp` override matchers are anchored (`^...$`) unless written
  `/.../`: `" max$"` matches nothing, `".+ max"` works.
- state-timeline w/ `mergeValues` + `color.mode: "thresholds"` buckets
  values by threshold (tooltip "1+") and ignores value mappings. Use
  `color.mode: "fixed"` + mappings w/ colors for labeled states.
- Timeline `fillOpacity` replaces a color's own alpha: `rgba(...)` colors
  come out opaque-ish. For an exact shade, use an opaque hex at
  `fillOpacity: 100`.
- Bar gauge value text takes the bar color: neutral `#323632` bars need
  `valueMode: "text"`, else the value is unreadable.
- `grafana-push` prefixes the Scratch copy's tags w/ `scratch-` (promote
  strips it), so tag lists (the "Dashboards" dropdown) never show copies.
- History before 2026-11-10 ~20:00Z has `instance="127.0.0.1:<port>"`
  (pre-relabel), so `$instance` filters hide it until it ages out
  (~2027-02); not backfilled.
- Compact tiles: one stat panel w/ one query per tile (legend = tile name),
  `textMode: "value_and_name"`, `wideLayout: false` (else wide tiles put
  the name beside the value), `graphMode: "none"`, fixed `text` sizes.
  Per-tile links/units/mappings: `byName` overrides.
- Text tiles (versions, kernel): instant query w/ `format: "table"`, a
  label as the value (`label_keep(label_copy(x, "release", "kernel"),
  "kernel")`), picked by `reduceOptions.fields: "/^(kernel|...)$/"`.
  Grafana builds table frames after plain series: in a mixed panel, the
  numeric tiles come first.

## Improve this skill

At the end, improve this skill and any related scripts. Review your workflow
for potential improvements. For example:

- friction: commands or queries that failed, were slow, or needed workarounds
  -> record notes or improve tooling
- tools: missing tools, unclear defaults, noisy output -> install or improve
  tooling
- speed: slow or laborious steps -> improve tooling to improve ergonomics
- ... (use your judgement)

Keep it generic and timeless. Avoid bloating the skill with one-off or
time-limited pitfalls. Only record gotchas if they are likely to recur. Prune
the skill of low value or stale notes.
