"""One VM read for windows over 6h. Count on the full [start, end) range.
Find peak rates on a bounded evaluation grid and zoom to check exact times.
"""

from collections.abc import Callable
from math import ceil

from metrics import (
    DISK,
    GIB,
    INVENTORY,
    LINKS,
    MIB,
    Metrics,
    Params,
    Series,
    top,
)
from window import HOSTS, Window, duration, utc

Read = Callable[[str, str, Params], bytes]


def _query(win: Window, step: str) -> Params:
    """Get scalar values and matching timestamps in a one-step VM matrix."""
    host = f'instance="{win.host}"'
    span = duration(win.span)
    exprs = []
    for selector, stats in (
        ('__name__=~"up|ALERTS|probe_success"', "count sum tmin tlast"),
        ((f'{host},__name__=~"node_load1|node_systemd_units|node_boot_time_'
         'seconds|nixos_system_switch_timestamp_seconds",state=~"failed|"'),
         "max tmax"),
        (f'{host},__name__="node_vmstat_oom_kill"', "min max tmax"),
        ((f'{host},__name__=~"node_memory_MemAvailable_bytes|'
         'node_filesystem_avail_bytes",mountpoint=~"/|"'), "min tmin"),
    ):
        names = ",".join(f'"{stat}_over_time"' for stat in stats.split())
        exprs.append(f"aggr_over_time(({names}),{{{selector}}}[{span}]) "
                     "keep_metric_names")

    # A rate over non-overlapping buckets can lose a spike at the seam.
    # Mirror metrics.rates: two in-range samples, 55-65s apart, no reset.
    # duration_over_time skips intervals longer than its second argument.
    counters = (
        (f'{host},__name__=~"node_network_(receive|transmit)_bytes_total",'
        f'{LINKS}'),
        f'{host},__name__="node_netstat_Tcp_RetransSegs"',
        (f'{host},__name__=~"node_disk_(read|written)_bytes_total",'
        f'device="{DISK[win.host]}"'),
        (f'{host},__name__=~"node_pressure_(cpu|memory|io)_waiting_'
        'seconds_total"'),
    )
    exprs.append(f"""
WITH (
  pair(selector) = (
    (delta_prometheus(selector[2m]) keep_metric_names
     / duration_over_time(selector[2m], 65) keep_metric_names) keep_metric_names
    and count_over_time(selector[2m]) == 2
    and duration_over_time(selector[2m], 65) >= 55
    and tfirst_over_time(selector[2m]) >= {win.start}
  ),
  valid(selector) = (pair(selector) >= 0) keep_metric_names,
  busy = 100 - 100 * avg(valid(node_cpu_seconds_total{{{host},mode="idle"}})),
  rates = (valid({{{' or '.join(counters)}}}), label_set(busy,"__name__","cpu"))
)
aggr_over_time(("max_over_time","tmax_over_time"),rates[{span}:{step}])
keep_metric_names""")
    # VM range vectors cover (start, end]. Match VL and metrics.raw_query.
    end = utc(win.end - .001)
    return [("start", end), ("end", end), ("step", "1m"), ("nocache", "1"),
            ("query", "(" + ",".join(exprs) + ")")]


def _stat(vm: Metrics, row: Series, stat: str) -> float:
    """Join rollup functions for exactly this original series."""
    labels = row.labels | {"rollup": stat + "_over_time"}
    values = vm.get(row["__name__"], **labels)
    if len(values) != 1:
        raise ValueError(f"missing or ambiguous {stat} for {row['__name__']}")
    return next(iter(values.values()))


def _coverage(vm: Metrics, win: Window) -> list[str]:
    """Distinguish probes, failed scrapes, missing targets and alert samples."""
    lines = []
    for scope in (*HOSTS, "blackbox", "HTTPS"):
        if scope in HOSTS:
            rows = vm.all("up", instance=scope, rollup="count_over_time")
            jobs = set(INVENTORY[scope]) - {"blackbox"}
            absent = jobs - {r["job"] for r in rows}
            field = "job"
        else:
            name = "probe_success" if scope == "HTTPS" else "up"
            rows = vm.all(name, job="blackbox", rollup="count_over_time")
            absent = set(INVENTORY["probes"]) - {r["instance"] for r in rows}
            field = "instance"
        line = f"{scope:<10} no samples"
        if rows:
            count = sum(_stat(vm, row, "count") for row in rows)
            expected = round(len(rows) * win.span / 60)
            last = max(_stat(vm, row, "tlast") for row in rows)
            failures = sorted(
                ((n, row[field], _stat(vm, row, "tmin")) for row in rows
                 if (n := _stat(vm, row, "count") - _stat(vm, row, "sum"))),
                reverse=True)
            failed = sum(n for n, _, _ in failures)
            line = (f"{scope:<10} {len(rows)} targets  {count:g}/~{expected} "
                    f"samples  {failed:g} failed  last {win.clock(last)}")
            if failures:
                line += "  failures " + top([
                    f"{name} x{n:g} last {win.clock(t)}"
                    for n, name, t in failures])
        if absent:
            line += "  absent vs current config (may differ) "
            line += top(sorted(absent))
        lines.append(line)
    beats = vm.get("ALERTS", alertname="Watchdog", alertstate="firing",
                   rollup="sum_over_time")
    seen = next(iter(beats.values()), 0)
    ticks = ceil(win.end / 60) - ceil(win.start / 60)
    lines.append(f"Watchdog {seen:g}/{ticks}"
                 + ("  UNKNOWN alert coverage" if seen != ticks else ""))
    for state in ("firing", "pending"):
        alerts = [row for row in vm.all("ALERTS", alertstate=state,
                                        rollup="sum_over_time")
                  if row["alertname"] != "Watchdog"]
        if alerts:
            alerts.sort(key=lambda row: -_stat(vm, row, "tlast"))
            lines.append(f"{state} samples  " + top([
                f"{r.alert()} x{_stat(vm, r, 'sum'):g} "
                f"last {win.clock(_stat(vm, r, 'tlast'))}" for r in alerts]))
    return lines


def _host(vm: Metrics, win: Window) -> list[str]:
    """Keep actual timestamps for switches and gauge extrema."""
    lines = []
    for name, label in (("nixos_system_switch_timestamp_seconds", "switch"),
                        ("node_boot_time_seconds", "boot")):
        values = vm.get(name, rollup="max_over_time")
        stamp = next(iter(values.values()), None)
        if stamp is not None and win.start <= stamp < win.end:
            lines.append(f"{win.host} latest {label} at {win.clock(stamp)}")
    # A reset can lower the count. Don't infer a delta across a reboot.
    oom = vm.all("node_vmstat_oom_kill", rollup="min_over_time")
    if len(oom) == 1:
        row, = oom
        low, high = _stat(vm, row, "min"), _stat(vm, row, "max")
        if high > low:
            lines.append(f"kernel OOM counter {low:g}..{high:g}  "
                         f"max at {win.clock(_stat(vm, row, 'tmax'))}")
    for name, label, stat, scale in (
        ("node_load1", "load1", "max", 1),
        ("node_systemd_units", "failed units", "max", 1),
        ("node_memory_MemAvailable_bytes", "available GiB", "min", GIB),
        ("node_filesystem_avail_bytes", "/ free GiB", "min", GIB),
    ):
        rows = vm.all(name, rollup=stat + "_over_time")
        if rows:
            select = min if stat == "min" else max
            row = select(rows, key=lambda r: _stat(vm, r, stat))
            value = _stat(vm, row, stat) / scale
            stamp = _stat(vm, row, "t" + stat)
            lines.append(f"{label} {stat} {value:.2f} at {win.clock(stamp)}")
    return lines


def collect(http: Read, win: Window) -> list[str]:
    """Bound the subquery to a week's worth of minute evaluations."""
    step = duration(ceil(win.span / (7 * 86400)) * 60)
    vm = Metrics(http("vm", "query_range", _query(win, step)))
    lines = _coverage(vm, win) + _host(vm, win)
    header = f"{win.host} 1m peaks sampled every {step}, evaluation times"
    if step != "1m":
        header += " (short spikes can be missed)"
    lines.append(header)
    for name, label, factor in (
        ("cpu", "CPU busy %", 1),
        ("node_network_receive_bytes_total", "RX Mbit/s", 8e-6),
        ("node_network_transmit_bytes_total", "TX Mbit/s", 8e-6),
        ("node_netstat_Tcp_RetransSegs", "TCP retrans seg/s", 1),
        ("node_disk_read_bytes_total", "read MiB/s", 1 / MIB),
        ("node_disk_written_bytes_total", "write MiB/s", 1 / MIB),
    ):
        rows = vm.all(name, rollup="max_over_time")
        if rows:
            row = max(rows, key=lambda r: _stat(vm, r, "max"))
            value = _stat(vm, row, "max") * factor
            device = " " + row["device"] if row["device"] else ""
            stamp = _stat(vm, row, "tmax")
            lines.append(f"{label}{device} {value:.2f} at {win.clock(stamp)}")
    pressure = []
    for kind in ("cpu", "memory", "io"):
        name = f"node_pressure_{kind}_waiting_seconds_total"
        for row in vm.all(name, rollup="max_over_time"):
            part = f"{kind} {_stat(vm, row, 'max') * 100:.2f}%"
            pressure.append(part + f" at {win.clock(_stat(vm, row, 'tmax'))}")
    if pressure:
        lines.append("PSI some  " + top(pressure))
    if lines[-1] == header:
        lines.append("no matching rate pairs")
    lines.append("Zoom to <=6h for gaps, unit metrics and alert episodes")
    return lines
