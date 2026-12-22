"""Host and cgroup observations for the exact-scrape view.

Keep the rows that change scope or time, quantify impact, or prevent an
unsafe inference. Expand service internals only on evidence or with -u.
Pair a new row with a replay and a quiet control in triage_test.py.
"""

from statistics import mean

from metrics import (
    DISK,
    GIB,
    MIB,
    Metrics,
    Samples,
    delta,
    number,
    peak,
    rates,
    summary,
    top,
)
from window import Window


def network(vm: Metrics, win: Window) -> list[str]:
    """NIC counters belong to the link. Retransmits are host-wide."""
    lines = []
    devices = vm.all("node_network_receive_bytes_total")
    for row in devices[:3]:
        device = row["device"]
        speed = vm.get("node_network_speed_bytes", device=device)
        link = number(next(reversed(speed.values()), None), 125_000)
        counters = []
        for label, suffixes in (
            ("carrier changes", ["carrier_changes"]),
            ("errors", ["receive_errs", "transmit_errs"]),
            ("drops", ["receive_drop", "transmit_drop"]),
        ):
            counts = [delta(vm.get(f"node_network_{key}_total", device=device))
                      for key in suffixes]
            total = sum(v for v in counts if v is not None)
            counters.append(f"{total:g} {label}" if None not in counts else f"? {label}")
        lines.append(f"{device} {link} Mbit/s  " + ", ".join(counters))
        for key, label in (("receive", "RX"), ("transmit", "TX")):
            values = vm.get(f"node_network_{key}_bytes_total", device=device)
            lines.append(f"{device} {label}  "
                         + summary(rates(values, 8e-6), win, " Mbit/s"))
    if not devices:
        lines.append("no link samples")
    if len(devices) > 3:
        lines.append(f"{len(devices) - 3} links omitted")
    retry = rates(vm.get("node_netstat_Tcp_RetransSegs"))
    lines.append("TCP retrans  " + summary(retry, win, " seg/s"))
    active = vm.get("node_netstat_Tcp_CurrEstab")
    drops = delta(vm.get("node_netstat_TcpExt_ListenDrops"))
    lines.append(f"TCP established peak {peak(active, win, '', 0)}  "
                 f"{number(drops)} listen drops")
    conn = vm.get("node_nf_conntrack_entries")
    if conn:
        stamp = max(conn, key=conn.__getitem__)
        limit = vm.get("node_nf_conntrack_entries_limit").get(stamp)
        lines.append(f"conntrack peak {conn[stamp]:g}/{number(limit)} "
                     f"at {win.clock(stamp)}")
    return lines


def nonidle(vm: Metrics) -> Samples:
    """Compare only complete thread sets, even across a CPU hotplug."""
    idle = [rates(row.data) for row in vm.all("node_cpu_seconds_total")]
    if not idle:
        return {}
    return {t: 100 * (1 - mean(cpu[t] for cpu in idle)) for t in idle[0]
            if all(t in cpu for cpu in idle)}


def host(vm: Metrics, win: Window, busy: Samples) -> list[str]:
    """Distinguish work, load, time waiting on resources and free capacity."""
    cpu = len(vm.all("node_cpu_seconds_total"))
    lines = [
        f"CPU  {cpu or '?'} threads  non-idle " + summary(busy, win, "%"),
        "load1 peak " + peak(vm.get("node_load1"), win, ""),
    ]
    psi = []
    for resource in ("cpu", "memory", "io"):
        values = vm.get(f"node_pressure_{resource}_waiting_seconds_total")
        psi.append(f"{resource} " + peak(rates(values, 100), win, "%"))
    lines.append("PSI some peaks  " + "  ".join(psi))
    avail = vm.get("node_memory_MemAvailable_bytes")
    memory = "?"
    if avail:
        stamp = min(avail, key=avail.__getitem__)
        total = vm.get("node_memory_MemTotal_bytes").get(stamp)
        memory = (f"{avail[stamp]/GIB:.1f}/{number(total, GIB, 1)} GiB"
                  f" at {win.clock(stamp)}")
    size = vm.get("node_memory_SwapTotal_bytes")
    free = vm.get("node_memory_SwapFree_bytes")
    swap = {t: (size[t] - value) / GIB for t, value in free.items() if t in size}
    lines.append(f"memory min available {memory}  "
                 f"swap used peak {peak(swap, win, ' GiB')}")
    killed = delta(vm.get("node_vmstat_oom_kill"))
    victims = []
    for row in vm.all("nixos_cgroup_oom_kills_total"):
        if count := delta(row.data):
            victims.append(f"{row['unit']} +{count:g}")
    lines.append(f"kernel OOM kills observed {number(killed)}"
                 + ("  " + top(victims) if victims else ""))
    return lines + storage(vm, win)


def storage(vm: Metrics, win: Window) -> list[str]:
    """Size the root and ESP separately. Never add RAID and member IO."""
    lines = []
    for mount in ("/", "/boot"):
        # A failed statfs can suppress the very gauges we'd use to spot it.
        for name in ("readonly", "device_error"):
            fault = vm.get(f"node_filesystem_{name}", mountpoint=mount)
            if times := [t for t, flag in fault.items() if flag]:
                lines.append(f"{mount} {name} at {win.clock(times[0])}")
        avail = vm.get("node_filesystem_avail_bytes", mountpoint=mount)
        if not avail:
            lines.append(f"{mount} free ?")
            continue
        stamp = min(avail, key=avail.__getitem__)
        size = vm.get("node_filesystem_size_bytes", mountpoint=mount).get(stamp)
        percent = number(avail[stamp] * 100 / size if size else None)
        line = f"{mount} min free {avail[stamp]/GIB:.2f} GiB ({percent}%)"
        if mount == "/":
            total = vm.get("node_filesystem_files", mountpoint="/")
            files = vm.get("node_filesystem_files_free", mountpoint="/")
            ratios = [100 * value / total[t] for t, value in files.items()
                      if total.get(t)]
            line += f"  min {number(min(ratios, default=None))}% inodes free"
        lines.append(line)
    device = DISK[win.host]
    if device.startswith("md"):
        active = vm.get("node_md_disks", device=device, state="active")
        failed = vm.get("node_md_disks", device=device, state="failed")
        lines.append(f"{device} min {number(min(active.values(), default=None))} "
                     f"active  max {number(max(failed.values(), default=None))} failed")
    read = vm.get("node_disk_read_bytes_total")
    write = vm.get("node_disk_written_bytes_total")
    lines.append(f"{device} peaks  read {peak(rates(read, 1/MIB), win, ' MiB/s')}"
                 f"  write {peak(rates(write, 1/MIB), win, ' MiB/s')}")
    return lines


def breakdown(vm: Metrics, unit: str, stamp: float, scale: int) -> str:
    """Charge includes file cache. Join at the same memory scrape."""
    parts = []
    for kind in ("anon", "file"):
        value = vm.get("nixos_cgroup_memory_stat_bytes", unit=unit, type=kind)
        parts.append(f"{number(value.get(stamp), scale, 1)} {kind}")
    return ", ".join(parts)


def workloads(vm: Metrics, win: Window) -> list[str]:
    """Surface failures and the busiest service for each resource."""
    lines = []
    failed = vm.get("node_systemd_units")
    if failed:
        value = peak(failed, win, "", 0) if any(failed.values()) else "0"
        lines.append(f"failed units peak {value}")
    names = []
    for row in vm.all("node_systemd_unit_state", state="failed"):
        if times := [t for t, value in row.data.items() if value]:
            names.append(f"{row['name']} at {win.clock(times[0])}")
    if names:
        lines.append("failed  " + top(names))
    # Keep quiet PG and CI stats out. Thresholds mirror service rules.
    # see: nixos/mods/o11y/server/rules.nix
    for name in ("pg_up", "nginx_up"):
        if times := [t for t, value in vm.get(name).items() if not value]:
            lines.append(f"{name}=0 at {win.clock(times[0])}")
    for queue in ("work", "upload"):
        for row in vm.all(f"nixbot_{queue}_queue_oldest_age_seconds"):
            if max(row.data.values()) > 1800:
                lines.append(f"nixbot {queue} queue age peak "
                             + peak(row.data, win, "s", 0))
                break
    if not vm.all("nixos_cgroup_memory_bytes"):
        return lines + ["no workload memory samples"]
    for name, label, unit in (
        ("cpu_seconds_total", "CPU", " cores"),
        ("io_read_bytes_total", f"{DISK[win.host]} reads", " MiB/s"),
        ("memory_bytes", "memory", " GiB"),
    ):
        highest = -1.0
        text = "?"
        for row in vm.all(f"nixos_cgroup_{name}"):
            values = row.data
            if name != "memory_bytes":
                values = rates(values, 1 if label == "CPU" else 1/MIB)
            else:
                values = {t: value/GIB for t, value in values.items()}
            if values and max(values.values()) > highest:
                highest = max(values.values())
                text = row["unit"] + " " + peak(values, win, unit)
                if name == "memory_bytes":
                    stamp = max(values, key=values.__getitem__)
                    text += "  incl " + breakdown(vm, row["unit"], stamp, GIB)
        lines.append(f"{label} peak  {text}")
    return lines


def service(vm: Metrics, win: Window,
            errors: tuple[float, float] | None) -> list[str]:
    """Show cgroup charge around the errors and at the peak, even if later."""
    unit = win.unit
    assert unit
    active = vm.get("node_systemd_unit_state", name=unit, state="active")
    state = f"{sum(active.values()):g}/{len(active)}" if active else "?"
    cpu = rates(vm.get("nixos_cgroup_cpu_seconds_total", unit=unit))
    kills = delta(vm.get("nixos_cgroup_oom_kills_total", unit=unit))
    lines = [(f"active {state} samples  CPU peak {peak(cpu, win, ' cores')}  "
             f"OOM kills observed {number(kills)}")]
    charge = vm.get("nixos_cgroup_memory_bytes", unit=unit)
    if not charge:
        return lines + ["no matching cgroup memory samples"]
    high = max(charge, key=charge.__getitem__)
    cap = vm.get("nixos_cgroup_memory_max_bytes", unit=unit).get(high)
    line = (f"charge peak {charge[high]/MIB:.2f} / {number(cap, MIB)} MiB "
            f"at {win.clock(high)}  incl {breakdown(vm, unit, high, MIB)}")
    # Only use a same-name scrape job. A different job isn't necessarily
    # the process in this cgroup (e.g. nginx-exporter vs nginx).
    job = unit.removesuffix(".service")
    limit = vm.get("go_gc_gomemlimit_bytes", job=job)
    if limit and (value := next(reversed(limit.values()))) < 2**63 - 1:
        line += f"  {job} last GOMEMLIMIT {value/MIB:g} MiB"
    lines.append(line)
    stalls = rates(vm.get("nixos_cgroup_pressure_stalled_seconds_total",
                          unit=unit, resource="memory", kind="some"), 1000)
    # Bracket both ends even if the excerpt page only shows the first rows.
    points = {high}
    for ref in errors or (high,):
        before = [t for t in charge if t <= ref]
        after = [t for t in charge if t > ref]
        points.update(before[-2:] + after[:2])
    lines.append("UTC scrape     MiB charged     anon     file   kernel   "
                 "memory PSI some ms/s")
    for stamp in sorted(points):
        values = [number(vm.get("nixos_cgroup_memory_stat_bytes", unit=unit,
                                type=kind).get(stamp), MIB, 1)
                  for kind in ("anon", "file", "kernel")]
        lines.append(f"{win.clock(stamp):<13} {charge[stamp]/MIB:11.2f}"
                     + "".join(f"{value:>9}" for value in values)
                     + f"{number(stalls.get(stamp), 1, 3):>12}")
    return lines
