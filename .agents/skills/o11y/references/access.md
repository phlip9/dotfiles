# Read paths

| Caller | Metrics | Logs | Profiles |
| --- | --- | --- | --- |
| sauna loopback | :8428 | :9429 read listener | :4040 |
| Else via Grafana proxy | victoriametrics | victorialogs | pyroscope |

`--host` sets triage scope. The machine running `just` selects the
connection. Native reads never inject a host selector. Metrics use
`/api/v1/`, logs `/select/logsql/`. HTTP fields are literal `key=value`
arguments. Repeat `match[]` or `field` as needed. Quote each argument.
Native profilecli selectors and help work under `profilecli query`.

- [Setup and test](../../../../doc/o11y/RUNBOOKS.md#agent-access) before
  incidents. Triage has a 10s budget. On failure check stderr, the
  affected source and the same query on a smaller interval.
- On 401/403 check the configured Grafana service account. Never print
  tokens, put them in argv or enable shell tracing. Don't follow login
  redirects. On sauna, check the loopback reads during Grafana outages.
- The [client](../scripts/clients.py) limits destinations, HTTP paths,
  methods and profile RPCs. The Editor account and the raw VM and
  Pyroscope listeners allow writes outside it. profilecli uses a temporary
  loopback relay because the pinned client follows redirects and reapplies
  auth. The relay holds the Grafana token and rejects redirects.
- For direct reads, keep the same bounds and limit output. VM range
  vectors are left-open, VL query is right-open. Resolve relative times
  once for comparisons. Profile batches have coarser boundaries.

## Direct on sauna

```sh
curl -fsSG --max-time 10 http://127.0.0.1:8428/api/v1/query \
  --data-urlencode "time=$to" --data-urlencode "query=up[$span]"
curl -fsSG --max-time 10 http://127.0.0.1:9429/select/logsql/query \
  --data-urlencode "start=$from" --data-urlencode "end=$to" \
  --data-urlencode 'query={host_name="sauna"} | stats count() rows'
PROFILECLI_URL=http://127.0.0.1:4040 profilecli query top \
  --from "$from" --to "$to" --query '{host_name="sauna"}'
```

For the proxy, prefix the same HTTP read path with
`https://grafana.phlip9.com/api/datasources/proxy/uid/<uid>`.
Use `just o11y` to supply auth or pass the header on stdin.

```sh
proxy=https://grafana.phlip9.com/api/datasources/proxy/uid
{ printf 'Authorization: Bearer '; cat ~/.config/grafana/mcp-sa-token; printf '\n'; } |
  curl -fsSG --max-time 10 -H @- "$proxy/victoriametrics/api/v1/query" \
    --data-urlencode "time=$to" --data-urlencode 'query=up'
```

## mcp-grafana 2.8.0

Use [the repo config](../../../../.mcp.json) when tools are registered.
Pass explicit times. Use native reads for full precision and duplicates.

- `get_dashboard_summary` and `get_dashboard_panel_queries` take `uid`.
  Use `panelId` for a single panel. Avoid pulling whole dashboards.
- `query_prometheus` takes `datasourceUid=victoriametrics`, `expr`,
  `startTime`, `endTime`, `stepSeconds` and `queryType`. Check TYPE/HELP
  with `list_prometheus_metric_metadata`.
- `query_loki_logs` takes `datasourceUid=victorialogs`, LogsQL in `logql`,
  `startRfc3339`, `endRfc3339` and `limit` (max 500). Prefer a range.
  Use `list_loki_label_values` with `labelName` to find fields.
  Don't infer totals from a page. Use native `| stats count()`.
- `list_pyroscope_profile_types`, `list_pyroscope_label_values` (`name`)
  and `query_pyroscope` use `data_source_uid=pyroscope`, `start_rfc_3339`
  and `end_rfc_3339`. Set `matchers`, `profile_type` and `query_type`
  (`profile` for functions or `metrics` with `group_by` for series).

For dashboard writes load [grafana-dashboard](../../grafana-dashboard/SKILL.md).
