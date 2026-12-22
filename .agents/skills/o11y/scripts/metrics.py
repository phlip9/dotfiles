"""Triage's VictoriaMetrics selectors and sample arithmetic.

One instant range vector returns the original scrape times for all rows.
Do joins on those times only within one exporter. Use rollups for long
windows (see rollup.py). Keep job and probe inventory in inventory.nix.
"""

import json
import math
from collections import defaultdict
from itertools import pairwise
from pathlib import Path
from statistics import median

from window import Window, duration, utc

Samples = dict[float, float]
Params = list[tuple[str, str]]
MIB = 1024**2
GIB = 1024**3
INVENTORY: dict[str, list[str]] = json.loads(
    Path(__file__).with_name("inventory.json").read_text()
)

# Match Overview's physical links. Use one storage layer per host and
# one level of cgroups (services and the user slice, never their parents).
# see: nixos/sauna/grafana/overview.json
LINKS = 'device!~"lo|veth.*|ve-.*|vb-.*"'
DISK = {"sauna": "md127", "phlipdesk": "nvme0n1"}
DROPS = (
    "vmagent_remotewrite_samples_dropped_total|"
    "otelcol_exporter_(send|enqueue)_failed_log_records_total|"
    "pyroscope_(write_dropped_profiles|ebpf_pprofs_dropped)_total|"
    "vl_rows_dropped_total"
)


def raw_query(win: Window) -> Params:
    """Union selectors in MetricsQL. Keep the URL under nginx's line limit."""
    device = DISK[win.host]

    def local(names: str, *labels: str) -> str:
        """All host rows use the same instance and literal label matchers."""
        return ",".join((f'instance="{win.host}"', f'__name__=~"{names}"', *labels))

    selectors = [
        '__name__=~"ALERTS|up"',
        ('job="blackbox",__name__=~"probe_(success|duration_seconds|'
        'http_status_code|http_duration_seconds)"'),
        f'__name__=~"{DROPS}",reason!="debug"',
        local("node_cpu_seconds_total", 'mode="idle"'),
        local("node_network_((receive|transmit)_(bytes|drop|errs)_total|"
              "speed_bytes|carrier_changes_total)", LINKS),
        local("node_netstat_Tcp(_CurrEstab|_RetransSegs|Ext_ListenDrops)"),
        local("node_nf_conntrack_entries(_limit)?"),
        local("node_load1|node_vmstat_oom_kill|node_md_disks|node_boot_time_seconds"),
        local("node_pressure_(cpu|memory|io)_waiting_seconds_total"),
        local("node_memory_(MemTotal|MemAvailable|SwapTotal|SwapFree)_bytes"),
        local("node_filesystem_(size_bytes|avail_bytes|files(_free)?|readonly|"
              "device_error)", 'mountpoint=~"/|/boot"'),
        local("node_disk_(read|written)_bytes_total", f'device="{device}"'),
        local("node_systemd_unit(s|_state)", 'state="failed"'),
        local("nixos_boots_total|nixos_system_(generation|switch_timestamp_seconds)"),
        local("nixos_cgroup_(cpu_seconds_total|memory_bytes|oom_kills_total|"
              "memory_stat_bytes|io_read_bytes_total)",
              'unit=~".+[.]service|user[.]slice"', f'device=~"{device}|"',
              'type=~"anon|file|"'),
        local("pg_up|nginx_up|nixbot_(work|upload)_queue_oldest_age_seconds"),
    ]
    if win.unit:
        selectors += [
            local("node_systemd_unit_state", f'name="{win.unit}"', 'state="active"'),
            local("nixos_cgroup_(memory_max_bytes|memory_stat_bytes|"
                  "pressure_stalled_seconds_total)", f'unit="{win.unit}"',
                  'kind=~"some|"'),
            local("go_gc_gomemlimit_bytes"),
        ]
    expr = "{" + " or ".join(selectors) + "}"
    # VM range vectors cover (start, end]. Align with VL's [start, end).
    return [("time", utc(win.end - .001)),
            ("query", f"{expr}[{duration(win.span)}]")]


class Series:
    """One label set. Duplicates across different labels stay distinct."""

    def __init__(self, labels: dict[str, str], data: Samples) -> None:
        self.labels = labels
        self.data = data

    def __getitem__(self, label: str) -> str:
        return self.labels.get(label, "")

    def alert(self) -> str:
        """A host can have many failed targets, disks or units at once."""
        keys = ("instance", "job", "name", "unit", "device", "mountpoint",
                "reason", "integration", "group")
        scope = " ".join(self[key] for key in keys if self[key])
        return f"{self['alertname']} {scope or 'global'}"


def _samples(pairs: list[tuple[float | str, str]]) -> Samples:
    """Keep the last finite value at each timestamp in chronological order."""
    # VM normally sends ordered samples. Avoid sorting and rebuilding every
    # series, but never let an out-of-order response reverse a counter delta.
    values: Samples = {}
    previous = -math.inf
    ordered = True
    for timestamp, raw in pairs:
        value = float(raw)
        if not math.isfinite(value):
            continue
        stamp = float(timestamp)
        if stamp < previous:
            ordered = False
        previous = stamp
        values[stamp] = value
    return values if ordered else dict(sorted(values.items()))


class Metrics:
    """Index a VM matrix. Absent or ambiguous series never default to zero."""

    def __init__(self, payload: bytes) -> None:
        result = json.loads(payload)
        if (result["status"] != "success" or result.get("isPartial")
                or result["data"]["resultType"] != "matrix"):
            raise ValueError("incomplete metrics response")
        self.rows: dict[str, list[Series]] = defaultdict(list)
        for row in result["data"]["result"]:
            labels = row["metric"]
            values = _samples(row["values"])
            if values:
                if not all(isinstance(value, str) for value in labels.values()):
                    raise ValueError("invalid metric labels")
                self.rows[labels["__name__"]].append(Series(labels, values))
        for group in self.rows.values():
            group.sort(key=lambda series: sorted(series.labels.items()))

    def all(self, name: str, /, **labels: str) -> list[Series]:
        """Match a subset of labels exactly."""
        return [s for s in self.rows.get(name, [])
                if all(s[key] == value for key, value in labels.items())]

    def get(self, name: str, /, **labels: str) -> Samples:
        """Only return data when the labels identify one time series."""
        matches = self.all(name, **labels)
        return matches[0].data if len(matches) == 1 else {}


def rates(values: Samples, factor: float = 1) -> Samples:
    """1m rates at interval end. Drop missed scrapes, resets and short pairs."""
    return {
        end: (values[end] - values[start]) * factor / (end - start)
        for start, end in pairwise(values)
        if 55 <= end - start <= 65 and values[end] >= values[start]
    }


def delta(values: Samples) -> float | None:
    """Observed counter increments. A reset doesn't establish a baseline."""
    diffs = [right - left for left, right in pairwise(values.values())
             if right >= left]
    return sum(diffs) if diffs else None


def number(value: float | None, divisor: float = 1, digits: int = 0) -> str:
    """Keep unknown counts, limits and sparse gauges visible."""
    return "?" if value is None else f"{value / divisor:.{digits}f}"


def peak(values: Samples, win: Window, unit: str, digits: int = 2) -> str:
    """Format the first maximum with its original timestamp."""
    if not values:
        return "?"
    stamp = max(values, key=values.__getitem__)
    return f"{number(values[stamp], 1, digits)}{unit} at {win.clock(stamp)}"


def summary(values: Samples, win: Window, unit: str) -> str:
    """Compare the peak rate with typical and last complete intervals."""
    if not values:
        return "no complete pairs"
    end = next(reversed(values))
    return (f"median {median(values.values()):.2f}  "
            f"peak {peak(values, win, unit)}  last {values[end]:.2f}"
            + (f" at {win.clock(end)}" if win.end - end > 75 else ""))


def top(items: list[str], limit: int = 3) -> str:
    """Bound each ranking and count omissions."""
    more = f" (+{len(items) - limit} more)" if len(items) > limit else ""
    return ", ".join(items[:limit]) + more
