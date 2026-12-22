# VictoriaMetrics

`just o11y vm ENDPOINT key=value ...` uses `/api/v1/`, PromQL + MetricsQL.
See `just o11y vm -h` for endpoints. Output is native JSON. Check
`.status`, then `.data.result` for queries. Reuse triage's `from to span`.

## Find a series

```sh
just o11y vm label/job/values start="$from" end="$to"
just o11y vm query time="$to" \
  'query=count by (__name__) ({instance="sauna",job="nixos-exporter"})'
just o11y vm metadata metric=node_cpu_seconds_total
just o11y vm series start="$from" end="$to" \
  'match[]=up{instance="sauna"}' 'match[]=probe_success'
```

An instant query can reuse an older sample. Names and label metadata
can also outlive samples. Check TYPE/HELP and the exporter source when
semantics matter. `nix eval --raw -f . sources.<name>.outPath` locates
pinned sources. Many jobs export `go_*` and `process_*`. Specify `job`.

## See the shape, then check the time

```sh
series='node_network_transmit_bytes_total{instance="sauna",device="eno1"}'
just o11y vm query_range start="$from" end="$to" step=1m \
  "query=rate($series[5m])*8/1e6"
just o11y vm query time="$to" "query=${series}[$span]" |
  jq '.data.result[].values'
```

- A range query timestamps evaluation steps. `rate[5m]` smooths over
  short bursts. For actual scrapes, use the instant matrix above.
  The VM range selector covers `(from,to]`. Triage shifts the evaluation
  back 1ms for `[from,to)` to match logs. Copy `-v` for exact replication.
- Jobs scrape at different offsets. To align logs with a range query,
  `tlast_over_time(metric[1m])` gives the last scrape time in Unix seconds
  for each series in the window.
- For a 1m rate use consecutive samples about 60s apart, both in the
  window. Divide counter delta by elapsed seconds. Skip resets and gaps.
  Join values at the same timestamp within one exporter. Use each
  exporter's own times across jobs.
- `up=0` means a failed scrape. No `up` may mean sleep, a stopped
  scraper, delayed delivery or a missing target. Compare with
  [current inventory](../scripts/inventory.json) and last log time.
  On sauna check `vmagent_remotewrite_samples_dropped_total` and
  [ingestion](../../../../doc/o11y/RUNBOOKS.md#logs-check-ingestion).
- Gauges can decrease. For a retention-pruned row count, use
  `clamp_min(delta(metric[5m]), 0)` for positive net changes. Never infer
  zero from an absent series. Some queue ages exist only while busy.

## Follow a unit

```sh
just o11y vm query time="$to" \
  "query={instance=\"sauna\",unit=\"alloy.service\",__name__=~\"nixos_cgroup_(memory.*|oom_kills_total)\"}[$span]"
just o11y vm query_range start="$from" end="$to" step=1m \
  'query=topk_max(3, rate(nixos_cgroup_cpu_seconds_total{
      instance="sauna",unit=~".+[.]service"}[5m]))'
```

- Unit state uses `node_systemd_unit_state{name="alloy.service",state="active"}`.
  Scrape health uses `up{job="alloy"}`. PID 1 logs capture short restarts.
- A slice includes its children. Count one level. A cgroup charge
  includes file cache. Compare `type="anon"`, `file`, `kernel`, the cap,
  pressure and OOM-kill delta. A Go limit bounds the runtime's target,
  separate from the cgroup cap. Check [rules](../../../../nixos/mods/o11y/server/rules.nix)
  before treating a threshold crossing as an alert.
- Don't sum md127 and its backing disks. Follow the
  [Overview](../../../../nixos/sauna/grafana/overview.json) network
  exclusions. Retransmits are host-wide.

## Alerts and panels

```sh
just o11y vm query time="$to" "query=ALERTS[$span]"
just grafana-outline --queries overview
just grafana-screenshot overview --panel 12 --var instance=sauna \
  --from 1797723600000 --to 1797725400000 -o tmp/network.png
```

Count pending and firing episodes, even if already over. Check every
expected 1m `Watchdog` tick before reporting none seen. Even complete
ticks only show vmalert observations. Allow for evaluation lag near now.
Check Alertmanager for current silences and inhibition.

Use `grafana-outline` on a uid or manifest to find the panel and inspect
selectors and transformations. Substitute the host and absolute epoch
ms bounds. Read the PNG. Confirm peaks and gaps numerically. Share
`https://grafana.phlip9.com/d/overview?from=1797723600000&to=1797725400000&var-instance=sauna&viewPanel=panel-12`
with the actual uid, times and panel. No server-side renderer.
