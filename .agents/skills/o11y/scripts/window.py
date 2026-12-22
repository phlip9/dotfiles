"""Resolve one UTC interval for all triage reads. Never open a pasted URL."""

import re
import time
from datetime import UTC, datetime
from typing import NamedTuple
from urllib.parse import parse_qs, urlsplit

HOSTS = ("sauna", "phlipdesk")
DEFAULT_SPAN = 30 * 60
SECONDS = {"w": 604800, "d": 86400, "h": 3600, "m": 60, "s": 1}


def utc(stamp: float) -> str:
    """Preserve Grafana's millisecond precision, including on replay."""
    return datetime.fromtimestamp(stamp, UTC).isoformat(
        timespec="milliseconds"
    ).replace(".000+", "+").replace("+00:00", "Z")


def duration(seconds: float) -> str:
    """Format an exact MetricsQL range, even for sub-minute windows."""
    millis = round(seconds * 1000)
    for unit, size in SECONDS.items():
        if millis % (size * 1000) == 0:
            return f"{millis // (size * 1000)}{unit}"
    return f"{millis}ms"


def timestamp(value: str, now: float) -> float:
    """Keep offsets explicit. Grafana calendar rounding needs a timezone."""
    if value == "now":
        return now
    if match := re.fullmatch(r"now-(\d+)([smhdw])", value):
        return now - int(match[1]) * SECONDS[match[2]]
    if re.fullmatch(r"[0-9]{13}", value):
        return int(value) / 1000
    if re.fullmatch(r"[\d-]+T[\d:]+(?:\.\d{1,3})?(?:Z|[+-]\d\d:\d\d)", value):
        return datetime.fromisoformat(value).timestamp()
    raise ValueError("use RFC3339 with zone (to ms), epoch ms, now or now-30m")


class Window(NamedTuple):
    """Seconds since epoch. Triage uses [start, end) at ms precision."""

    start: float
    end: float
    host: str = "sauna"
    unit: str | None = None

    @property
    def span(self) -> float:
        return round(self.end - self.start, 3)

    def clock(self, stamp: float) -> str:
        """Show the date when a time of day could repeat."""
        return utc(stamp)[5 if self.span >= 86400 else 11:-1].replace("T", " ")


def dashboard(url: str) -> tuple[dict[str, str], list[str]]:
    """Extract only the dashboard bounds and host. Reject multi-selects."""
    parts = urlsplit(url)
    if parts.path.startswith("/goto/"):
        raise ValueError("expand the short link first or pass explicit bounds")
    if (parts.scheme != "https" or parts.netloc != "grafana.phlip9.com"
            or not re.match(r"^/d(?:-solo)?/[^/]+", parts.path)):
        raise ValueError("expected https://grafana.phlip9.com/d/<uid>")
    fields = parse_qs(parts.query, keep_blank_values=True, max_num_fields=100)
    args = {}
    warnings = []
    for key in ("from", "to", "var-instance"):
        if values := fields.pop(key, None):
            if len(values) != 1 or not values[0]:
                raise ValueError(f"ambiguous {key} in dashboard link")
            args[key] = values[0]
    if "time" in fields or "time.window" in fields:
        raise ValueError("use explicit from and to instead of time/time.window")
    ignored = sorted(key for key in fields if key.startswith("var-"))
    if ignored:
        warnings.append("ignored filters " + ", ".join(map(ascii, ignored)))
    if any(args.get(key, "now").startswith("now") for key in ("from", "to")):
        warnings.append("relative or missing link bounds move with now")
    return args, warnings


def parse(argv: list[str]) -> tuple[Window, bool, list[str]]:
    """Reject conflicting sources so a pasted incident can't silently move."""
    now = round(time.time(), 3)
    if not argv:
        return Window(now - DEFAULT_SPAN, now), False, []

    import argparse

    parser = argparse.ArgumentParser(
        prog="just o11y triage", allow_abbrev=False,
        description="Fleet overview plus one host. Defaults to the last 30m.",
    )
    parser.add_argument("url", nargs="?", help="Grafana /d/ link (parsed locally)")
    parser.add_argument("--from", dest="start", help="RFC3339, epoch ms or now-2h")
    parser.add_argument("--to", dest="end", help="same formats, default now")
    parser.add_argument("--host", choices=HOSTS, help="host detail, default sauna")
    parser.add_argument("-u", "--unit", help="system service, e.g. nginx.service")
    parser.add_argument("-v", "--verbose", action="store_true",
                        help="print reproducible reads on stderr")
    args = parser.parse_args(argv)
    try:
        fields, warnings = dashboard(args.url) if args.url else ({}, [])
        for key, value in (("from", args.start), ("to", args.end),
                           ("var-instance", args.host)):
            if value is not None:
                if key in fields and fields[key] != value:
                    raise ValueError(f"conflicting {key} in flags and link")
                fields[key] = value
        host = fields.get("var-instance", "sauna")
        if host not in HOSTS:
            raise ValueError("select one instance, sauna or phlipdesk")
        end = timestamp(fields.get("to", "now"), now)
        start = (timestamp(fields["from"], now) if "from" in fields
                 else end - DEFAULT_SPAN)
        if start < 0 or start >= end:
            raise ValueError("require 1970 <= from < to")
        unit = args.unit
        if unit is not None:
            if not re.fullmatch(r"[a-zA-Z0-9_][a-zA-Z0-9_.@:-]*", unit):
                raise ValueError("expected a single system service name")
            if unit.endswith((".slice", ".timer", ".scope", ".socket", ".target")):
                raise ValueError("unit detail supports system services only")
            if not unit.endswith(".service"):
                unit += ".service"
        return Window(start, end, host, unit), args.verbose, warnings
    except (ValueError, OverflowError) as error:
        parser.error(str(error))
