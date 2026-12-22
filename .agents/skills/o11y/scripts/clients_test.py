"""Exercise native reads with in-memory upstream sockets.

The profilecli stand-in speaks to the per-command loopback listener. No
installed binaries, service credentials or live telemetry needed.
"""

import http.client as http
import io
import os
import signal
import socket
import subprocess
import unittest
from unittest.mock import Mock, patch
from urllib.parse import parse_qsl, urlsplit

from clients import Client, ClientError

ROWS = b'{"a":"1.0000000000000000001"}\n' * 2
OK = b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n"
REDIRECT = b"HTTP/1.1 307 Redirect\r\nLocation: /wrong\r\n\r\n"
TOKEN = b"stand-in-secret"


class Reads(unittest.TestCase):
    """Record the exact HTTP request and serve a canned response."""

    def setUp(self) -> None:
        self.reply = OK + ROWS
        self.wire = io.BytesIO()
        self.targets: list[tuple[str, int]] = []
        token = self.enterContext(patch("clients.Path.read_bytes"))
        token.return_value = TOKEN + b"\n"
        self.token = token
        # Leave plain localhost sockets intact for the profilecli stand-in.
        self.enterContext(patch.object(http.HTTPSConnection, "connect",
                                      autospec=True, side_effect=self.connect))

    def connect(self, conn: http.HTTPConnection) -> None:
        self.targets.append((conn.host, conn.port))
        sock = Mock(spec=socket.socket)
        sock.makefile.return_value = io.BytesIO(self.reply)
        sock.sendall.side_effect = self.wire.write
        conn.sock = sock

    def test_local(self) -> None:
        # Querying phlipdesk from sauna must stay on loopback.
        with patch("socket.gethostname", return_value="sauna"), patch.object(
            http.HTTPConnection, "connect", autospec=True,
            side_effect=self.connect
        ):
            client = Client()
            query = 'up{instance="phlipdesk"}'
            client.read("vm", "query", [("query", query)], 1)
            bounds = [("start", "-1h"), ("end", "now")]
            client.read("vl", "field_names", bounds, 1)
        expected = [("127.0.0.1", 8428), ("127.0.0.1", 9429)]
        self.assertEqual(self.targets, expected)
        self.token.assert_not_called()
        self.assertNotIn(b"Authorization", self.wire.getvalue())

    def test_direct_stream(self) -> None:
        # Keep duplicate rows and form keys, literal plus and escaped newline.
        query = '{host_name="sauna"} "a+b#&"\n | stats count() n'
        params = [("start", "-5m"), ("end", "now"), ("field", "a"),
                  ("field", "b"), ("query", query)]
        output = io.BytesIO()
        with patch("socket.gethostname", return_value="phlipdesk"), patch(
            "sys.stdout", buffer=output
        ):
            fields = [f"{key}={value}" for key, value in params]
            Client().run(["vl", "hits", *fields])
        self.assertEqual(output.getvalue(), ROWS)
        self.assertEqual(self.targets, [("grafana.phlip9.com", 443)])
        method, url, _ = self.wire.getvalue().decode().split(" ", 2)
        self.assertEqual(method, "GET")
        self.assertEqual(urlsplit(url).path,
                         "/api/datasources/proxy/uid/victorialogs"
                         "/select/logsql/hits")
        self.assertEqual(parse_qsl(urlsplit(url).query), params)

    def test_metric_labels(self) -> None:
        params = [("match[]", "up"), ("match[]", "node_cpu_seconds_total")]
        data = Client(True).read("vm", "label/__name__/values", params, 1)
        self.assertEqual(data, ROWS)
        request = self.wire.getvalue()
        self.assertIn(b"/victoriametrics/api/v1/label/__name__/values?",
                      request)
        self.assertEqual(request.count(b"match%5B%5D="), 2)
        self.assertIn(b"Authorization: Bearer " + TOKEN + b"\r\n", request)

    def test_reject_before_connect(self) -> None:
        for args in (
            ["vm", "admin/tsdb/delete_series"], ["vm", "query#x"],
            ["vm", "label/../values"], ["vm", "label/a%2Fb/values"],
            ["vm", "https://other.invalid/query"], ["vm", "query", "x"],
            ["vl", "tail", "start=-1m", "end=now"],
            ["vl", "query", "end=now"], ["vl", "query", "start=-1h"],
            ["vl", "query", "start= ", "end=now"],
            ["vl", "hits", "start=-1m", "end=now", "end="],
        ):
            with self.subTest(args=args), self.assertRaises(ClientError):
                Client(True).run(args)
        self.assertFalse(self.targets)
        self.token.assert_not_called()

    def test_redirect(self) -> None:
        self.reply = REDIRECT
        with self.assertRaisesRegex(ClientError, "redirect refused"):
            Client(True).read("vm", "labels", [], 1)
        self.assertEqual(len(self.targets), 1)

    def test_failed_query(self) -> None:
        self.reply = (b"HTTP/1.1 422 Bad query\r\n\r\nsyntax error " + TOKEN
                      + b"\nAuthorization: Bearer sensitive")
        with self.assertRaisesRegex(ClientError, "syntax error") as ctx:
            Client(True).read("vm", "query", [], 1)
        self.assertNotIn(TOKEN.decode(), str(ctx.exception))
        self.assertNotIn("sensitive", str(ctx.exception))

    def test_invalid_token(self) -> None:
        self.token.return_value = b"bad\r\ntoken"
        with self.assertRaisesRegex(ClientError, "invalid Grafana"):
            Client(True).read("vm", "labels", [], 1)
        self.assertFalse(self.targets)

    # --- profilecli --- #

    def test_profile_flags(self) -> None:
        for args in (
            ["upload"], ["admin", "blocks"], ["query", "unsupported"],
            ["query", "top", "--url=https://example.com"],
            ["query", "series", "--token", "value"],
            ["query", "top", "@args"], ["query", "profile", "-f"],
            ["query", "profile", "--tenant-id=1"],
            ["query", "series", "--api-type", "ingester"],
        ):
            with (self.subTest(args=args), patch("subprocess.run") as child,
                  self.assertRaises(ClientError)):
                Client(True).profile(args, 1)
            child.assert_not_called()

    def invoke_profile(self) -> bytes:
        """Check child isolation and make one mock Connect call over TCP."""
        args = ["query", "top", "--label-names", "exe", "--label-names=pid"]

        def child(command: list[str], env: dict[str, str],
                  **kwargs: object) -> subprocess.CompletedProcess[bytes]:
            self.assertEqual(command, ["profilecli", *args])
            self.assertNotIn(TOKEN.decode(), str(env))
            self.assertNotIn("PROFILECLI_PASSWORD", env)
            url = urlsplit(env["PROFILECLI_URL"])
            self.assertEqual(url.hostname, "127.0.0.1")
            headers = {"Authorization": "Bearer " + env["PROFILECLI_TOKEN"]}
            call = "/querier.v1.QuerierService/SelectSeries"
            cases = [("/other", headers), (call, {}), (call, headers)]
            for path, auth in cases:
                conn = http.HTTPConnection(url.netloc, timeout=2)
                conn.request("POST", path, b"\0request\xff", auth)
                response = conn.getresponse()
                data = response.read()
                conn.close()
                if path != call or not auth:
                    self.assertEqual(response.status, 403)
            return subprocess.CompletedProcess(command, 0, stdout=data)

        with patch.dict(os.environ, PROFILECLI_PASSWORD="ignore"), patch(
            "subprocess.run", side_effect=child
        ):
            return Client(True).profile(args, 2)

    def test_profile(self) -> None:
        self.assertEqual(self.invoke_profile(), ROWS)
        self.assertEqual(self.targets, [("grafana.phlip9.com", 443)])
        request = self.wire.getvalue()
        self.assertTrue(request.startswith(
            b"POST /api/datasources/proxy/uid/pyroscope"
            b"/querier.v1.QuerierService/SelectSeries HTTP/1.1\r\n"
        ))
        self.assertIn(b"Authorization: Bearer " + TOKEN + b"\r\n", request)
        self.assertTrue(request.endswith(b"\r\n\r\n\0request\xff"))

    def test_profile_redirect(self) -> None:
        self.reply = REDIRECT
        with self.assertRaisesRegex(ClientError, "redirect refused"):
            self.invoke_profile()
        self.assertEqual(len(self.targets), 1)

    def test_profile_truncation(self) -> None:
        self.reply = b"HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\nshort"
        with self.assertRaisesRegex(ClientError, "IncompleteRead"):
            self.invoke_profile()

    def test_profile_sigpipe(self) -> None:
        # A shorter reader (head) exits successfully. A captured query must
        # produce all rows or fail.
        with patch("subprocess.run") as child:
            child.return_value = subprocess.CompletedProcess(
                ["profilecli"], -signal.SIGPIPE
            )
            client = Client()
            self.assertEqual(client.run(["profilecli", "query", "top"]), 0)
            with self.assertRaises(ClientError):
                client.profile(["query", "top"], 2)

    def test_profile_error(self) -> None:
        with patch("subprocess.run") as child:
            child.return_value = subprocess.CompletedProcess(
                ["profilecli"], 1,
                stderr=b"level=info header\nerror: bad selector " + b"a" * 999,
            )
            with self.assertRaisesRegex(ClientError, "bad selector") as ctx:
                Client().run(["profilecli", "query", "top"])
        self.assertNotIn("header", str(ctx.exception))
        self.assertLess(len(str(ctx.exception)), 300)
