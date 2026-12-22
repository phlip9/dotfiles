"""Replay sanitized incidents and negative controls through the whole CLI.

Keep cases small. Test what changes the next query, unsafe claims and
the default line budget. No credentials, subprocesses or live data.
"""

import io
import json
import shlex
import threading
import unittest
from contextlib import redirect_stderr, redirect_stdout
from queue import Empty, SimpleQueue
from unittest.mock import patch

import o11y
import triage
from clients import Client, ClientError
from metrics import DISK, INVENTORY, Metrics, Params, Samples, delta, rates
from window import HOSTS, Window, utc

END = 1797725400
WIN = Window(END - 1800, END)
ARGS = ["triage", "--from", utc(WIN.start), "--to", utc(WIN.end)]
BEATS: Samples = {WIN.start + i * 60: 1 for i in range(30)}
NODE: Samples = {t + 59.107: 1 for t in BEATS}


class Fixture(Client):
    """Serve the wire formats at the Client boundary. Fail on extra reads."""

    def __init__(self) -> None:
        super().__init__(via_proxy=False)
        self.rows: list[dict[str, object]] = []
        self.params: list[Params] = []
        self.logs = [
            [{"total": "72", "statuses": "72", "server": "0", "client": "1",
              "p95": "0.05"}],
            [{"host_name": name, "total": "100", "errors": "0", "starts": "0",
              "unknown": "0", "last": utc(END - 10)} for name in HOSTS],
        ]
        self.calls: list[str] = []
        self.failure = ""

    def add(self, name: str, values: Samples, /, **labels: str) -> None:
        self.rows.append({"metric": dict(__name__=name, **labels),
                          "values": [[t, str(v)] for t, v in values.items()]})

    def fleet(self, beats: Samples, node: Samples) -> None:
        """Full inventory with independent Watchdog and node coverage."""
        self.add("ALERTS", beats, alertname="Watchdog", alertstate="firing")
        for host in HOSTS:
            for job in INVENTORY[host]:
                if job != "blackbox":
                    values = node if job == "node-exporter" else BEATS
                    self.add("up", values, job=job, instance=host)
        for url in INVENTORY["probes"]:
            for name in ("up", "probe_success"):
                self.add(name, BEATS, instance=url, job="blackbox")
        self.add("node_cpu_seconds_total", {t: t - WIN.start for t in node})
        self.add("node_systemd_units", {t: 0 for t in node})

    def read(self, backend: str, endpoint: str, params: Params,
             timeout: float) -> bytes:
        self.calls.append(backend)
        self.params.append(params)
        if backend == self.failure:
            raise ClientError("unavailable")
        assert endpoint == "query" and 0 < timeout <= triage.BUDGET
        if backend == "vm":
            return json.dumps({"status": "success", "data": {
                "resultType": "matrix", "result": self.rows}}).encode()
        assert backend == "vl"
        return b"\n".join(json.dumps(row).encode() for row in self.logs.pop(0))

    def profile(self, args: list[str], timeout: float) -> bytes:
        self.calls.append("profilecli")
        assert '{host_name="sauna",service_name="alloy"}' in args
        if self.failure == "profilecli":
            raise ClientError("unavailable")
        return b'{"series":[{"labels":{"exe":"alloy"},"total":81755100978}]}'


class ReportTest(unittest.TestCase):
    def setUp(self) -> None:
        self.client = Fixture()

    def report(self, *args: str, status: int = 0) -> str:
        out, err = io.StringIO(), io.StringIO()
        with (patch("o11y.Client", return_value=self.client),
              redirect_stdout(out), redirect_stderr(err)):
            code = o11y.main([*ARGS, *args])
        self.assertEqual(code, status, out.getvalue())
        self.stderr = err.getvalue()
        return out.getvalue()

    def test_quiet(self) -> None:
        """No profile scan, raw log text, inventories or routine PG/CI."""
        self.client.fleet(BEATS, NODE)
        self.client.add("pg_up", BEATS)
        self.client.add("nixbot_work_queue_oldest_age_seconds", BEATS)
        report = self.report()
        self.assertIn("Watchdog 30/30  no other pending or firing seen", report)
        for text in ("pg_up", "nixbot", "healthy", "UNKNOWN", "excerpts",
                     "absent", "gaps", "upstream", "alertmanager"):
            self.assertNotIn(text, report)
        self.assertNotIn("profilecli", self.client.calls)
        self.assertEqual(self.stderr, "")
        self.assertLessEqual(len(report.splitlines()), 60)

    def test_deploy(self) -> None:
        """T498. The TX peak predates the 5xx burst. No usable pair spans it."""
        node: Samples = {t: 1 for t in NODE if t != WIN.start + 16 * 60 + 59.107}
        self.client.fleet(BEATS, node)
        begin = WIN.start + 15 * 60 + 59.107
        tx: Samples = {begin - 60: 0, begin: 5031600000, begin + 120: 50e9}
        self.client.add("node_network_receive_bytes_total", node, device="eno1")
        self.client.add("node_network_transmit_bytes_total", tx, device="eno1")
        self.client.add("nixos_system_generation", {begin: 124, begin + 100: 125})
        self.client.add("nixos_system_switch_timestamp_seconds",
                        {begin: WIN.start - 86400, begin + 100: 1797724622.632})
        self.client.logs[0:1] = [
            [{"total": "2797", "statuses": "2797", "server": "13",
              "client": "368", "p95": "0.371",
              "first": "2026-12-19T23:57:00.585318Z",
              "last": "2026-12-19T23:57:05.741963Z"}],
            [{"server.address": "agent-center.phlip9.com", "total": "1053",
              "errors": "8", "statuses": '["500"]'}],
            [{"refused": "13", "auth": "8", "timeouts": "0"}],
        ]
        report = self.report("-v")
        for text in ("13 5xx", "8/1053", "180/180 passed", "0 probe samples",
                     "generation 124 -> 125", "switch  23:57:02.632",
                     "27 complete 1m intervals", "none overlap",
                     "670.88 Mbit/s at 23:55:59.107"):
            self.assertIn(text, report)
        commands = [shlex.split(line) for line in self.stderr.splitlines()]
        self.assertEqual(len(commands), len(self.client.calls))
        self.assertTrue(all(cmd[:2] == ["just", "o11y"] for cmd in commands))
        self.assertEqual(commands[0][2], "vm")
        for cmd in commands[1:]:
            self.assertIn("start=" + utc(WIN.start), cmd)
            self.assertIn("end=" + utc(END), cmd)

    def test_partial(self) -> None:
        """One backend fails once. Other observations survive in both cases."""
        for source, kept in (("vl", "Watchdog"), ("vm", "72 requests")):
            with self.subTest(source=source):
                self.client = Fixture()
                self.client.fleet(BEATS, NODE)
                self.client.failure = source
                report = self.report(status=1)
                self.assertEqual(self.client.calls.count(source), 1)
                self.assertIn(f"UNKNOWN {source}", report)
                self.assertIn(kept, report)

    def test_deadline(self) -> None:
        """A stalled backend cannot starve the other worker."""
        started = threading.Event()
        release = threading.Event()
        reads = triage.Reads(self.client, WIN, 10)
        slow = reads.start("vm", lambda: (started.set(), release.wait(5)))
        try:
            self.assertTrue(started.wait(2))
            fast = reads.start("vl", lambda: 3)
            self.assertEqual(reads.finish("vl", fast), 3)
            reads.deadline = 0
            self.assertIsNone(reads.finish("vm", slow))
            self.assertIn("deadline exceeded", reads.errors[0])
            with self.assertRaises(TimeoutError):
                reads.remaining()
        finally:
            release.set()
            self.assertEqual(slow.get(timeout=2), (None, True))

    def test_worker_errors(self) -> None:
        """Report bad data without leaking it. Let programming errors escape."""
        reads = triage.Reads(self.client, WIN, 10)
        bad = reads.start("vm", lambda: int("sensitive"))
        self.assertIsNone(reads.finish("vm", bad))
        self.assertEqual(reads.errors,
                         ["UNKNOWN vm  invalid response (ValueError)"])
        bug = reads.start("vl", lambda: 1 / 0)
        with self.assertRaises(ZeroDivisionError):
            reads.finish("vl", bug)
        # A worker's own Empty must survive the reply queue's timeout handler.
        source: SimpleQueue[int] = SimpleQueue()
        empty = reads.start("vm", source.get_nowait)
        with self.assertRaises(Empty):
            reads.finish("vm", empty)

    def test_watchdog_gap_and_absent_desktop(self) -> None:
        self.client.add("ALERTS", {t: 1 for t in BEATS if t != END - 120},
                        alertname="Watchdog", alertstate="firing")
        self.client.add("up", {END - 60: 0}, job="node-exporter", instance="sauna")
        self.client.logs[1].pop()
        report = self.report("--host", "phlipdesk")
        for text in ("Watchdog 29/30", "UNKNOWN alert coverage",
                     "failed scrapes", "phlipdesk absent", "no rows on phlipdesk"):
            self.assertIn(text, report)
        self.assertNotIn("no other pending", report)
        self.assertNotIn("0 errors", report)

    def test_alert_history_and_probe(self) -> None:
        """A previously firing alert matters after resolution."""
        self.client.fleet(BEATS, NODE)
        for state, offset in (("pending", 600), ("firing", 540)):
            self.client.add("ALERTS", {END - offset: 1}, alertstate=state,
                            alertname="ProbeFailed", instance="https://test/")
        self.client.add("probe_success", {END - 540: 0}, instance="https://test/")
        self.client.add("probe_http_duration_seconds", {END - 540: .15},
                        instance="https://test/", phase="tls")
        self.client.add("node_filesystem_avail_bytes", {END - 60: 1024**3},
                        mountpoint="/")
        self.client.add("node_filesystem_readonly", {END - 60: 1}, mountpoint="/")
        self.client.add("node_filesystem_device_error", {END - 60: 1},
                        mountpoint="/boot")
        for job in ("alloy", "vmagent"):
            self.client.add("ALERTS", {END - 60: 1}, alertstate="pending",
                            alertname="TargetDown", job=job, instance="sauna")
        report = self.report()
        for text in ("1 firing, 3 pending", "firing ProbeFailed",
                     "TargetDown sauna alloy", "TargetDown sauna vmagent",
                     "/boot device_error",
                     "failed https://test/", "tls 150ms", "readonly at",
                     "/ min free 1.00 GiB"):
            self.assertIn(text, report)

    def test_unit(self) -> None:
        """Charge hit its peak after the errors. Keep cache and OOM separate."""
        for failure in ("", "profilecli"):
            self.client = Fixture()
            self.client.failure = failure
            at = END - 60
            unit = "alloy.service"
            for name, value in (("memory_bytes", 2147291136),
                                ("memory_max_bytes", 2147483648),
                                ("oom_kills_total", 0)):
                self.client.add("nixos_cgroup_" + name,
                                {at - 60: 0, at: value}, unit=unit)
            self.client.add("nixos_cgroup_memory_stat_bytes",
                            {at: 1425 * 1024**2}, unit=unit, type="file")
            self.client.add("node_systemd_unit_state", BEATS, name=unit,
                            state="active")
            self.client.add("node_systemd_unit_state", {at: 0}, name=unit,
                            state="failed")
            self.client.add("go_gc_gomemlimit_bytes", {at: 1500 * 1024**2},
                            job="alloy")
            last = utc(at - 64)
            self.client.logs.extend([
                [{"n": "0"}],
                [{"total": "1", "errors": "1", "unknown": "0",
                  "first": last, "last": last}],
                [{"_time": last, "_msg": "batch delete", "level": "error"}],
            ])
            report = self.report("-u", "alloy", status=int(bool(failure)))
            for text in ("active 30/30", "2047.82 / 2048 MiB at 00:09:00",
                         "1425.0 file", "OOM kills observed 0", "1500 MiB",
                         "00:07:56.000000 error"):
                self.assertIn(text, report)
            self.assertIn("UNKNOWN profilecli" if failure else "alloy 81.76s",
                          report)

    def test_budget(self) -> None:
        """Keep failed reads and bound output even during many failures."""
        self.client.fleet(BEATS, NODE)
        self.client.failure = "vl"
        for index in range(10):
            label = f"eth{index}"
            self.client.add("node_network_receive_bytes_total", NODE, device=label)
            self.client.add("probe_success", {END - 90: 0},
                            instance=f"https://example{index}.invalid")
            self.client.add("ALERTS", BEATS, alertname=label, alertstate="pending")
        report = self.report(status=1)
        self.assertLessEqual(len(report.splitlines()), 60)
        self.assertIn("UNKNOWN vl", report)
        self.assertIn("more episodes", report)
        self.assertIn("links omitted", report)

    def test_keep_faults(self) -> None:
        """A missing stat and a routine load row yield to a failed check."""
        lines = (["", "memory peak  ?", "load1 peak 1.2"]
                 + ["evidence"] * 57 + ["pg_up=0", "nginx_up=0"])
        report = triage.fit(lines)
        self.assertLessEqual(len(report), 60)
        self.assertIn("pg_up=0", report)
        self.assertIn("nginx_up=0", report)
        self.assertNotIn("memory peak  ?", report)

    def test_sample_order(self) -> None:
        """Duplicate and non-finite samples must not invent a rate or a pair."""
        for first in ([[60, "1"], [120, "2"]], [[120, "2"], [60, "1"]]):
            row = {"metric": {"__name__": "counter"}, "values": [
                *first, [120, "61"], [120, "NaN"], [180, "+Inf"], [240, "70"],
            ]}
            payload = {"status": "success", "data": {
                "resultType": "matrix", "result": [row]}}
            values = Metrics(json.dumps(payload).encode()).get("counter")
            self.assertEqual(list(values.items()),
                             [(60, 1), (120, 61), (240, 70)])
            self.assertEqual(rates(values), {120: 1})

    def test_counter(self) -> None:
        values: Samples = {0.: 30, 60.: 10, 120.: 70, 240.: 700, 250.: 701}
        self.assertEqual(rates(values), {120.: 1})
        self.assertIsNone(delta({42.: 1}))
        self.assertEqual(delta({0.: 2, 60.: 0, 120.: 1}), 1)
        with self.assertRaises(ValueError):
            Metrics(b'{"status":"success","isPartial":true}')

    def test_inventory(self) -> None:
        self.assertEqual(set(HOSTS), set(DISK))
        self.assertEqual(set(HOSTS), set(INVENTORY) - {"probes"})
