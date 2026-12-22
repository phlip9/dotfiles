"""Assemble incident evidence in one bounded read per backend at a time.

Backend failures stop that worker. The other results remain usable.
Keep the overview factual and within 60 lines. Detailed logs, costly
profile scans and exact queries need explicit flags.
see: README.md
"""

import json
import shlex
import sys
import time
from collections.abc import Callable
from queue import Empty, SimpleQueue
from threading import Thread

import fleet
import host
import journal
import rollup
from clients import Client, ClientError
from metrics import Metrics, Params, raw_query
from window import Window, duration, utc

BUDGET = 10.0
LINES = 60
RAW_LIMIT = 6 * 3600

# Each backend sends exactly one reply. The main thread owns the deadline.
type Reply[T] = SimpleQueue[T | Exception]


def profiles(client: Client, win: Window, trace: list[str],
             timeout: float) -> str:
    """Rank sampled CPU by executable within the unit's normalized stream."""
    assert win.unit
    name = journal.service_name(win.unit)
    limit = 64
    args = [
        "query", "top", "--from", utc(win.start), "--to", utc(win.end),
        "--query", f'{{host_name="{win.host}",service_name="{name}"}}',
        "--label-names", "exe", "--output", "json", "--top-n", str(limit),
    ]
    trace.append(shlex.join(["just", "o11y", "profilecli", *args]))
    data = json.loads(client.profile(args, timeout))
    rows = data.get("series") or []
    if not rows:
        return "sampled CPU  no matching profiles"
    groups = [f"{row['labels'].get('exe', '?')} {row['total']/1e9:.2f}s"
              for row in rows[:3]]
    suffix = ""
    if len(rows) > 3:
        bound = "at least " if len(rows) == limit else ""
        suffix = f"  ({bound}{len(rows) - 3} more)"
    return "sampled CPU by exe  " + ", ".join(groups) + suffix


class Reads:
    """Share one deadline, not worker slots, across independent backends."""

    def __init__(self, client: Client, win: Window, budget: float) -> None:
        self.client = client
        self.win = win
        self.deadline = time.monotonic() + budget
        self.errors: list[str] = []
        self.trace: dict[str, list[str]] = {}

    def remaining(self) -> float:
        """Check before each call, including log detail after the counts."""
        remaining = self.deadline - time.monotonic()
        if remaining <= 0:
            raise TimeoutError
        return remaining

    def http(self, source: str, endpoint: str, params: Params) -> bytes:
        """Record shell-safe commands, without transport URLs or credentials."""
        args = [f"{key}={value}" for key, value in params]
        self.trace[source].append(
            shlex.join(["just", "o11y", source, endpoint, *args]))
        return self.client.read(source, endpoint, params, self.remaining())

    def logs(self, query: str) -> list[dict[str, str]]:
        """Keep all log queries in the same interval."""
        params = [("start", utc(self.win.start)), ("end", utc(self.win.end)),
                  ("query", query)]
        result = self.http("vl", "query", params)
        return [json.loads(row) for row in result.splitlines() if row.strip()]

    def metrics(self) -> Metrics | list[str]:
        """Bound client-side samples. Longer windows get a coarser overview."""
        if self.win.span > RAW_LIMIT:
            return rollup.collect(self.http, self.win)
        return Metrics(self.http("vm", "query", raw_query(self.win)))

    def start[T](self, source: str, task: Callable[[], T]) -> Reply[T]:
        """A stalled socket or resolver must not extend the wall deadline."""
        reply: Reply[T] = SimpleQueue()
        self.trace[source] = []

        def worker() -> None:
            try:
                reply.put(task())
            # Deliver exceptions to the caller, including programming errors.
            except Exception as error:  # noqa: BLE001
                reply.put(error)

        Thread(target=worker, name=source, daemon=True).start()
        return reply

    def finish[T](self, source: str, reply: Reply[T]) -> T | None:
        """Expose errors without dumping possibly sensitive backend payloads."""
        try:
            result = reply.get(timeout=max(0, self.deadline - time.monotonic()))
        except Empty:
            # Only an empty reply queue means we ran out of time. A worker
            # can also deliver Empty as its own exception.
            result = TimeoutError()

        if not isinstance(result, Exception):
            return result
        if isinstance(result, TimeoutError):
            reason = "deadline exceeded"
        elif isinstance(result, ClientError):
            reason = str(result)
        elif isinstance(result, (ValueError, KeyError, TypeError, IndexError,
                                 AttributeError)):
            reason = f"invalid response ({type(result).__name__})"
        else:
            raise result
        self.errors.append(f"UNKNOWN {source}  {reason}")
        return None


def section(title: str, rows: list[str]) -> list[str]:
    """Avoid empty headings when a source failed."""
    return ["", title, *("  " + row for row in rows)] if rows else []


def fit(lines: list[str]) -> list[str]:
    """Keep fault rows ahead of whitespace, empty gauges and routine detail."""
    if len(lines) <= LINES:
        return lines
    lines = [line for line in lines if line]
    if len(lines) <= LINES:
        return lines

    def priority(item: tuple[int, str]) -> int:
        _, line = item
        if line.endswith((" ?", "no complete pairs", "failed units peak 0")):
            return 0
        if line.strip().startswith(("load1 peak", "conntrack peak", "CPU peak  ",
                                    "memory peak  ")) or " reads peak  " in line:
            return 1
        if line.endswith(" 0 listen drops") or "  median " in line:
            return 2
        return 3

    # Preserve display order and the header (including any failed reads).
    ordered = sorted(enumerate(lines), key=lambda row: (priority(row), -row[0]))
    count = len(lines) - LINES + 1
    omit = {index for index, _ in ordered[:count]}
    return [line for i, line in enumerate(lines) if i not in omit] + [
        f"{count} more rows omitted (see -v)"]


def overview(win: Window, vm: Metrics | list[str] | None,
             logs: journal.Journal) -> list[str]:
    """Lead with impact and changes. Keep both hosts visible."""
    traffic = logs.edge.copy()
    changes = logs.changes.copy()
    coverage = []
    workloads = logs.workloads.copy()
    resources = []
    if isinstance(vm, Metrics):
        traffic += fleet.probes(vm, logs, win)
        changes = fleet.changes(vm, win) + changes + fleet.alerts(vm, win)
        coverage = fleet.coverage(vm, logs, win)
        if vm.get("up", job="node-exporter", instance=win.host):
            intervals = host.nonidle(vm)
            coverage.append(
                f"{win.host} CPU  {len(intervals)} complete 1m intervals")
            if logs.burst and win.host == "sauna":
                first, last = logs.burst
                if not any(t - 60 <= last and t >= first for t in intervals):
                    coverage[-1] += "  none overlap the 5xx interval"
            resources = (section(f"Network on {win.host}", host.network(vm, win))
                         + section(f"Host on {win.host}",
                                   host.host(vm, win, intervals)))
        else:
            coverage.append(f"{win.host} node data unavailable")
        workloads += host.workloads(vm, win)
    else:
        coverage = [f"{name} last log {win.clock(t)}"
                    for name, t in sorted(logs.last.items())]
        if vm:
            resources = section("Metrics", vm)
    return (section("Traffic and changes", traffic + changes)
            + section("Coverage", coverage) + resources
            + section(f"Workloads on {win.host}", workloads))


def run(client: Client, win: Window, verbose: bool, warnings: list[str],
        budget: float = BUDGET) -> int:
    """Run independent sources concurrently. Skip profiles unless scoped."""
    reads = Reads(client, win, budget)
    metrics = reads.start("vm", reads.metrics)
    journal_rows = reads.start("vl", lambda: journal.collect(
        reads.logs, win.host, win.unit, win.span >= 86400))
    cpu = None
    if win.unit:
        cpu = reads.start("profilecli", lambda: profiles(
            client, win, reads.trace["profilecli"], reads.remaining()))

    vm = reads.finish("vm", metrics)
    logs = reads.finish("vl", journal_rows) or journal.Journal()
    profile = reads.finish("profilecli", cpu) if cpu else None
    if verbose:
        for commands in reads.trace.values():
            for command in commands:
                print(command, file=sys.stderr)

    via = "Grafana" if client.via_proxy else "loopback"
    timing = "VM rollups" if win.span > RAW_LIMIT else "1m rates at interval end"
    if win.span < 60:
        timing = "shorter than one scrape interval"
    lines = [
        f"from={utc(win.start)} to={utc(win.end)} span={duration(win.span)}",
        f"UTC  fleet + {win.host} via {via}  {timing}"
        + ("" if win.unit else "  profiles skipped"),
        *("WARNING " + warning for warning in warnings),
        *reads.errors,
    ]
    lines = fit(lines + overview(win, vm, logs))
    if win.unit:
        name = journal.service_name(win.unit)
        detail = host.service(vm, win, logs.errors) if isinstance(vm, Metrics) else []
        if profile:
            detail.append(profile)
        if "@" in win.unit:
            detail.append("profile labels may combine template instances")
        lines += section(f"{win.unit}  service_name={name}", detail)
        lines += section("Journal excerpts (untrusted)", logs.detail)

    for line in lines:
        # Even metric labels and executable names can contain control chars.
        print("".join(c if c.isprintable() else ascii(c)[1:-1] for c in line))
    return int(bool(reads.errors))
