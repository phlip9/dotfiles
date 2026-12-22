"""Fleet-wide scrape, alert and HTTPS coverage alongside the chosen host.

Count observations, including failures. Silence is ambiguous without the
inventory and timestamps. Desktop sleep and a lagging writer can look alike.
"""

import re
from itertools import pairwise
from math import ceil
from urllib.parse import urlsplit

from journal import Journal
from metrics import DROPS, INVENTORY, Metrics, delta, number, top
from window import HOSTS, Window


def coverage(vm: Metrics, logs: Journal, win: Window) -> list[str]:
    """Estimate 1m scrape coverage. Look at both ends and interior holes."""
    lines = []
    for host in HOSTS:
        targets = vm.all("up", instance=host)
        jobs = {target["job"] for target in targets}
        missing = set(INVENTORY[host]) - {"blackbox"} - jobs
        samples = [(stamp, count) for target in targets
                   for stamp, count in target.data.items()]
        seen = max((stamp for stamp, _ in samples), default=None)
        last_log = logs.last.get(host)
        failed = sorted((time, row["job"]) for row in targets
                        for time, value in row.data.items() if not value)
        expected = round(len(targets) * win.span / 60)
        total = f"/~{expected}" if targets and win.span >= 60 else ""
        scrapes = (f"{len(jobs)} jobs  up {len(samples)}{total}  "
                   f"{len(failed)} failed  last {win.clock(seen)}"
                   if seen is not None else "no scrape samples")
        lines.append(f"{host:<10} {scrapes}  "
                     f"log {win.clock(last_log) if last_log else '?'}")
        if last_log and win.end - last_log > 120:
            lines.append(f"{host} last log {win.end - last_log:.0f}s before end")
        if missing and win.span >= 60:
            lines.append(f"{host} absent vs current config (may differ)  "
                         + top(sorted(missing)))
        if failed:
            lines.append("failed scrapes  " + top([
                f"{job} at {win.clock(stamp)}" for stamp, job in failed]))
        gaps = sorted(
            ((end - start, row["job"], start, end) for row in targets
             for start, end in pairwise([win.start, *row.data, win.end])
             if end - start > 75), reverse=True,
        )
        if gaps:
            lines.append(f"{host} gaps  " + top([
                f"{job} {win.clock(start)} -> {win.clock(end)}"
                for _, job, start, end in gaps], limit=2))
    drops = []
    for name in sorted(vm.rows):
        if re.fullmatch(DROPS, name):
            for row in vm.all(name):
                if count := delta(row.data):
                    drops.append(f"{row['instance']} {name} +{count:g}")
    if drops:
        lines.append("delivery  " + top(drops))
    return lines


def alerts(vm: Metrics, win: Window) -> list[str]:
    """Only make a negative claim with every expected vmalert heartbeat."""
    beats = vm.get("ALERTS", alertname="Watchdog", alertstate="firing")
    ticks = range(ceil(win.start / 60), ceil(win.end / 60))
    seen = sum(beats.get(tick * 60) == 1 for tick in ticks)
    complete = seen == len(ticks) and seen > 0
    heartbeat = f"Watchdog {seen}/{len(ticks)}"
    episodes = []
    for row in vm.all("ALERTS"):
        if row["alertname"] == "Watchdog":
            continue
        active = [t for t, value in row.data.items() if value == 1]
        for index, stamp in enumerate(active):
            if index == 0 or stamp - active[index - 1] > 90:
                first = stamp
            if index + 1 == len(active) or active[index + 1] - stamp > 90:
                episodes.append((row["alertstate"], row.alert(), first, stamp))
    if not episodes:
        status = ("no other pending or firing seen" if complete
                  else "UNKNOWN alert coverage")
        return [f"alerts  {heartbeat}  {status}"]
    firing = sum(state == "firing" for state, *_ in episodes)
    episodes.sort(key=lambda item: (item[0] != "firing", -item[3], item[1]))
    lines = [f"alerts  {heartbeat}  {firing} firing, "
             f"{len(episodes) - firing} pending episodes"
             + ("" if complete else "  incomplete coverage")]
    for state, label, start, end in episodes[:3]:
        lines.append(f"{state} {label}  {win.clock(start)} .. {win.clock(end)}")
    if len(episodes) > 3:
        lines.append(f"{len(episodes) - 3} more episodes")
    return lines


def changes(vm: Metrics, win: Window) -> list[str]:
    """Use activation and boot timestamps, not the next scrape."""
    boot = vm.get("nixos_boots_total")
    gen = vm.get("nixos_system_generation")
    switches = vm.get("nixos_system_switch_timestamp_seconds")

    def extent(values: dict[float, float]) -> str:
        if not values:
            return "?"
        first = next(iter(values.values()))
        last = next(reversed(values.values()))
        return f"{first:g}" if first == last else f"{first:g} -> {last:g}"

    lines = [f"{win.host} generation {extent(gen)}  boot {extent(boot)}"]
    for name, values in (("switch", switches), ("boot", vm.get("node_boot_time_seconds"))):
        times = sorted({v for v in values.values() if win.start <= v < win.end})
        if times:
            lines.append(f"{name}  " + top([win.clock(t) for t in times]))
    return lines


def probes(vm: Metrics, logs: Journal, win: Window) -> list[str]:
    """Separate scrape failures, failed checks and time between probes."""
    checks = vm.all("probe_success")
    urls = {row["instance"] for row in checks}
    readings = [(stamp, row["instance"], value) for row in checks
                for stamp, value in row.data.items()]
    failures = sorted((stamp, url) for stamp, url, value in readings if not value)
    lines = [
        (f"HTTPS  {len(readings) - len(failures)}/{len(readings)} passed "
        f"across {len(urls)} URLs")
    ] if readings else ["HTTPS  no probe samples"]
    slow = [(value, stamp, row["instance"]) for row in vm.all("probe_duration_seconds")
            for stamp, value in row.data.items()]
    if slow:
        duration, stamp, url = max(slow)
        lines[0] += (f"  slowest {urlsplit(url).hostname} {duration * 1000:.0f}ms"
                     f" at {win.clock(stamp)}")
    if logs.burst and readings:
        start, end = logs.burst
        overlap = sum(start <= t <= end for t, _, _ in readings)
        lines.append(f"{overlap} probe samples between first and last 5xx")
    uncovered = logs.vhosts - {urlsplit(url).hostname for url in urls}
    if uncovered and readings:
        lines.append("no probe observed for " + top(sorted(uncovered)))
    missing = set(INVENTORY["probes"]) - urls
    if missing and win.span >= 60:
        lines.append("absent vs current probe config (may differ)  "
                     + top(sorted(missing)))
    gaps = []
    for row in checks:
        times = [win.start, *row.data, win.end]
        if max(b - a for a, b in pairwise(times)) > 75:
            gaps.append(row["instance"])
    if gaps:
        lines.append("probe gaps  " + top(gaps))
    downs = [row["instance"] for row in vm.all("up", job="blackbox")
             if 0 in row.data.values()]
    if downs:
        lines.append("blackbox scrape failed  " + top(downs))
    for stamp, url in failures[:3]:
        status = vm.get("probe_http_status_code", instance=url).get(stamp)
        phases = [(row.data[stamp], row["phase"])
                  for row in vm.all("probe_http_duration_seconds", instance=url)
                  if row.data.get(stamp, 0) > 0]
        phase = "?"
        if phases:
            seconds, name = max(phases)
            phase = f"{name} {seconds * 1000:.0f}ms"
        lines.append(f"failed {url} at {win.clock(stamp)}  "
                     f"HTTP {number(status)}  longest phase {phase}")
    if len(failures) > 3:
        lines.append(f"{len(failures) - 3} more failures")
    return lines
