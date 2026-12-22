"""VictoriaLogs evidence for triage. The caller supplies bounds and a budget.

Count on the server before ranking or paging. Keep the edge on sauna even
when investigating the desktop. Only -u fetches messages from the journal.
Journal times are receive times. A repeated row is evidence, too.
"""

import json
import re
from collections import Counter
from collections.abc import Callable
from datetime import datetime

type Query = Callable[[str], list[dict[str, str]]]

ERROR = "level:in(emerg,alert,crit,error)"
TOTALS = (f'count() total, count() if ({ERROR}) errors, '
          'count() if (level:"") unknown')
PID1 = 'service_name:="systemd" _PID:="1"'
NGINX_STREAM = '{host_name="sauna",service_name="nginx"}'
NGINX = NGINX_STREAM + ' SYSLOG_IDENTIFIER:="nginx" server.address:*'
STATUS = "http.response.status_code"
# In Dec 17-21 sauna logs, count() if (status:~"^5") returned 29 vs 35
# from grouping by status. Numeric ranges agree with the grouped counts.
SERVER_ERROR = f"{STATUS}:range[500,600)"
MAX_STARTS = 256


class Journal:
    """Report sections plus UTC epoch seconds for alignment with scrapes."""

    def __init__(self) -> None:
        self.edge: list[str] = []
        self.burst: tuple[float, float] | None = None
        self.vhosts: set[str] = set()
        self.changes: list[str] = []
        self.last: dict[str, float] = {}
        self.workloads: list[str] = []
        self.detail: list[str] = []
        self.errors: tuple[float, float] | None = None


def service_name(unit: str) -> str:
    """Map a system service to its log and profile stream.
    see: nixos/mods/o11y/collector/lib.nix
    """
    name, template, instance = unit.removesuffix(".service").partition("@")
    if name == "user" and template and (not instance or instance.isdigit()):
        return "user/systemd"
    return name + template


def _epoch(stamp: str) -> float:
    return datetime.fromisoformat(stamp).timestamp()


def _time(stamp: str, long: bool, minute: bool = False) -> str:
    """VL returns UTC. Keep fractional seconds for ordering near a switch."""
    fmt = "%m-%d %H:%M" if long else "%H:%M"
    return datetime.fromisoformat(stamp).strftime(
        fmt if minute else fmt + ":%S.%f")


def _label(value: str) -> str:
    """Bound even unexpected control characters in service and host names."""
    name = ascii(value)[1:-1] or "?"
    return name if len(name) <= 40 else name[:37] + "..."


def _peak(
    query: Query, selector: str, long: bool, *, units: bool = False,
) -> tuple[str, dict[str, str]]:
    """Keep the first busiest UTC minute, including partial minutes."""
    extra = f", values(UNIT) limit {MAX_STARTS} units" if units else ""
    row, = query(
        f"{selector} | stats by (_time:1m) count() n{extra} "
        "| sort by (n desc, _time) | limit 1")
    return f'{row["n"]} in {_time(row["_time"], long, True)}', row


# --- sauna edge --- #

def _edge(query: Query, report: Journal, long: bool) -> None:
    """Count all access rows. WebSocket lifetimes distort request latency.
    see: nixos/sauna/grafana/nginx.json
    """
    totals, = query(
        f'{NGINX} | stats count() total, '
        f'count() if ({STATUS}:range[100,600)) statuses, '
        f'count() if ({STATUS}:range[400,500)) client, '
        f'count() if ({SERVER_ERROR}) server, '
        f'min(_time) if ({SERVER_ERROR}) first, '
        f'max(_time) if ({SERVER_ERROR}) last, '
        'quantile(0.95,http.server.request.duration) '
        f'if (NOT {STATUS}:="101") p95')
    total = int(totals["total"])
    if not total:
        report.edge.append("nginx    no access rows")
        return
    missing = total - int(totals["statuses"])
    # VL samples large inputs. Replaying a busy week can change the p95.
    latency = (f'~{float(totals["p95"]) * 1000:g}ms'
               if "p95" in totals else "?")
    failures = int(totals["server"])
    report.edge.append(
        f'nginx    {total} requests   {totals["client"]} 4xx   '
        f'{failures} 5xx   p95 {latency} (excl 101)'
        + (f"   {missing} unknown status" if missing else ""))
    if not failures:
        return

    first, last = totals["first"], totals["last"]
    report.burst = _epoch(first), _epoch(last)
    span = f"5xx      {_time(first, long)} .. {_time(last, long)}"
    if first[:16] != last[:16]:
        peak, _ = _peak(query, f"{NGINX} {SERVER_ERROR}", long)
        span += f"   peak {peak}"
    report.edge.append(span)

    # Keep successful requests in each vhost's denominator.
    rows = query(
        f"{NGINX} | stats by (server.address) count() total, "
        f"count() if ({SERVER_ERROR}) errors, "
        f"uniq_values({STATUS}) if ({SERVER_ERROR}) statuses "
        "| filter errors:>0 | sort by (errors desc, server.address) "
        "| limit 3")
    groups: list[str] = []
    for row in rows:
        address = row["server.address"]
        report.vhosts.add(address)
        name = _label(address.removesuffix(".phlip9.com"))
        codes: list[str] = sorted(json.loads(row["statuses"]))
        status = "/".join(codes[:3])
        if len(codes) > 3:
            status += f" (+{len(codes) - 3} codes)"
        groups.append(f'{name} {row["errors"]}/{row["total"]} HTTP {status}')
    other = failures - sum(int(row["errors"]) for row in rows)
    if other > 0:
        groups.append(f"{other} other 5xx")
    report.edge.append("         " + "   ".join(groups))

    # A client 500 can come from an auth subrequest, before the app.
    # These are error log matches across vhosts, not extra failed requests.
    upstream, = query(
        f'{NGINX_STREAM} {ERROR} | stats '
        'count() if ("Connection refused" "upstream") refused, '
        'count() if ("auth request unexpected status") auth, '
        'count() if ("upstream timed out") timeouts')
    matches = [f"{upstream[key]} {label}" for key, label in (
        ("refused", "upstream refusals"), ("auth", "auth subrequest errors"),
        ("timeouts", "upstream timeouts")) if int(upstream[key])]
    if matches:
        report.edge.append("nginx error log  " + ", ".join(matches))


# --- selected host --- #

def _starts(query: Query, selector: str, host: str, count: int,
            report: Journal, long: bool) -> str:
    """Show the busiest minute, prioritizing repeats and affected vhosts."""
    line = f"PID 1    {host} {count} starts"
    if not count:
        return line
    minute, peak = _peak(query, f'{selector} {PID1} _msg:~"^Started "', long,
                         units=True)
    line += f"   {minute}"
    # VL returns arbitrary values when capped. Never rank a partial list.
    if int(peak["n"]) > MAX_STARTS:
        return line + "   unit list omitted"
    units: list[str] = json.loads(peak["units"])
    counts = Counter(unit.removesuffix(".service") or "?" for unit in units)
    related: set[str] = set()
    if host == "sauna" and report.vhosts:
        related = {v.removesuffix(".phlip9.com") for v in report.vhosts}
        related.add("nginx")
    names = sorted(counts, key=lambda name: (
        -counts[name], name not in related, name))
    top = [_label(name) + (f" x{counts[name]}" if counts[name] > 1 else "")
           for name in names[:3]]
    if len(names) > 3:
        top.append(f"+{len(names) - 3} units")
    return line + ("   " + ", ".join(top) if top else "")


def _totals(row: dict[str, str]) -> str:
    """Missing levels weaken any negative error claim."""
    line = f'journal  {row["errors"]} errors in {row["total"]} rows'
    if int(row["unknown"]):
        line += f'   {row["unknown"]} missing level'
    return line


def _workloads(query: Query, selector: str, row: dict[str, str],
               long: bool) -> list[str]:
    """Rank service streams and minutes independently of the excerpt cap."""
    count = int(row["errors"])
    line = _totals(row)
    if not count:
        return [line]
    errors = f"{selector} {ERROR}"
    peak, _ = _peak(query, errors, long)
    line += f"   {peak}"
    rows = query(
        f"{errors} | stats by (service_name) count() n "
        "| sort by (n desc, service_name) | limit 3")
    groups = [f'{_label(item.get("service_name", ""))} {item["n"]}'
              for item in rows]
    other = count - sum(int(item["n"]) for item in rows)
    if other > 0:
        groups.append(f"other {other}")
    return [line, "errors   " + ", ".join(groups)]


# --- scoped detail --- #

# Don't request arbitrary parsed fields. Suppress the whole message for
# likely credentials: their values may contain whitespace or line breaks.
_SENSITIVE = re.compile(
    r"password|passwd|secret|token|cookie|authorization|credential|bearer|"
    r"private[-_ ]?key|api[-_ ]?key|\b(?:key|pwd|auth)\s*[:=]|"
    r"://\S+[@?]|[?&](?:code|state|session)=|"
    r"\b(?:gh[pousr]_|github_pat_|glsa_|sk-)", re.IGNORECASE)


def _excerpt(message: str, unit: str = "") -> str:
    """Quote untrusted text on one line. Cap after escaping control chars."""
    if _SENSITIVE.search(message):
        return "[redacted]"
    if unit == "nginx.service":
        # Diagnostics can include request paths, client IPs and referrers.
        # Keep only known errors, never arbitrary substrings or metadata.
        match = re.search(
            r"auth request unexpected status: [0-9]{3}|Connection refused|"
            r"upstream (?:timed out|prematurely closed connection)|"
            r"no live upstreams|SSL_do_handshake\(\) failed",
            message.split(", client:", 1)[0])
        return json.dumps(match[0]) if match else "[redacted nginx error]"
    # Alloy repeats its timestamp and level in logfmt.
    match = re.fullmatch(r'time=\S+ level=\S+ msg="([^"]*)"', message)
    text = json.dumps(match[1] if match else message)
    # Long paths often precede the useful error at the end (e.g. Alloy).
    return text if len(text) <= 180 else text[:70] + " ... " + text[-105:]


def _detail(query: Query, host: str, unit: str, report: Journal,
            long: bool) -> None:
    """Scope PID 1 by UNIT. Instances share a stream, so match the unit too."""
    template = unit.endswith("@.service")
    name = json.dumps(service_name(unit))
    selector = f'{{host_name={json.dumps(host)},service_name={name}}}'
    if "@" in unit and not template:
        selector += f" _SYSTEMD_UNIT:={json.dumps(unit)}"
    match = "=" + json.dumps(unit)
    if template:
        prefix = re.escape(unit.removesuffix(".service"))
        match = "~" + json.dumps(f"^{prefix}.*[.]service$")
    pid = f'{{host_name={json.dumps(host)}}} {PID1} UNIT:{match}'
    # Frequent reloads can obscure a stop/start around a deploy.
    lifecycle = '_msg:~"^(Start(ed|ing)|Stopp(ed|ing)|Failed) "'
    events, = query(f"{pid} | stats count() n, "
                    f"count() if ({lifecycle}) transitions")
    count = int(events["n"])
    lines = report.detail
    lines.append(f"PID 1    {count} unit events observed")
    if count:
        prioritize = count > 6 and int(events["transitions"]) > 0
        if prioritize:
            pid += " " + lifecycle
        rows = query(f"{pid} | fields _time,_msg "
                     "| sort by (_time desc,_msg desc) | limit 6")
        if count > len(rows):
            what = " (showing latest start/stop/failure events)" if prioritize else ""
            lines.append(f"         {count - len(rows)} omitted{what}")
        for row in reversed(rows):
            stamp = _time(row["_time"], long)
            lines.append(f'  {stamp} {_excerpt(row["_msg"])}')

    counts, = query(
        f"{selector} | stats {TOTALS}, "
        f"min(_time) if ({ERROR}) first, max(_time) if ({ERROR}) last")
    count = int(counts["errors"])
    if not int(counts["total"]):
        lines.append("journal  no unit rows")
        return
    line = _totals(counts)
    if not count:
        lines.append(line)
        return
    first, last = counts["first"], counts["last"]
    report.errors = _epoch(first), _epoch(last)
    lines.append(f"{line}   {_time(first, long)} .. {_time(last, long)}")
    rows = query(f"{selector} {ERROR} | fields _time,level,_msg "
                 "| sort by (_time,_msg,level) | limit 6")
    for row in rows:
        lines.append(f'  {_time(row["_time"], long)} {row["level"]} '
                     f'{_excerpt(row["_msg"], unit)}')
    if count > len(rows):
        lines.append(f"         {count - len(rows)} later omitted")


def collect(query: Query, host: str, unit: str | None,
            long: bool = False) -> Journal:
    """Collect edge and fleet coverage even for a missing desktop journal."""
    report = Journal()
    _edge(query, report, long)
    rows = query(
        f"* | stats by (host_name) max(_time) last, {TOTALS}, "
        f'count() if ({PID1} _msg:~"^Started ") starts')
    hosts = {row["host_name"]: row for row in rows if "host_name" in row}
    report.last = {name: _epoch(row["last"]) for name, row in hosts.items()}
    if host not in hosts:
        report.workloads.append(f"journal  no rows on {host}")
        return report
    row = hosts[host]
    selector = f"{{host_name={json.dumps(host)}}}"
    report.changes.append(_starts(query, selector, host, int(row["starts"]),
                                  report, long))
    report.workloads = _workloads(query, selector, row, long)
    if unit:
        _detail(query, host, unit, report, long)
    return report
