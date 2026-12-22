"""Native reads for just o11y and triage. No redirects or ambient proxies.

sauna -> VM / VL read listener / Pyroscope
other -> Grafana datasource proxy -> same destinations

The Editor token and two of the listeners permit writes. Keep the allowed
HTTP paths and Pyroscope RPCs here, independent of user-supplied queries.
see: nixos/mods/o11y/server/{grafana,logs}.nix
"""

import http.client as http
import re
import socket
import sys
from collections.abc import Iterator
from contextlib import closing, contextmanager
from pathlib import Path
from urllib.parse import urlencode

Params = list[tuple[str, str]]
TOKEN = "~/.config/grafana/mcp-sa-token"
GRAFANA = "grafana.phlip9.com"
TIMEOUT = 30

# Local port, datasource UID.
TARGETS = {
    "vm": (8428, "victoriametrics"),
    "vl": (9429, "victorialogs"),
    "pyroscope": (4040, "pyroscope"),
}
VM = {
    "query", "query_range", "series", "series/count", "metadata", "labels",
    "status/tsdb",
}
VL = {
    "facets", "field_names", "field_values", "hits", "query", "stats_query",
    "stats_query_range", "stream_field_names", "stream_field_values", "streams",
}


class ClientError(Exception):
    """A rejected query, failed read or unavailable client."""


def _path(backend: str, endpoint: str, params: Params) -> str:
    """Keep the request target separate from arbitrary, repeated form fields."""
    if backend == "vm" and (
        endpoint in VM
        or re.fullmatch(r"label/[A-Za-z_][A-Za-z0-9_]*/values", endpoint)
    ):
        prefix = "/api/v1/"
    elif backend == "vl" and endpoint in VL:
        for bound in ("start", "end"):
            values = [value for key, value in params if key == bound]
            if len(values) != 1 or not values[0].strip():
                raise ClientError("vl requires one start=... and one end=...")
        prefix = "/select/logsql/"
    else:
        raise ClientError("expected a read endpoint (see vm -h or vl -h)")
    return prefix + endpoint + ("?" + urlencode(params) if params else "")


def _token() -> str:
    """Read only for Grafana, including after a token rotation."""
    try:
        token = Path(TOKEN).expanduser().read_bytes().strip()
    except OSError:
        msg = f"cannot read {TOKEN}, see doc/o11y/RUNBOOKS.md"
        raise ClientError(msg) from None
    if not token or not all(32 < char < 127 for char in token):
        raise ClientError(f"invalid Grafana token file {TOKEN}")
    return token.decode("ascii")


def _detail(data: bytes, token: str) -> str:
    """Keep syntax errors short. Never dump a server response or headers."""
    line = data.decode("utf8", "replace").strip().partition("\n")[0]
    if token:
        line = line.replace(token, "[redacted]")
    if re.search(r"authorization:|cookie:|bearer ", line, re.IGNORECASE):
        return ""
    return " " + ascii(line)[:240] if line else ""


class Client:
    """Choose the transport from the caller's host, never from a selector."""

    via_proxy: bool

    def __init__(self, via_proxy: bool | None = None) -> None:
        self.via_proxy = (
            socket.gethostname() != "sauna" if via_proxy is None else via_proxy
        )

    @contextmanager
    def _request(
        self, backend: str, endpoint: str, query: Params | bytes,
        timeout: float, encoding: str | None = None,
    ) -> Iterator[http.HTTPResponse]:
        """One fixed-origin request. http.client never follows redirects."""
        if timeout <= 0:
            raise ClientError(f"{backend} timed out")
        headers: dict[str, str] = {}
        # Connect uses unary POSTs. Everything else is a GET with form fields.
        if isinstance(query, bytes):
            if backend != "pyroscope" or endpoint not in RPCS:
                raise ClientError("expected a Pyroscope query RPC")
            path, body = endpoint, query
            headers["Content-Type"] = "application/proto"
            headers["Connect-Protocol-Version"] = "1"
            if encoding:
                headers["Content-Encoding"] = encoding
        else:
            path, body = _path(backend, endpoint, query), None

        port, uid = TARGETS[backend]
        token = _token() if self.via_proxy else ""
        if self.via_proxy:
            headers["Authorization"] = "Bearer " + token
            path = f"/api/datasources/proxy/uid/{uid}" + path
            conn = http.HTTPSConnection(GRAFANA, timeout=timeout)
        else:
            conn = http.HTTPConnection("127.0.0.1", port, timeout=timeout)
        try:
            with closing(conn):
                conn.request("GET" if body is None else "POST", path,
                             body, headers)
                with conn.getresponse() as response:
                    if response.status != 200:
                        reason = f"{backend} HTTP {response.status}"
                        if 300 <= response.status < 400:
                            reason += " (redirect refused)"
                        elif response.status in (400, 422):
                            reason += _detail(response.read(1024), token)
                        raise ClientError(reason)
                    if response.headers.get_content_type() == "text/html":
                        raise ClientError(f"{backend} sent HTML, check auth")
                    yield response
        except (OSError, http.HTTPException) as exc:
            detail = _detail(str(exc).encode(), token)
            raise ClientError(f"{backend} read failed{detail}") from None

    def read(self, backend: str, endpoint: str, params: Params,
             timeout: float) -> bytes:
        """Buffer one bounded result for triage."""
        with self._request(backend, endpoint, params, timeout) as response:
            return response.read()

    def profile(self, args: list[str], timeout: float) -> bytes:
        """Capture a native profilecli query for triage."""
        return _profilecli(self, args, timeout, capture=True)

    def run(self, args: list[str]) -> int:
        """Stream native results, preserving order, precision and format."""
        if not args or args[0] not in ("vm", "vl", "profilecli"):
            raise ClientError("expected vm, vl or profilecli")
        backend, *rest = args
        if backend == "profilecli":
            _profilecli(self, rest, TIMEOUT, capture=False)
        elif not rest or rest[0] in ("--help", "-h"):
            print(f"just o11y {backend} ENDPOINT key=value ...")
            if backend == "vm":
                print(*sorted(VM), "label/NAME/values")
            else:
                print(*sorted(VL))
                print("Pass both start=... and end=... on every read.")
        else:
            import shutil

            endpoint, *fields = rest
            params: Params = []
            for field in fields:
                key, sep, value = field.partition("=")
                if not key or not sep:
                    raise ClientError("expected key=value after endpoint")
                params.append((key, value))
            with self._request(backend, endpoint, params, TIMEOUT) as response:
                try:
                    shutil.copyfileobj(response, sys.stdout.buffer)
                except BrokenPipeError:
                    return 0
                if response.length:
                    raise ClientError(f"{backend} truncated response")
        return 0


# --- Pyroscope --- #

# Pin query verbs and options. No connection overrides, @file expansion,
# diagnostic collection, non-querier APIs or file overwrites.
COMMANDS = {
    "top", "series", "profile", "merge", "go-pgo", "label-values-cardinality",
    "anomalies", "exemplars",
}
FLAGS = {
    "-h", "--help", "--help-long", "--help-man", "--version", "-v", "--verbose",
    "--from", "--to", "--query", "--profile-type", "--label-names", "--top-n",
    "--output", "--stacktrace-selector", "--span-selector", "--max-nodes",
    "--profile-id", "--trace-id", "--function-names-only", "--async",
    "--anomaly-type", "--max-label-columns", "--keep-locations",
    "--aggregate-callees", "--no-aggregate-callees",
}
RPCS = {
    "/querier.v1.QuerierService/" + rpc
    for rpc in (
        "Series", "SelectSeries", "SelectMergeStacktraces", "SelectHeatmap",
        "SelectMergeProfile", "SelectMergeSpanProfile", "LabelNames",
        "LabelValues", "QueryAnomalies",
    )
}


def _query_args(args: list[str]) -> list[str]:
    """Let profilecli parse native flags after checking the read boundary."""
    if not args or args in (["-h"], ["--help"], ["query"]):
        return ["query", "--help"]
    if args == ["--version"]:
        return args
    if args[0] != "query" or (
        args[1] not in COMMANDS and args[1] not in ("-h", "--help")
    ):
        raise ClientError("only profilecli query is supported (see --help)")
    for arg in args[1:]:
        if arg.startswith("@") or (
            arg.startswith("-") and arg.partition("=")[0] not in FLAGS
        ):
            raise ClientError(
                "unsupported profilecli option (no connection overrides, "
                "@files, diagnostics or --force)"
            )
    return args


@contextmanager
def _relay(client: Client, timeout: float) -> Iterator[dict[str, str]]:
    """Constrain profilecli to read RPCs on the same transport as VM/VL.

    profilecli's RoundTripper adds auth on every redirect, even across hosts.
    Give the subprocess only a per-run loopback token. Send the actual token
    to Grafana from Python and never pass a redirect back to the Go client.
    see: pyroscope 2.4.4 cmd/profilecli/client.go
    """
    # Keep the HTTP server and child process imports off the default triage path.
    import os
    import secrets
    import threading
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

    token = secrets.token_urlsafe()
    errors: list[ClientError] = []

    class Relay(BaseHTTPRequestHandler):
        timeout = 5

        def log_message(self, format: str, *args: object) -> None:
            """Keep the loopback access log out of CLI output."""

        def do_POST(self) -> None:
            """Forward only unary Connect messages from this child."""
            if (self.path not in RPCS
                    or self.headers.get("Authorization") != "Bearer " + token):
                self.send_error(403)
                return
            length = self.headers.get("Content-Length", "")
            if not length.isdecimal():
                self.send_error(411)
                return
            body = self.rfile.read(int(length))
            if len(body) != int(length):
                self.send_error(400)
                return
            encoding = self.headers.get("Content-Encoding")
            try:
                with client._request("pyroscope", self.path, body,
                                     timeout, encoding) as response:
                    data = response.read()
                    self.send_response(200)
                    self.send_header("Content-Length", str(len(data)))
                    for name in ("Content-Type", "Content-Encoding"):
                        if name in response.headers:
                            self.send_header(name, response.headers[name])
                    self.end_headers()
                    self.wfile.write(data)
            except ClientError as exc:
                errors.append(exc)
                self.send_error(502)

    with ThreadingHTTPServer(("127.0.0.1", 0), Relay) as server:
        worker = threading.Thread(target=server.serve_forever, args=(0.01,))
        worker.start()
        try:
            yield {
                "PATH": os.environ.get("PATH", ""),
                "PROFILECLI_URL": f"http://127.0.0.1:{server.server_port}",
                "PROFILECLI_TOKEN": token,
            }
        finally:
            server.shutdown()
            worker.join()
        if errors:
            raise errors[0]


def _profilecli(client: Client, args: list[str], timeout: float,
                *, capture: bool) -> bytes:
    """Bound the whole profile query and keep stderr separate from JSON."""
    import signal
    import subprocess

    command = ["profilecli", *_query_args(args)]
    try:
        with _relay(client, timeout) as env:
            result = subprocess.run(
                command, env=env, timeout=timeout, umask=0o077, check=False,
                stdout=subprocess.PIPE if capture else None,
                stderr=subprocess.PIPE,
            )
    except subprocess.TimeoutExpired:
        raise ClientError("profilecli timed out") from None
    except FileNotFoundError:
        msg = "profilecli missing, see doc/o11y/RUNBOOKS.md"
        raise ClientError(msg) from None
    except OSError as exc:
        raise ClientError(f"cannot run profilecli ({exc})") from None
    # A downstream reader (head, jq first) finished before the Go writer.
    if not capture and result.returncode == -signal.SIGPIPE:
        return b""
    if result.returncode:
        detail = f"profilecli exited {result.returncode}"
        if result.stderr:
            detail += _detail(result.stderr.splitlines()[-1],
                              env["PROFILECLI_TOKEN"])
        raise ClientError(detail)
    if not capture and ("-v" in args or "--verbose" in args):
        sys.stderr.buffer.write(result.stderr)
    return result.stdout or b""
