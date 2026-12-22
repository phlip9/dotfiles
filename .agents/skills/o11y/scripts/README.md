# Maintaining triage

Keep a default row only if it changes the next query's scope or interval,
quantifies impact or prevents a false claim. Apply this test to existing
rows too. For usage see [o11y](../SKILL.md).

- Start with fleet impact, changes and missing evidence. Always show
  observed traffic, probes, scrapes, alerts and journal coverage. For one
  host include network, resource pressure, storage, failures and the top
  consumers. A missing sample stays unknown.
- Expand on failures, gaps and changes. Report an actual failed DB check
  or a stalled queue. Keep routine service internals, inventories and
  stacks in the [query references](../references/). Profile reads and
  message excerpts need `-u`. Exact queries need `-v`.
- Keep out guessed causes, severity scores, all-clear verdicts, credentials
  and suggested mutations. A request count doesn't measure affected users.
- Budget 60 lines and 10s for the default output. Cap rankings at three,
  count omissions and trim routine rows first. Always report a failed read.
  Skip further queries to that backend. Keep the others and exit nonzero.
- For each row add a small sanitized replay and a quiet control to
  [the report tests](triage_test.py). If over budget name what it replaces.
  For a missed diagnosis, record the prompt, bounds, queries and verified
  facts. Keep a recent case out of examples to test generalization.

## Change a selector

1. Check [rules](../../../../nixos/mods/o11y/server/rules.nix),
   [Overview](../../../../nixos/sauna/grafana/overview.json) and
   [service labels](../../../../nixos/mods/o11y/collector/lib.nix).
   Keep `metrics.py` and `rollup.py` in sync. Check bounds and counter
   resets in both. For collector changes update the
   [inventory](inventory.nix) and the host and disk maps.
2. Run `just o11y-test` and `just python-lint`. Keep CI offline.
3. Before retention expires, compare original scrapes, raw responses
   and triage from both hosts. Check the same interval at both scales.
   Over 6h use VM rollups. Over 7d the rate grid thins, so a short spike
   may be missed. Never use an evaluation time to order events.

## Regression cases

Replay these UTC windows with `just o11y triage --from ... --to ...`.
Keep secrets and raw messages out of fixtures.

| Case | Bounds on the given date | Check |
| --- | --- | --- |
| 2026-12-19 switch | 23:40 to 00:10 next day | TX peak, missed scrape, 13 HTTP failures, 180 probe passes |
| 2026-12-19 zoom | 23:56:55 to 23:57:10 | `-u oauth2-proxy` stop/start brackets 8 auth errors |
| 2026-12-21 memory | 19:28:54.942 to 19:40:36.055 | `-u alloy` duplicate retained, charge peaks after 6 errors |
| 2026-12-17 volume | 22:43:05.874 to 23:27:08.807 | `-u alloy` 929 errors, 923 omitted |

For workflow changes compare native reads, compact text and the same
evidence with plots. Hold model, scope and available data fixed. Include
quiet periods, brief spikes, gradual changes and unrelated coincident
signals. Score first correct interval, verification or justified unknown,
missed events and unsupported claims. Record calls, tokens including
images and time to first useful read and verification. Include render time.
