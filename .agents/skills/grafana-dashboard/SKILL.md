---
name: grafana-dashboard
description: >-
  Use to design, build, edit, verify or promote Grafana dashboards in
  nixos/sauna/grafana/*.json or preview them in Scratch. Load before
  dashboard writes on grafana.phlip9.com, including MCP update_dashboard.
---

# Author dashboards on Grafana 13 OSS

**On the live server, only write unmanaged `scratch-*` copies in folder uid
`scratch`.** Saving a synced dashboard commits to `master`. Use the guarded
`just grafana-*` tools. For MCP patches, first verify the uid, folder and
absence of `grafana.app/managedBy` yourself.

For incidents, queries or reading a dashboard link, use
[o11y](../o11y/SKILL.md). The dashboard tools use the
[Grafana token](../../../doc/o11y/RUNBOOKS.md#agent-access) unless both
`GRAFANA_USER` and `GRAFANA_PASSWORD` are set.

## Start here

Work from the repo root. Set `name` to the dashboard uid (file stem).
Stop on any failed command. See [Iteration](#iteration) for push refusals.

```sh
name=nginx
file=nixos/sauna/grafana/$name.json
candidate=$file
copy=scratch-$name
mkdir -p "tmp/$name"
```

- [Design](references/design.md) for new layouts, status, colors and units.
- [Panels](references/panels.md) for v2 JSON, metrics, logs, profiles,
  variables and MCP patches.
- [dash.py](scripts/dash.py) for builder and editor examples.
  Use throwaway Python scripts in `tmp/$name/`. Work via files to keep
  large specs out of tool calls and argv.

## Edit an existing dashboard

1. Map the committed manifest with `just grafana-outline --queries "$file"`.
   Inspect a panel with `jq '.spec.elements["ts-vhost-errors"]' "$file"`.
2. Start from a clean manifest. Separate UI churn from your edits. Before
   changing it, resave the unmodified copy and inspect the diff.

   ```sh
   just grafana-push "$file" "$copy" &&
     just grafana-resave "$copy" &&
     just grafana-promote "$copy" "$file"
   git diff -- "$file"
   nix eval --raw -f . \
     nixosConfigs.sauna.config.services.grafana.package.version
   ```

   Commit changed defaults alone as `grafana: <name>: resave w/ Grafana
   <version>`.
3. Edit in place with `Dashboard.load`, `query`, `find`, `extend_row`,
   `remove` and `write`. Match existing style. Close any holes left by
   `remove`.

## Build a new dashboard

1. Identify the questions, scope, labels and history. Check metric semantics
   and run candidate queries with `just o11y`. Design rows and panels.
2. Set `candidate=tmp/$name/$name.json`. Build it in `tmp/$name/gen.py`
   using `Dashboard`, `follow_overview`, panel builders, `row` and
   `write(path, uid=...)`. Run `python3 "tmp/$name/gen.py"`.

## Verify

```sh
just grafana-check "$candidate"
just grafana-queries --from now-7d "$candidate"
```

- Require no `FAIL`. Explain every `EMPTY`. Check skipped panels,
  annotations and variables in the UI. Compare headline values to direct
  queries over the same bounds. A dry run may reload open dashboard tabs.
- For new dashboards or visual changes, push to Scratch and inspect PNGs.
  Use the default 2172px width and Gilded grove theme. Check legibility,
  tile values, legend clipping, colors and row heights. Use `--panel` with
  the numeric `.spec.id` for details. Adjust the window to the data.

```sh
just grafana-push "$candidate" "$copy"
just grafana-screenshot "$copy" --expand -o "tmp/$name/full.png"
just grafana-screenshot "$copy" --panel 19 -o "tmp/$name/p19.png"
```

## Iteration

Share `https://grafana.phlip9.com/d/<scratch-uid>`. Tabs reload on save.
Recheck changed copies with `just grafana-queries "$copy"` and screenshots.

- A push replaces the whole copy. It refuses after a UI save, MCP patch,
  resave or sync from a different file/worktree. Preserve local changes,
  pull via `just grafana-promote "$copy" "$candidate"`, then edit that file
  in place. Use a fresh `scratch-*` uid for independent work. Reserve
  `--force` for intentional discards.
- `grafana-push` prefixes tags with `scratch-` to hide previews from
  dashboard lists. `grafana-promote` strips that prefix.

## Promote

1. For new panels, run `just grafana-resave "$copy"` to fill UI defaults
   and compact the grid. It opens collapsed rows then restores them.
   Check inactive tabs manually.
2. Pull the final Scratch copy into the repo with
   `just grafana-promote "$copy" "$file"`. Skip this for file-only edits.
3. Run `just grafana-check "$file"`, `just grafana-queries "$file"` and
   `just grafana-test`. Inspect the diff. Commit the manifest as
   `grafana: <name>: <change>`. Only git push when asked.

Keep recurring fixes in the relevant reference or script. Drop stale tips.
