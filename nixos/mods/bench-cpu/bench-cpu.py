"""Run one command on an isolated SMT core, leaving its sibling idle.

bench-cpu (phlip9, holds flock) -> sudo systemd-run -> bench.slice
  bench-run.service (phlip9) -> same script as a sleeping guard -> command

The guard watches the kernel partition and client lifetime without timers.
Exiting the guard stops the whole service, including any surviving children.
see: nixos/mods/bench-cpu/default.nix
"""

import argparse
import fcntl
import os
from pathlib import Path
import pwd
import select
import shutil
import signal
import socket
import subprocess
import sys
import time
from types import FrameType

if sys.platform == "linux":
    from os import pidfd_open, sched_getaffinity
else:
    sys.exit("bench-cpu requires Linux")

CPU, SIBLING = map(int, "@cpus@".split(","))
SYSTEMD_RUN = "@systemd-run@"  # noqa: E501
PAIR = {CPU, SIBLING}
SYS = Path("/sys/devices/system/cpu")
TOPOLOGY = {cpu: SYS / f"cpu{cpu}/topology/thread_siblings_list"
            for cpu in PAIR}
ROOT = Path("/sys/fs/cgroup")
SLICE = ROOT / "bench.slice"
UNIT = "bench-run.service"
EFFECTIVE = "cpuset.cpus.effective"


def cpus(path: Path) -> set[int]:
    """Decode a kernel list such as 0,2-6,8-11."""
    result = set[int]()
    value = path.read_text().strip()
    if not value:
        return result
    for span in value.split(","):
        first, _, last = span.partition("-")
        result.update(range(int(first), int(last or first) + 1))
    return result


def preflight() -> None:
    """Reject topology drift, stale reservations and conflicting pins."""
    if not PAIR <= cpus(SYS / "online") or cpus(TOPOLOGY[CPU]) != PAIR:
        sys.exit(f"bench-cpu: expected online SMT pair {CPU},{SIBLING}")
    if SLICE.exists() or not PAIR <= cpus(ROOT / EFFECTIVE):
        sys.exit("bench-cpu: slice or CPUs already in use")

    # cpuset changes can silently widen a thread's explicit affinity when
    # its entire mask goes away. Per-CPU kernel threads are unavoidable.
    for task in Path("/proc").glob("[0-9]*/task/[0-9]*"):
        try:
            if sched_getaffinity(int(task.name)) <= PAIR:
                if "Kthread:\t0\n" in (task / "status").read_text():
                    sys.exit(f"bench-cpu: conflicting pin in {task}")
        except (FileNotFoundError, ProcessLookupError):
            pass  # Thread exited during the scan.


def peers() -> dict[Path, set[int]]:
    """Without cpuset delegation all peers inherit the root mask."""
    masks = {}
    for peer in ROOT.glob("*.slice"):
        if peer == SLICE:
            continue
        try:
            masks[peer] = cpus(peer / EFFECTIVE)
        except FileNotFoundError:
            if peer.exists():
                masks[peer] = cpus(ROOT / EFFECTIVE)
    return masks


def guard(client: str, command: list[str]) -> int:
    """Inside the service. Refuse an invalid or partially applied slice."""
    # systemd treats death by SIGTERM as success. An operator stopping
    # bench-run.service must never produce a successful partial sample.
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))

    partition = SLICE / "cpuset.cpus.partition"
    with (
        socket.socket(socket.AF_UNIX) as link,
        partition.open() as state,
        TOPOLOGY[CPU].open() as primary,
        TOPOLOGY[SIBLING].open() as sibling,
    ):
        link.settimeout(5)
        link.connect("\0" + client)
        # Offlining a CPU can migrate the command to its sibling while
        # the partition stays isolated. The kernel removes that CPU's
        # topology files. Read each once to arm POLLPRI before validation.
        events = select.poll()
        for topology in (primary, sibling):
            topology.read()
            events.register(topology, select.POLLPRI)
        events.register(state, select.POLLPRI)
        events.register(link, select.POLLIN)
        if (state.read().strip() != "isolated"
                or cpus(SLICE / EFFECTIVE) != PAIR
                or cpus(SLICE / UNIT / EFFECTIVE) != {CPU}
                or sched_getaffinity(0) != {CPU}
                or any(mask & PAIR for mask in peers().values())
                or events.poll(0)):
            sys.exit("bench-cpu: isolation check failed")

        # Keep the original open file. POLLPRI catches even a transient
        # invalidation between the first read and command exit.
        child = subprocess.Popen(command)
        pidfd = pidfd_open(child.pid)
        events.register(pidfd, select.POLLIN)
        ready = dict(events.poll())
        os.close(pidfd)
        if state.fileno() in ready:
            sys.exit("bench-cpu: partition changed, discard run")
        if link.fileno() in ready:
            sys.exit("bench-cpu: client disconnected")
        if primary.fileno() in ready or sibling.fileno() in ready:
            sys.exit("bench-cpu: CPU topology changed, discard run")
        status = child.wait()
        return status if status >= 0 else 128 - status


def thermal() -> dict[Path, int]:
    """Package counters duplicate the same events across both siblings."""
    sample = {}
    for cpu in (CPU, SIBLING):
        base = SYS / f"cpu{cpu}/thermal_throttle"
        for scope in (["core", "package"] if cpu == CPU else ["core"]):
            for metric in ("count", "total_time_ms"):
                path = base / f"{scope}_throttle_{metric}"
                try:
                    sample[path] = int(path.read_text())
                except OSError:
                    pass  # VMs and some CPUs lack throttle counters.
    return sample


def report(before: dict[Path, int]) -> None:
    """Flag suspect samples on stderr without swallowing command status."""
    after = thermal()
    unknown = len(before) != 6 or before.keys() != after.keys()
    for path in before.keys() & after.keys():
        if after[path] < before[path]:
            unknown = True
        elif after[path] > before[path]:
            print(f"bench-cpu: throttled! {path} {before[path]} -> "
                  f"{after[path]}", file=sys.stderr)
    if unknown:
        print("bench-cpu: thermal throttling unknown", file=sys.stderr)


def reserve(command: list[str], address: str) -> int:
    """Hold the lock through asynchronous StopWhenUnneeded teardown."""
    preflight()
    original = peers()
    isolated = ROOT / "cpuset.cpus.isolated"
    previous = isolated.read_text()
    affinity = sched_getaffinity(0)
    before = thermal()
    path = os.environ.get("PATH")
    environment = [f"--setenv=PATH={path}"] if path is not None else []
    # Keep sudo alive on Ctrl-C until systemd has reaped the service.
    status = subprocess.run([
        "/run/wrappers/bin/sudo", "-n", SYSTEMD_RUN,
        "--quiet", "--wait", "--collect", "--pipe", "--same-dir",
        "--service-type=exec", "--expand-environment=no", "--uid=phlip9",
        "--slice=bench.slice", f"--unit={UNIT}",
        *environment,
        "-p", "RuntimeMaxSec=1h", "-p", "TimeoutStopSec=5s",
        "-p", f"AllowedCPUs={CPU}", "-p", f"CPUAffinity={CPU}",
        "--", str(Path(__file__).resolve()), "--guard", address, *command,
    ], start_new_session=True).returncode
    report(before)

    deadline = time.monotonic() + 5
    while True:
        current = peers()
        changed = {path.name: mask for path, mask in current.items()
                   if path in original and original[path] != mask}
        now = isolated.read_text()
        allowed = sched_getaffinity(0)
        if (not SLICE.exists() and now == previous and not changed
                and allowed == affinity):
            return status
        if time.monotonic() >= deadline:
            sys.exit(f"bench-cpu: cleanup failed, slice={SLICE.exists()} "
                     f"isolated={now.strip()} changed={changed} task={allowed}")
        time.sleep(0.01)


def main() -> int:
    """Resolve the command before crossing sudo's environment boundary."""
    parser = argparse.ArgumentParser(
        usage="bench-cpu [--wait SECONDS] -- COMMAND [ARG ...]",
        description="Reserve one SMT core for a single-thread benchmark.",
    )
    parser.add_argument("--wait", type=int, default=3600,
                        help="lock timeout in seconds (default 3600, 0 to try)")
    parser.add_argument("command", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    command: list[str] = args.command
    if command[:1] == ["--"]:
        command = command[1:]
    if not command or not 0 <= args.wait <= 2**31 - 1:
        parser.error("expected a command and nonnegative lock timeout")
    binary = shutil.which(command[0])
    if not binary:
        parser.error(f"executable not found: {command[0]}")
    command[0] = os.path.join(os.getcwd(), binary)
    if os.getuid() != pwd.getpwnam("phlip9").pw_uid:
        parser.error("run as phlip9")

    # Python opens the lock close-on-exec. Keep the inode for queued users.
    lock = Path(f"/run/user/{os.getuid()}/bench-cpu.lock")
    with lock.open("a") as handle, socket.socket(socket.AF_UNIX) as client:
        def busy(*_: object) -> None:
            print("bench-cpu: busy", file=sys.stderr)
            sys.exit(os.EX_TEMPFAIL)

        signal.signal(signal.SIGALRM, busy)
        signal.alarm(args.wait)
        try:
            flags = 0 if args.wait else fcntl.LOCK_NB
            fcntl.flock(handle, fcntl.LOCK_EX | flags)
        except BlockingIOError:
            busy()
        finally:
            signal.alarm(0)

        # Leave the guard queued on a Linux abstract socket. Closing this
        # listener (including on SIGKILL) cancels only this invocation.
        client.bind("")
        client.listen(1)
        address = client.getsockname()[1:].decode()
        interrupted = 0

        def cancel(signum: int, _frame: FrameType | None) -> None:
            nonlocal interrupted
            interrupted = signum
            client.close()

        for sig in (signal.SIGINT, signal.SIGHUP, signal.SIGTERM):
            signal.signal(sig, cancel)
        status = reserve(command, address)

    # Bash uses death by SIGINT to abort an enclosing benchmark loop.
    # Re-deliver only after systemd teardown and lock release.
    if interrupted:
        signal.signal(interrupted, signal.SIG_DFL)
        signal.raise_signal(interrupted)
    return status


if __name__ == "__main__":
    try:
        if len(sys.argv) >= 4 and sys.argv[1] == "--guard":
            sys.exit(guard(sys.argv[2], sys.argv[3:]))
        signal.signal(signal.SIGINT, signal.SIG_DFL)
        sys.exit(main())
    except OSError as error:
        sys.exit(f"bench-cpu: {error}")
