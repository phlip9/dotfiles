"""Replay selected VictoriaLogs results offline. Preserve receive order,
duplicate messages and total counts across display limits.
"""

import json
import unittest
from unittest.mock import Mock

from journal import collect, service_name

FIRST = "2026-12-19T23:57:00.585318Z"
LAST = "2026-12-19T23:57:05.741963Z"
MINUTE = "2026-12-19T23:57:00Z"
NO_TRAFFIC = [{"total": "0"}]
QUIET = {"host_name": "sauna", "last": LAST, "total": "1",
         "errors": "0", "unknown": "0", "starts": "0"}


class JournalTest(unittest.TestCase):
    def test_switch(self) -> None:
        """T498. Per-vhost denominators and minute clusters survive ranking."""
        query = Mock(side_effect=[
            [{"total": "2797", "statuses": "2797", "client": "368",
              "server": "13", "p95": "0.371", "first": FIRST, "last": LAST}],
            [{"server.address": "agent-center.phlip9.com", "total": "1053",
              "errors": "8", "statuses": '["500"]'},
             {"server.address": "sauna.phlip9.com", "total": "496",
              "errors": "3", "statuses": '["502"]'},
             {"server.address": "paseo.phlip9.com", "total": "101",
              "errors": "2", "statuses": '["502"]'}],
            [{"refused": "13", "auth": "8", "timeouts": "0"}],
            [dict(QUIET, total="13016", errors="90", starts="33"),
             dict(QUIET, host_name="phlipdesk")],
            [{"_time": MINUTE, "n": "31", "units": json.dumps(
                ["nginx.service", "agent-center.service", "paseo.service"]
                + [f"service-{i}.service" for i in range(28)])}],
            [{"_time": MINUTE, "n": "75"}],
            [{"service_name": "github-agent-authd", "n": "58"},
             {"service_name": "nginx", "n": "24"},
             {"service_name": "grafana", "n": "4"}],
        ])
        report = collect(query, "sauna", None)
        edge = "\n".join(report.edge)
        self.assertIn("368 4xx   13 5xx   p95 ~371ms", edge)
        self.assertIn("13 upstream refusals, 8 auth subrequest errors", edge)
        self.assertNotIn("upstream timeouts", edge)
        self.assertIn("agent-center 8/1053 HTTP 500", edge)
        self.assertIn("paseo 2/101 HTTP 502", edge)
        self.assertIn("sauna 3/496 HTTP 502", edge)
        self.assertEqual(report.burst, (1797724620.585318, 1797724625.741963))
        self.assertIn("agent-center.phlip9.com", report.vhosts)
        self.assertEqual(set(report.last), {"sauna", "phlipdesk"})
        self.assertIn("33 starts   31 in 23:57", report.changes[0])
        self.assertIn("agent-center, nginx, paseo, +28", report.changes[0])
        self.assertIn("90 errors in 13016 rows   75 in 23:57",
                      report.workloads[0])
        self.assertIn("nginx 24, grafana 4, other 4", report.workloads[1])
        first_query = query.call_args_list[0].args[0]
        self.assertIn('if (NOT http.response.status_code:="101")', first_query)
        self.assertIn("http.response.status_code:range[500,600)", first_query)
        self.assertEqual(report.detail, [])
        self.assertEqual(query.call_count, 7)

    def test_quiet_and_missing(self) -> None:
        """Separate an absent host, missing fields and zero errors."""
        query = Mock(side_effect=[NO_TRAFFIC, [QUIET]])
        report = collect(query, "phlipdesk", None)
        self.assertIn('host_name="sauna"', query.call_args_list[0].args[0])
        self.assertEqual(report.workloads, ["journal  no rows on phlipdesk"])
        self.assertNotIn("phlipdesk", report.last)
        self.assertEqual(report.changes, [])
        query = Mock(side_effect=[
            [{"total": "1", "statuses": "1", "client": "0", "server": "0"}],
            [dict(QUIET, unknown="1")],
        ])
        report = collect(query, "sauna", None)
        self.assertIn("p95 ?", report.edge[0])
        self.assertIsNone(report.burst)
        self.assertIn("1 missing level", report.workloads[0])
        self.assertEqual(query.call_count, 2)

    def test_start_loop(self) -> None:
        """Rank repeated starts. Suppress incomplete unit rankings."""
        for starts in (8, 500):
            units = ["first.service"] + ["loop.service"] * (starts - 1)
            query = Mock(side_effect=[
                NO_TRAFFIC, [dict(QUIET, starts=str(starts))],
                [{"_time": MINUTE, "n": str(starts),
                  "units": json.dumps(units[:256])}],
            ])
            report = collect(query, "sauna", None, long=True)
            line, = report.changes
            self.assertIn(f"{starts} in 12-19 23:57", line)
            if starts == 8:
                self.assertIn("loop x7, first", line)
            else:
                self.assertIn("unit list omitted", line)
                self.assertNotIn("loop", line)

    def test_instance(self) -> None:
        """Template siblings share a stream but have separate units."""
        self.assertEqual(service_name("user@1000.service"), "user/systemd")
        self.assertEqual(service_name("getty@.service"), "getty@")
        query = Mock(side_effect=[
            NO_TRAFFIC, [QUIET], [{"n": "8", "transitions": "2"}],
            [{"_time": LAST, "_msg": "started"},
             {"_time": FIRST, "_msg": "stopped"}],
            [{"total": "0", "errors": "0", "unknown": "0"}],
        ])
        report = collect(query, "sauna", "getty@tty1.service", long=True)
        pid = query.call_args_list[2].args[0]
        self.assertIn('_PID:="1" UNIT:="getty@tty1.service"', pid)
        unit = query.call_args_list[-1].args[0]
        self.assertIn('service_name="getty@"', unit)
        self.assertIn('_SYSTEMD_UNIT:="getty@tty1.service"', unit)
        self.assertIn("6 omitted", report.detail[1])
        self.assertIn('Stopp(ed|ing)', query.call_args_list[3].args[0])
        self.assertIn('12-19 23:57:00.585318 "stopped"', report.detail[2])
        self.assertIn("started", report.detail[3])
        self.assertIn("no unit rows", report.detail[4])

    def test_nginx_detail(self) -> None:
        """Only show diagnostic categories, even for an unfamiliar error."""
        query = Mock(side_effect=[
            NO_TRAFFIC, [QUIET], [{"n": "0"}],
            [{"total": "2", "errors": "2", "unknown": "0",
              "first": FIRST, "last": LAST}],
            [{"_time": FIRST, "level": "error",
              "_msg": "Connection refused, client: IP, request: GET /private"},
             {"_time": LAST, "level": "error",
              "_msg": "open() '/private/path' failed"}],
        ])
        lines = "\n".join(collect(query, "sauna", "nginx.service").detail)
        self.assertIn("Connection refused", lines)
        self.assertIn("[redacted nginx error]", lines)
        self.assertNotIn("private", lines)

    def test_alloy(self) -> None:
        """T477 duplicates and T446 page overflow. Messages are untrusted."""
        first = "2026-12-21T19:32:43.445489Z"
        last = "2026-12-21T19:33:33.684701Z"
        messages = [
            "time=stamp level=ERROR msg=\"cannot allocate memory\"",
            "Cookie: do-not-print",
            "batch delete: key does not exist",
            "batch delete: key does not exist",
            "escape\x1b[0m\nsecond line",
            "a" * 300 + "key too big for map",
        ]
        times = [first, "2026-12-21T19:32:43.447039Z",
                 "2026-12-21T19:32:48.390690Z", "2026-12-21T19:32:48.390690Z",
                 "2026-12-21T19:33:32.074949Z", last]
        rows = [{"_time": stamp, "level": "error", "_msg": msg}
                for stamp, msg in zip(times, messages, strict=True)]
        for count in (6, 929):
            query = Mock(side_effect=[
                NO_TRAFFIC,
                [dict(QUIET, total=str(count), errors=str(count))],
                [{"_time": first, "n": str(count)}],
                [{"service_name": "alloy", "n": str(count)}],
                [{"n": "0"}],
                [{"total": str(count), "errors": str(count), "unknown": "0",
                  "first": first, "last": last}], rows,
            ])
            report = collect(query, "sauna", "alloy.service")
            text = "\n".join(report.detail)
            self.assertIn(f"{count} errors", text)
            self.assertIn("19:32:43.445489 .. 19:33:33.684701", text)
            self.assertIsNotNone(report.errors)
            self.assertIn('"cannot allocate memory"', text)
            self.assertNotIn("do-not-print", text)
            self.assertIn("[redacted]", text)
            self.assertIn(r"escape\u001b[0m\nsecond line", text)
            self.assertIn(" ... ", text)
            self.assertIn("key too big for map", text)
            self.assertEqual(text.count("key does not exist"), 2)
            self.assertEqual(report.detail[4], report.detail[5])
            self.assertEqual("923 later omitted" in text, count == 929)
            self.assertIn("| limit 6", query.call_args_list[-1].args[0])
