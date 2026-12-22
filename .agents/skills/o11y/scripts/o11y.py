"""Read the same observability data from sauna or a remote workstation."""

import sys

from clients import Client, ClientError

USAGE = """just o11y triage [GRAFANA_URL] [--from TIME] [--to TIME] [--host HOST] [-u UNIT] [-v]
just o11y vm ENDPOINT key=value ...
just o11y vl ENDPOINT start=TIME end=TIME key=value ...
just o11y profilecli query COMMAND ...

Use --help after a command. Triage defaults to the last 30m on sauna.
Native reads preserve backend labels, time syntax and output formats.

  just o11y vm query 'query=sum by (instance) (up)'
  just o11y vl query start=-30m end=now 'query=* | stats count()'
  just o11y profilecli query top --from now-30m --to now
"""


def main(args: list[str]) -> int:
    """Load the report code only for triage."""
    if not args or args[0] in ("-h", "--help"):
        print(USAGE, end="")
        return 0
    client = Client()
    if args[0] == "triage":
        from triage import run
        from window import parse

        return run(client, *parse(args[1:]))
    try:
        return client.run(args)
    except ClientError as error:
        print(f"o11y: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    if sys.argv[1:2] == ["triage"]:
        # A single VM response creates thousands of acyclic lists. Skip the
        # cycle scans in this short-lived process. Refcounts still free them.
        import gc

        gc.disable()
    try:
        sys.exit(main(sys.argv[1:]))
    except BrokenPipeError:
        sys.stdout.close()
