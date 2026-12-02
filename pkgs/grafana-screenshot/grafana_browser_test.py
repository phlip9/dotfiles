"""Unit tests for grafana-browser.py's resave route guard (`WriteGuard`):
which requests a resave may send. Run via `just grafana-test`."""

import importlib.util
import json
import os
import unittest
from dataclasses import dataclass
from pathlib import Path
from types import ModuleType
from typing import Any, cast


def load_browser() -> ModuleType:
    """Import grafana-browser.py (not an importable module name)."""
    path = Path(__file__).with_name("grafana-browser.py")
    spec = importlib.util.spec_from_file_location("grafana_browser", path)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


browser = load_browser()
BASE = "https://grafana.test"
DASHBOARDS = "/apis/dashboard.grafana.app/v2/namespaces/default/dashboards"


@dataclass
class FakeRequest:
    """The `playwright` Request fields `WriteGuard.reason` reads."""
    method: str
    url: str
    post_data: str | None = None


class WriteGuardTest(unittest.TestCase):
    def setUp(self) -> None:
        self.env = os.environ.get("GRAFANA_URL")
        os.environ["GRAFANA_URL"] = BASE
        self.guard = browser.WriteGuard("scratch-x")

    def tearDown(self) -> None:
        if self.env is None:
            os.environ.pop("GRAFANA_URL", None)
        else:
            os.environ["GRAFANA_URL"] = self.env

    def reason(self, method: str, path: str, body: Any = None) -> str | None:
        data = None if body is None else json.dumps(body)
        req = FakeRequest(method, BASE + path, data)
        return cast(str | None, self.guard.reason(req))

    def test_read_posts(self) -> None:
        lookups = "/api/datasources/uid/{}/resources/select/logsql/{}"
        self.assertIsNone(self.reason("POST", "/api/ds/query"))
        self.assertIsNone(self.reason(
            "POST", lookups.format("victorialogs", "field_values")))
        # Other datasources or endpoints: blocked.
        for uid, endpoint in (("victoriametrics", "field_values"),
                              ("other", "field_values"),
                              ("victorialogs", "query"),
                              ("victorialogs", "field_values/x")):
            self.assertEqual(
                self.reason("POST", lookups.format(uid, endpoint)),
                "not an allowed write")

    def test_writes(self) -> None:
        scratch = {"metadata": {"name": "scratch-x", "annotations": {
            "grafana.app/folder": "scratch"}}}
        self.assertIsNone(
            self.reason("PUT", f"{DASHBOARDS}/scratch-x", scratch))
        self.assertEqual(
            self.reason("PUT", f"{DASHBOARDS}/overview", scratch),
            "not an allowed write")
        self.assertEqual(
            self.reason("POST", "/api/datasources/uid/victorialogs"),
            "not an allowed write")


if __name__ == "__main__":
    unittest.main()
