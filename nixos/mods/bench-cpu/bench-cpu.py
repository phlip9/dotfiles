"""Run one command on an isolated SMT core, leaving its sibling idle.

bench-cpu (phlip9, holds flock) -> sudo systemd-run -> bench.slice
  bench-run.service (phlip9) -> same script as a sleeping guard -> command

When frequency pinning is enabled, ExecStartPre=+ / ExecStopPost=+ hooks
disable intel_pstate turbo package-wide and pin the benchmark CPU to
base_frequency, restoring saved values on exit or cancellation.

The guard watches the kernel partition and client lifetime without timers.
Exiting the guard stops the whole service, including any surviving children.
see: nixos/mods/bench-cpu/default.nix
"""

import argparse
import fcntl
import json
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
from typing import TypedDict

if sys.platform == "linux":
    from os import pidfd_open, sched_getaffinity
else:
    sys.exit("bench-cpu requires Linux")

CPU, SIBLING = map(int, "@cpus@".split(","))
SYSTEMD_RUN = "@systemd-run@"  # noqa: E501
PIN_FREQ = "@pin-freq@" == "true"
CPUFREQ_ROOT = Path("@cpufreq-root@")
PAIR = {CPU, SIBLING}
SYS = Path("/sys/devices/system/cpu")
TOPOLOGY = {cpu: SYS / f"cpu{cpu}/topology/thread_siblings_list"
            for cpu in PAIR}
NO_TURBO = CPUFREQ_ROOT / "intel_pstate/no_turbo"
PSTATE_STATUS = CPUFREQ_ROOT / "intel_pstate/status"
CPUFREQ = CPUFREQ_ROOT / f"cpu{CPU}/cpufreq"
BASE_FREQ = CPUFREQ / "base_frequency"
MIN_FREQ = CPUFREQ / "scaling_min_freq"
MAX_FREQ = CPUFREQ / "scaling_max_freq"
FREQ_STATE = Path("/run/bench-cpu-freq.json")
UNPIN_CMD = "sudo $(command -v bench-cpu) --internal-unpin-freq"
ROOT = Path("/sys/fs/cgroup")
SLICE = ROOT / "bench.slice"
UNIT = "bench-run.service"
EFFECTIVE = "cpuset.cpus.effective"


class FreqState(TypedDict):
    """Pre-run intel_pstate turbo and benchmark-CPU floor."""

    no_turbo: str
    min_freq: int


def freq_snapshot() -> FreqState:
    """Read package turbo and benchmark-CPU scaling floor."""
    return {
        "no_turbo": NO_TURBO.read_text().strip(),
        "min_freq": int(MIN_FREQ.read_text()),
    }


def is_freq_pinned() -> bool:
    """Verify turbo is off and CPU floor/ceiling both equal base_frequency."""
    base = int(BASE_FREQ.read_text())
    return (
        NO_TURBO.read_text().strip() == "1"
        and int(MIN_FREQ.read_text()) == base
        and int(MAX_FREQ.read_text()) == base
    )


def pin_freq() -> int:
    """ExecStartPre=+ hook. Save prior state, then pin to base_frequency."""
    if os.geteuid() != 0:
        sys.exit("bench-cpu: --internal-pin-freq requires root")
    state = freq_snapshot()
    base = int(BASE_FREQ.read_text())
    fd = os.open(FREQ_STATE, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o644)
    with os.fdopen(fd, "w") as handle:
        json.dump(state, handle)
    # Package no_turbo clamps scaling_max_freq to base_frequency; raising
    # CPU's scaling_min_freq pins the shared clock to base while busy.
    NO_TURBO.write_text("1\n")
    MIN_FREQ.write_text(f"{base}\n")
    return 0


def unpin_freq() -> int:
    """ExecStopPost=+ hook. Restore prior cpufreq state and remove marker."""
    if os.geteuid() != 0:
        sys.exit("bench-cpu: --internal-unpin-freq requires root")
    try:
        raw = FREQ_STATE.read_text()
    except FileNotFoundError:
        return 0
    try:
        state: FreqState = json.loads(raw)
        min_freq = int(state["min_freq"])
        no_turbo = str(state["no_turbo"])
    except (KeyError, TypeError, ValueError) as error:
        sys.exit(f"bench-cpu: corrupt {FREQ_STATE}: {error}")

    errors: list[str] = []
    try:
        MIN_FREQ.write_text(f"{min_freq}\n")
    except OSError as error:
        errors.append(f"min_freq: {error}")
    try:
        NO_TURBO.write_text(f"{no_turbo}\n")
    except OSError as error:
        errors.append(f"no_turbo: {error}")
    if errors:
        print(
            "bench-cpu: freq restore failed ("
            + "; ".join(errors)
            + f"); retry: {UNPIN_CMD}",
            file=sys.stderr,
        )
        return 1
    FREQ_STATE.unlink()
    return 0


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


def preflight(pin: bool) -> tuple[FreqState, int] | None:
    """Reject topology drift, stale reservations and conflicting pins."""
    if not PAIR <= cpus(SYS / "online") or cpus(TOPOLOGY[CPU]) != PAIR:
        sys.exit(f"bench-cpu: expected online SMT pair {CPU},{SIBLING}")
    if SLICE.exists() or not PAIR <= cpus(ROOT / EFFECTIVE):
        sys.exit("bench-cpu: slice or CPUs already in use")
    if FREQ_STATE.exists():
        sys.exit(
            f"bench-cpu: stale frequency state {FREQ_STATE}; "
            f"recover with: {UNPIN_CMD}"
        )
    freq_info: tuple[FreqState, int] | None = None
    if pin:
        try:
            driver = (CPUFREQ / "scaling_driver").read_text().strip()
            status = PSTATE_STATUS.read_text().strip()
            base = int(BASE_FREQ.read_text())
            max_freq = int(MAX_FREQ.read_text())
            freq_info = (freq_snapshot(), max_freq)
        except (OSError, ValueError) as error:
            sys.exit(f"bench-cpu: intel_pstate cpufreq unavailable: {error}")
        if driver != "intel_pstate" or status != "active":
            sys.exit(
                f"bench-cpu: expected active intel_pstate, "
                f"got {driver}/{status}"
            )
        if base <= 0 or max_freq < base:
            sys.exit(
                f"bench-cpu: unusable cpufreq base={base} max={max_freq}"
            )

    # cpuset changes can silently widen a thread's explicit affinity when
    # its entire mask goes away. Per-CPU kernel threads are unavoidable.
    for task in Path("/proc").glob("[0-9]*/task/[0-9]*"):
        try:
            if sched_getaffinity(int(task.name)) <= PAIR:
                if "Kthread:\t0\n" in (task / "status").read_text():
                    sys.exit(f"bench-cpu: conflicting pin in {task}")
        except (FileNotFoundError, ProcessLookupError):
            pass  # Thread exited during the scan.
    return freq_info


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


def guard(client: str, pin: bool, cwd: str, command: list[str]) -> int:
    """Inside the service. Invoked via --guard <addr> <0|1> <cwd> <cmd...>."""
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
        if pin and not is_freq_pinned():
            sys.exit("bench-cpu: frequency pinning check failed")

        # Keep WorkingDirectory=/ on the unit so ExecStopPost=+ cannot fail
        # with CHDIR if the caller's directory vanishes mid-run.
        os.chdir(cwd)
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
        if pin and not is_freq_pinned():
            sys.exit("bench-cpu: frequency settings changed, discard run")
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


def reserve(command: list[str], address: str, pin: bool) -> int:
    """Hold the lock through asynchronous StopWhenUnneeded teardown."""
    freq_before = preflight(pin)
    original = peers()
    isolated = ROOT / "cpuset.cpus.isolated"
    previous = isolated.read_text()
    affinity = sched_getaffinity(0)
    before = thermal()
    path = os.environ.get("PATH")
    environment = [f"--setenv=PATH={path}"] if path is not None else []
    script = str(Path(__file__).resolve())
    freq_hooks = [
        "-p", f"ExecStartPre=+{script} --internal-pin-freq",
        "-p", f"ExecStopPost=+{script} --internal-unpin-freq",
    ] if pin else []
    # Keep sudo alive on Ctrl-C until systemd has reaped the service.
    status = subprocess.run([
        "/run/wrappers/bin/sudo", "-n", SYSTEMD_RUN,
        "--quiet", "--wait", "--collect", "--pipe",
        "--service-type=exec", "--expand-environment=no", "--uid=phlip9",
        "--slice=bench.slice", f"--unit={UNIT}",
        *environment,
        "-p", "RuntimeMaxSec=1h", "-p", "TimeoutStopSec=5s",
        "-p", f"AllowedCPUs={CPU}", "-p", f"CPUAffinity={CPU}",
        *freq_hooks,
        "--", script, "--guard", address, "1" if pin else "0",
        os.getcwd(), *command,
    ], start_new_session=True).returncode
    report(before)

    deadline = time.monotonic() + 5
    while True:
        current = peers()
        changed = {path.name: mask for path, mask in current.items()
                   if path in original and original[path] != mask}
        now = isolated.read_text()
        allowed = sched_getaffinity(0)
        freq_now = (
            (freq_snapshot(), int(MAX_FREQ.read_text())) if pin else None
        )
        freq_ok = (freq_before is None
                   or (not FREQ_STATE.exists() and freq_now == freq_before))
        if (not SLICE.exists() and now == previous and not changed
                and allowed == affinity and freq_ok):
            return status
        if time.monotonic() >= deadline:
            sys.exit(
                f"bench-cpu: cleanup failed, slice={SLICE.exists()} "
                f"isolated={now.strip()} changed={changed} task={allowed} "
                f"freq_state={FREQ_STATE.exists()} freq={freq_now}"
            )
        time.sleep(0.01)


def main() -> int:
    """Resolve the command before crossing sudo's environment boundary."""
    parser = argparse.ArgumentParser(
        usage=(
            "bench-cpu [--wait SECONDS] [--[no-]pin-freq] "
            "-- COMMAND [ARG ...]"
        ),
        description="Reserve one SMT core for a single-thread benchmark.",
    )
    parser.add_argument("--wait", type=int, default=3600,
                        help="lock timeout in seconds (default 3600, 0 to try)")
    parser.add_argument(
        "--pin-freq", action=argparse.BooleanOptionalAction,
        default=PIN_FREQ,
        help="pin CPU to base frequency via intel_pstate "
             f"(default {'on' if PIN_FREQ else 'off'})",
    )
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
        status = reserve(command, address, args.pin_freq)

    # Bash uses death by SIGINT to abort an enclosing benchmark loop.
    # Re-deliver only after systemd teardown and lock release.
    if interrupted:
        signal.signal(interrupted, signal.SIG_DFL)
        signal.raise_signal(interrupted)
    return status


if __name__ == "__main__":
    try:
        if sys.argv[1:] == ["--internal-pin-freq"]:
            sys.exit(pin_freq())
        if sys.argv[1:] == ["--internal-unpin-freq"]:
            sys.exit(unpin_freq())
        if len(sys.argv) >= 6 and sys.argv[1] == "--guard":
            sys.exit(guard(sys.argv[2], sys.argv[3] == "1", sys.argv[4],
                           sys.argv[5:]))
        signal.signal(signal.SIGINT, signal.SIG_DFL)
        sys.exit(main())
    except OSError as error:
        sys.exit(f"bench-cpu: {error}")
