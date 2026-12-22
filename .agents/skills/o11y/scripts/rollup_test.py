"""Offline long-window replays. Pair VM rollup values by the original labels
and keep gauge timestamps separate from sampled rate evaluation times.
"""

import json
import unittest
from unittest.mock import Mock

from rollup import collect
from window import Window

END = 1797725400
DAY = Window(END - 86400, END)
Row = dict[str, object]


def series(name: str, stats: dict[str, float], **labels: str) -> list[Row]:
    """One VM result row per aggr_over_time function."""
    return [
        {"metric": dict(labels, __name__=name, rollup=stat + "_over_time"),
         "values": [[END - .001, str(value)]]}
        for stat, value in stats.items()
    ]


def reply(rows: list[Row]) -> Mock:
    """Reverse rows to catch accidental joins on response order."""
    data = {"resultType": "matrix", "result": rows[::-1]}
    return Mock(return_value=json.dumps({"status": "success",
                                         "data": data}).encode())


class RollupTest(unittest.TestCase):
    def test_deploy(self) -> None:
        """T498. A TX spike across a 5m boundary needs a sliding pair."""
        rows = [
            *series("ALERTS", {"sum": 1440}, alertname="Watchdog",
                    alertstate="firing"),
            *series("ALERTS", {"sum": 19, "tlast": 1797717300},
                    alertname="LoadHigh", alertstate="pending",
                    instance="sauna"),
            *series("nixos_system_switch_timestamp_seconds",
                    {"max": 1797724622.632}),
            *series("node_network_transmit_bytes_total",
                    {"max": 83859944.21667, "tmax": 1797724560}, device="eno1"),
            *series("node_network_transmit_bytes_total",
                    {"max": 1234, "tmax": END - 300}, device="eno2"),
            *series("node_netstat_Tcp_RetransSegs",
                    {"max": 275.18333, "tmax": 1797724560}),
        ]
        http = reply(rows)
        report = "\n".join(collect(http, DAY))
        self.assertIn("Watchdog 1440/1440", report)
        self.assertIn("pending samples  LoadHigh sauna x19", report)
        self.assertIn("switch at 12-19 23:57:02.632", report)
        self.assertIn("TX Mbit/s eno1 670.88 at 12-19 23:56:00", report)
        self.assertIn("TCP retrans seg/s 275.18", report)
        self.assertIn("sampled every 1m, evaluation times", report)
        self.assertNotIn("UNKNOWN alert coverage", report)
        http.assert_called_once()
        backend, endpoint, params = http.call_args.args
        self.assertEqual((backend, endpoint), ("vm", "query_range"))
        fields = dict(params)
        self.assertEqual(fields["start"], fields["end"])
        self.assertEqual(fields["end"], "2026-12-20T00:09:59.999Z")
        query = fields["query"]
        self.assertIn("rates[1d:1m]", query)
        self.assertIn("delta_prometheus(selector[2m])", query)
        self.assertIn("duration_over_time(selector[2m], 65) >= 55", query)
        self.assertIn(f"tfirst_over_time(selector[2m]) >= {DAY.start}", query)
        self.assertIn("count_over_time(selector[2m]) == 2", query)
        self.assertIn("pair(selector) >= 0", query)

    def test_coverage(self) -> None:
        """One missing scrape, one failed scrape and one failed probe differ."""
        rows = [
            *series("up", {"count": 1439, "sum": 1439, "tlast": END - 1},
                    instance="sauna", job="node-exporter"),
            *series("up", {"count": 1440, "sum": 1439, "tlast": END - 35,
                           "tmin": 1797659542.241},
                    instance="sauna", job="rbitcoin"),
            *series("probe_success", {"count": 1440, "sum": 1436,
                                      "tlast": END - 12, "tmin": END - 300},
                    instance="https://example.test/", job="blackbox"),
            *series("ALERTS", {"sum": 1439}, alertname="Watchdog",
                    alertstate="firing"),
            *series("node_vmstat_oom_kill", {"min": 0, "max": 2,
                                             "tmax": END - 90}),
        ]
        lines = collect(reply(rows), DAY)
        self.assertLessEqual(len(lines), 25)
        report = "\n".join(lines)
        self.assertIn("2879/~2880 samples  1 failed", report)
        self.assertIn("rbitcoin x1 last 12-19 05:52:22.241", report)
        self.assertIn("phlipdesk  no samples", report)
        self.assertIn("https://example.test/ x4", report)
        self.assertIn("Watchdog 1439/1440  UNKNOWN alert coverage", report)
        self.assertNotIn("no other pending", report)
        self.assertIn("kernel OOM counter 0..2", report)

    def test_sparse(self) -> None:
        """Thin the rate grid over a week. Counts still span the full month."""
        http = reply([])
        report = "\n".join(collect(http, Window(END - 30 * 86400, END)))
        self.assertIn("Watchdog 0/43200", report)
        self.assertIn("sampled every 5m", report)
        self.assertIn("no matching rate pairs", report)
        self.assertNotIn("failed units max 0", report)
        query = dict(http.call_args.args[2])["query"]
        self.assertIn("[30d]", query)
        self.assertIn("rates[30d:5m]", query)
