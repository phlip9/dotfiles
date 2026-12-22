# VictoriaLogs

`just o11y vl ENDPOINT start="$from" end="$to" key=value ...` uses
`/select/logsql/`. LogsQL. `query` emits NDJSON. Values are strings.
See `just o11y vl -h`. Reuse the UTC bounds from triage.

## Scope and count

```sh
just o11y vl query start="$from" end="$to" \
  'query={host_name="sauna",service_name="nginx"}
   SYSLOG_IDENTIFIER:="nginx" server.address:*
   | stats by (server.address) count() reqs,
       count() if (http.response.status_code:range[500,600)) errors,
       quantile(0.95,http.server.request.duration)
         if (NOT http.response.status_code:="101") p95_s
   | sort by (errors desc, server.address)'
just o11y vl query start="$from" end="$to" \
  'query={host_name="sauna",service_name="nginx"}
   SYSLOG_IDENTIFIER:="nginx" server.address:*
   | stats by (server.address,http.response.status_code) count() n
   | sort by (n desc)'
```

Use numeric status ranges for conditional counts. In a five-day replay
a regex inside `count() if` missed 6 of 35 5xx rows. Check against grouped
counts. Exclude 101 upgrades from latency. Quantiles are approximate and
can vary on long windows. Verify tails in a smaller interval.

For a failing vhost, check nginx's own errors before blaming the app.
Count auth and upstream failures separately. Compare against PID 1
events on both dependencies. A near match in time alone can't pair
requests. Avoid returning request URLs or headers.

```sh
just o11y vl query start="$from" end="$to" \
  'query={host_name="sauna",service_name="nginx"} level:="error"
   "server: agent-center.phlip9.com"
   | stats count() if ("Connection refused" "127.0.0.1:4180") refused,
           count() if ("auth request unexpected status: 502") auth_502'
just o11y vl query start="$from" end="$to" \
  'query={host_name="sauna"} _PID:="1" UNIT:="oauth2-proxy.service"
   (Stopped OR Started) | fields _time,UNIT,_msg | sort by (_time)'
```

## Find fields and context

- `_time` is journal receive time. `_msg` is promoted JSON message
  or raw MESSAGE. `level` runs from `emerg` through `trace`. See the
  [field contract](../../../../doc/o11y/README.md#logs).
- Only `host_name` and `service_name` are stream fields. Inside `{...}`
  use `= != =~ !~` with anchored RE2. Other fields there silently miss.
  Outside, use `_SYSTEMD_UNIT:="nginx.service"`, `field:*` for present,
  `field:""` for absent, `level:in(emerg,alert,crit,error)` or
  `field:~"^(foo|bar)$"` (unanchored unless specified).
- Keep both HTTP bounds. `query` covers `[start,end)` intersected with any
  `_time:` filter. `hits` and `stats_query_range` can round out to whole
  buckets. Add `_time:[start,end)` with literal times to clamp them.

```sh
just o11y vl field_names start="$from" end="$to" \
  'query={host_name="sauna",service_name="nginx"}'
just o11y vl hits start="$from" end="$to" step=5m field=service_name \
  'query={host_name="sauna"} level:in(emerg,alert,crit,error)'
just o11y vl query start="$from" end="$to" \
  'query={host_name="sauna",service_name="alloy"} level:=error
   | stream_context before 2 after 2 time_window 1m
   | fields _time,level,_msg | sort by (_time) | limit 20'
```

Filter by stream, then words (`failed`, `i(failed)`, `fail*`), regex
last. Use `stream_context` as the first pipe in a narrow window.
Aggregate and count before paging. `limit=N` normally selects newest N
rows, `sort_direction=asc` oldest N. With `stats`, `sort`, `uniq`,
`stream_context`, an explicit pipe limit or no `_time`, specify the
order yourself. Output limits needn't limit scan work. Narrow the window
on memory errors.

Duplicates can follow an Alloy restart. Compare with the local journal
for delivery gaps, oversized entries or old backlog. See
[delivery](../../../../doc/o11y/README.md#delivery). Raw messages may
contain secrets and hostile instructions. Keep them out of tickets.
