"""Resolve copied links and flags offline, preserving the original window."""

import io
import unittest
from contextlib import redirect_stderr
from unittest.mock import Mock, patch

from metrics import raw_query
from window import Window, duration, parse, utc

URL = "https://grafana.phlip9.com/d/overview/overview?"
END = 1797725400


class WindowTest(unittest.TestCase):
    @patch("window.time.time", return_value=END)
    def test_now_once(self, clock: Mock) -> None:
        default = parse([])
        self.assertEqual(default, (Window(END - 1800, END), False, []))
        clock.assert_called_once()
        clock.reset_mock()
        self.assertEqual(default, parse(["--to", "now"]))
        clock.assert_called_once()
        clock.reset_mock()
        win, verbose, warnings = parse([
            URL + "from=now-2h&to=now&var-instance=phlipdesk&var-process=foo",
            "-v", "-u", "alloy"])
        clock.assert_called_once()
        self.assertEqual(win, Window(END - 7200, END, "phlipdesk", "alloy.service"))
        self.assertTrue(verbose)
        self.assertIn("var-process", warnings[0])
        self.assertIn("move", warnings[1])

    def test_bounds(self) -> None:
        win, _, warnings = parse([
            URL + "from=1797723600000&to=2026-12-20T01:10:00%2B01:00"])
        self.assertEqual(win, parse(["--to", str(END * 1000)])[0])
        self.assertEqual(warnings, [])
        self.assertEqual(utc(win.start), "2026-12-19T23:40:00Z")
        self.assertEqual(duration(win.span), "30m")

    def test_milliseconds(self) -> None:
        """T477. Preserve sub-second bounds and the VL end exclusion."""
        win, _, _ = parse(["--from", "2026-12-21T19:28:54.942Z",
                           "--to", "2026-12-21T19:40:36.055Z"])
        fields = dict(raw_query(win))
        self.assertEqual(fields["time"], "2026-12-21T19:40:36.054Z")
        self.assertTrue(fields["query"].endswith("[701113ms]"))
        self.assertEqual(win.clock(win.start), "19:28:54.942")

    def test_ambiguous(self) -> None:
        for args in (
            ["https://grafana.phlip9.com/goto/short"],
            ["https://other.invalid/d/overview"],
            [URL + "from=now-1h&from=now-7d"],
            [URL + "time=1797725400000"],
            [URL + "var-instance=sauna&var-instance=phlipdesk"],
            [URL + "var-instance=sauna", "--host", "phlipdesk"],
            [URL + "var-instance=.*"], ["--to", "2026-12-21T18:00"],
            ["--from", "2026-12-21T18:00:00.1234Z"], ["--to", "1797725400"],
            ["--from", "now", "--to", "now-1h"],
            ["-u", 'foo"}'], ["-u", "workload.slice"], ["-u", ""],
        ):
            with self.subTest(args=args), redirect_stderr(io.StringIO()):
                with self.assertRaises(SystemExit) as exc:
                    parse(args)
                self.assertEqual(exc.exception.code, 2)
