# Stored stacks

Use `just o11y profilecli query ...` for the last 30d of continuous
profiles. For a new local capture use [perf-profile](../../perf-profile/SKILL.md).
Reuse `from` and `to` from triage.

## Pick a service and executable

```sh
just o11y profilecli query top --from "$from" --to "$to" \
  --query '{host_name="sauna",service_name=~"nixbot|niks3"}' \
  --label-names service_name --label-names exe --output json
just o11y profilecli query series --from "$from" --to "$to" \
  --query '{host_name="sauna",service_name="nginx"}' \
  --label-names exe --output json
```

- On-CPU `process_cpu:cpu:nanoseconds:cpu:nanoseconds` is the default.
  `top` ranks cumulative samples. Divide JSON `total` by 1e9 for CPU
  seconds, then by elapsed seconds for average cores. `--top-n` limits
  the page. A missing series can mean no samples.
- Off-CPU `offcpu:offcpu:nanoseconds::` samples blocked time across
  threads. Check IO, CPU and memory pressure too. Waiting stacks alone
  can't establish a bottleneck.
- `exe` is a basename. Service templates share a stream. No PID label.
  Check `ebpf/unspecified` for short-lived work and `kernel` for kernel
  threads. Inspect `query series` before assuming the label exists.
- Alloy samples CPU at 49 Hz, blocked time at p=0.02 and ships every
  15s. Don't order sub-second events from profile timestamps. Confirm
  with [logs](logs.md) and [cgroup metrics](metrics.md).

## Inspect stacks

Keep one unit or executable in a short interval. Large whole-host
profiles can truncate into `other` and consume substantial server memory.
Use a fresh path for each export.

```sh
mkdir -p tmp
profile=$(mktemp -d tmp/o11y.XXXXXX)/nginx.pprof
just o11y profilecli query profile --from "$from" --to "$to" \
  --query '{host_name="sauna",service_name="nginx"}' \
  --output "pprof=$profile"
pprof -symbolize=none -top -nodecount=15 "$profile"
pprof -symbolize=none -top -cum -nodecount=15 "$profile"
```

Compare flat (in the function) and cumulative (including callees).
Add `-focus='REGEX'` to restrict stacks. For blocked time repeat the
export with `--profile-type offcpu:offcpu:nanoseconds::`. Symbols come
from the host. Stripped binaries and absent inline frames limit
attribution. Check job `alloy` metrics `pyroscope_ebpf_*` and
`pyroscope_write_*` for drops. See the [pipeline](../../../../doc/o11y/README.md#profiling).
