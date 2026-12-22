"""Read the same observability data from sauna or a remote workstation."""

import sys

from clients import Client, ClientError

USAGE = """just o11y vm ENDPOINT key=value ...
just o11y vl ENDPOINT start=TIME end=TIME key=value ...
just o11y profilecli query COMMAND ...

Use --help after a command.
Native reads preserve backend labels, time syntax and output formats.

  just o11y vm query 'query=sum by (instance) (up)'
  just o11y vl query start=-30m end=now 'query=* | stats count()'
  just o11y profilecli query top --from now-30m --to now
"""


def main(args: list[str]) -> int:
    """Stream native queries and print client errors on stderr."""
    if not args or args[0] in ("-h", "--help"):
        print(USAGE, end="")
        return 0
    client = Client()
    try:
        return client.run(args)
    except ClientError as error:
        print(f"o11y: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except BrokenPipeError:
        sys.stdout.close()
