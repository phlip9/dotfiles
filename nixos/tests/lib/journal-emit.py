"""Write test entries to the journal from inside a unit, then sync.

usage: journal-emit '<json list of entries>'

Each entry is a {field: value} dict sent via the native protocol (one
datagram, or a sealed memfd for large entries, as sd_journal_sendv does),
or {"stdout": line} printed to stdout (the unit's stream transport). A
value may be {"repeat": str, "count": int} to build large fields w/o huge
command lines.

Exits only after `journalctl --sync` returns, i.e. after journald has
processed every entry. journald reads the sender's cgroup from /proc when
it processes an entry, so a sender that exits first loses
`_SYSTEMD_CGROUP` (and its `service_name`).
"""

import fcntl
import json
import os
import socket
import struct
import subprocess
import sys
from typing import TypedDict


class Repeat(TypedDict):
    """A large value: `repeat` * `count`."""

    repeat: str
    count: int


JOURNAL_SOCKET = "/run/systemd/journal/socket"
# Larger entries go via memfd (AF_UNIX datagrams cap at ~wmem_max).
MAX_DATAGRAM = 128 * 1024
SEALS = (
    fcntl.F_SEAL_SHRINK
    | fcntl.F_SEAL_GROW
    | fcntl.F_SEAL_WRITE
    | fcntl.F_SEAL_SEAL
)


def value_bytes(value: str | Repeat) -> bytes:
    if isinstance(value, str):
        return value.encode()
    return (value["repeat"] * value["count"]).encode()


def encode(entry: dict[str, str | Repeat]) -> bytes:
    """Native protocol: `K=V\\n`, or `K\\n<le64 len>V\\n` if V has `\\n`."""
    out = bytearray()
    for key, raw in entry.items():
        name = key.encode()
        value = value_bytes(raw)
        if b"\n" in value:
            out += name + b"\n" + struct.pack("<Q", len(value)) + value + b"\n"
        else:
            out += name + b"=" + value + b"\n"
    return bytes(out)


def send(sock: socket.socket, payload: bytes) -> None:
    if len(payload) <= MAX_DATAGRAM:
        sock.sendto(payload, JOURNAL_SOCKET)
        return
    # journald only accepts a fully sealed memfd.
    fd = os.memfd_create("journal-emit", os.MFD_ALLOW_SEALING)
    try:
        written = 0
        while written < len(payload):
            written += os.write(fd, payload[written:])
        fcntl.fcntl(fd, fcntl.F_ADD_SEALS, SEALS)
        fds = [(socket.SOL_SOCKET, socket.SCM_RIGHTS, struct.pack("i", fd))]
        sock.sendmsg([], fds, 0, JOURNAL_SOCKET)
    finally:
        os.close(fd)


def main() -> None:
    entries: list[dict[str, str | Repeat]] = json.loads(sys.argv[1])
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
    # Room for > 64 KiB fields in one datagram.
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4 * 1024 * 1024)
    for entry in entries:
        line = entry.get("stdout")
        if isinstance(line, str):
            print(line, flush=True)
        else:
            send(sock, encode(entry))
    subprocess.run(["journalctl", "--sync"], check=True)


main()
