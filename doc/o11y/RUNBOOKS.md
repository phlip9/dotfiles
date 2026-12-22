# Observability Runbooks

---

## Setup

1. Enable `services.phlip9-o11y.server` + `services.phlip9-o11y.collector`

2. Re-deploy: (ex: `just deploy sauna`)

3. Open grafana (ex: <https://grafana.phlip9.com>)

4. For setup, login with username=admin and the admin password from sops
   secrets.yaml:

   ```bash
   $ sops --decrypt nixos/sauna/secrets.yaml | yq -r '.grafana-admin-password' | wl-copy
   ```

5. Create `phlip9` user

   * Grafana > Administration > Users and access > Users > New user

     Name: Philip Kannegaard Hayes
     Email: philiphayes9@gmail.com
     Username: phlip9
     Password: (redacted)

     > Create user

     Permissions > Grafana Admin > Change > Yes

6. Logout and Login as `phlip9`

7. Update settings:

   Administration > General > Default preferences
   * Interface theme: Gilded grove

---

## Add a collector host

For a NixOS host `<host>` that pushes metrics + profiles + logs to sauna. Needs
sops-nix on `<host>` (see doc/SECRETS.md).

1. Generate the host's ingest password + its htpasswd line:

   ```bash
   $ (umask 077; openssl rand -base64 32 > /tmp/o11y-password)
   $ echo "<host>:$(openssl passwd -6 -stdin < /tmp/o11y-password)"
   <host>:$6$...
   ```

2. Add the password to the host's secrets as `o11y-ingest-password`:

   ```bash
   $ sops nixos/<host>/secrets.yaml
   ```

   ```yaml
   o11y-ingest-password: <contents of /tmp/o11y-password>
   ```

3. Add the htpasswd line to sauna's `o11y-ingest-htpasswd`, one line per
   host:

   ```bash
   $ sops nixos/sauna/secrets.yaml
   ```

   ```yaml
   o11y-ingest-htpasswd: |
     <host>:$6$...
   ```

4. Delete the plaintext password:

   ```bash
   $ rm /tmp/o11y-password
   ```

5. Enable the collector in `nixos/<host>/default.nix`:

   ```nix
   services.phlip9-o11y.collector = {
     enable = true;
     profiling.enable = true;
     logs.enable = true;
     remote = {
       url = "https://sauna.phlip9.com/o11y";
       passwordFile = config.sops.secrets.o11y-ingest-password.path;
     };
   };
   sops.secrets.o11y-ingest-password.restartUnits = [
     "vmagent.service"
     "alloy.service"
   ];
   ```

6. Deploy sauna:

   ```bash
   $ just deploy sauna
   ```

7. Deploy `<host>` and check:

   ```bash
   $ nors

   $ systemctl status vmagent alloy
   $ curl -s http://127.0.0.1:8429/metrics \
       | grep -E '^vmagent_remotewrite_(requests_total|samples_dropped_total)'
   $ curl -s http://127.0.0.1:12345/metrics \
       | grep -E '^pyroscope_write_(sent|dropped)_profiles_total'
   $ curl -s http://127.0.0.1:12345/metrics \
       | grep -E '^otelcol_exporter_(sent|send_failed|enqueue_failed)_log_records_total'
   ```

   Expect `requests_total` w/ `status_code="2XX"` and `sent` counters growing,
   and the failed/dropped counters at 0 (or absent).

8. Check in Grafana: pick `<host>` in the `instance` variable of "Node Exporter
   Full" and "Profiling". Explore > `VictoriaLogs`: `{host_name="<host>"}`.

9. To also alert on `<host>` (always-on hosts only), add it to
   `services.phlip9-o11y.server.alerting.instances` on sauna.

10. In `.agents/skills/o11y/scripts/`, add `<host>` to `inventory.nix`,
    `HOSTS` in `window.py` and `DISK` in `metrics.py`. Select one storage
    layer. Refresh the inventory after changes to scrape jobs or probes too.

    ```sh
    just o11y-inventory > .agents/skills/o11y/scripts/inventory.json
    just o11y-test
    ```

---

## Logs: check ingestion

Run in the dotfiles repo on sauna. Check both `sauna` and `phlipdesk`.

1. Newest entry, lag (s), and rows per host over the last day (a host w/ zero
   rows is missing from the output):

   ```bash
   $ just o11y vl query start=-1d end=now 'query=*
         | stats by (host_name) max(_time) as last, count() as rows
         | math round((now() - last) / 1e9) as lag_s'
   ```

   Expect `lag_s` < ~10 for sauna, < ~30 for an awake remote host.

2. Scrapes over the last 5m, expect `1` for `alloy` on each expected host and
   `victorialogs` on sauna:

   ```bash
   $ just o11y vm query \
       'query=last_over_time(up{job=~"alloy|victorialogs"}[5m])' \
       | jq -c '.data.result[] | [.metric.job, .metric.instance, .value[1]]'
   ```

3. Drop + truncation counters over the last day, per host:

   ```bash
   $ just o11y vm query 'query=
       sum by (instance, __name__, reason, error) (increase({__name__=~
       "otelcol_exporter_(send|enqueue)_failed_log_records_total|loki_source_journal_target_(parsing_errors|truncated_entries)_total|vl_rows_dropped_total"
       }[1d]) keep_metric_names)' \
       | jq -c '.data.result[] | [.metric[], .value[1]]'
   ```

   Expect 0 drops and truncations. Check `no_message` separately against
   journal entries without a MESSAGE. For missing series, check scrape
   coverage over the same day. Some counters appear only after an event.

4. Optional ingest endpoint probe (empty zstd-compressed OTLP protobuf, expect
   HTTP 200):

   ```bash
   $ zstd -c /dev/null | curl -fsS -o /dev/null -w '%{http_code}\n' \
       -u "<host>" \
       -H 'Content-Type: application/x-protobuf' \
       -H 'Content-Encoding: zstd' \
       --data-binary @- \
       https://sauna.phlip9.com/o11y/logs/insert/opentelemetry/v1/logs
   ```

---

## Git Sync setup

1. Create a fine-grained PAT:
   <https://github.com/settings/personal-access-tokens/new>
   - Resource owner: `phlip9`
   - Repository access: `phlip9/dotfiles`
   - Permissions:
     - Administration: Read
     - Contents: Read and write
     - Metadata: Read
     - Pull requests: Read and write
     - Webhooks: Read and write
   - Expiry: 1 year

2. Add the secrets:

   ```bash
   $ sops set nixos/sauna/secrets.yaml '["grafana-secrets-manager-key"]' \
       "\"$(head -c 32 /dev/urandom | base64 -w0)\""
   $ sops nixos/sauna/secrets.yaml   # grafana-git-sync-token: github_pat_...
   ```

3. Merge `nixos/sauna/grafana/` to `master` (Grafana syncs from there), then
   `just deploy sauna`.

4. Check:

   ```bash
   $ ssh sauna systemctl status grafana-git-sync-setup.service
   $ curl -s -u phlip9 https://grafana.phlip9.com/apis/provisioning.grafana.app/v0alpha1/namespaces/default/repositories/dotfiles \
       | jq .status
   ```

   Expect `health.healthy: true` and `webhook.id` set. The hook is listed under
   GitHub > dotfiles > Settings > Webhooks. Grafana owns it; don't edit it
   there.

5. First time only: delete the pre-existing dashboards in the UI (Dashboards >
   select all > Delete). Git Sync can't adopt a uid that already exists. Then
   Administration > Provisioning > dotfiles > Pull. Deleted dashboards stay
   under Dashboards > Recently deleted.

6. As the operator, [save a panel edit](#save-a-synced-dashboard-in-the-ui)
   to `master`. Check the commit in git. Push a manifest edit to `master`
   and check that Grafana shows it.

---

## Save a synced dashboard in the UI

1. As the operator, open a dashboard in the `sauna` folder, edit it and
   click Save. For agent edits, use the
   [Scratch workflow](../../.agents/skills/grafana-dashboard/SKILL.md).
2. In the Provisioned dashboard drawer, choose `master` for a direct
   commit or enter a new branch name to open a PR.
3. Enter a commit message, click Save and check the commit or PR.

---

## Alerting setup (Discord + healthchecks.io)

Setup secrets used by alerting.

1. Discord: create a server (or reuse one) with two text channels: `#alerts`
   and `#watchdog`.

2. Webhook for `#alerts`: channel settings > Integrations > Webhooks > New
   Webhook, name `alertmanager`, Copy Webhook URL
   (`https://discord.com/api/webhooks/<id>/<token>`)

3. Your user id: User Settings > Advanced > Developer Mode on, then right-click
   your name > Copy User ID (a number).

4. Notifications, on every device: `#alerts` > Notification Settings > Only
   @mentions. `#watchdog` > All Messages. Phone: Do Not Disturb 23:00-09:00
   (Discord has no schedule; this is the night gate for `#watchdog`).

5. healthchecks.io: sign up (free plan), project `sauna`.
   - Integrations > Add Integration > Discord > Add to Discord, pick the server
     and `#watchdog`.
   - Add Check `sauna-watchdog`: Period 5 min, Grace 5 min.
   - Add Check `sauna-host`: Period 5 min, Grace 5 min.
   - Both checks: Integrations > enable Discord. Copy each Ping URL
     (`https://hc-ping.com/<uuid>`).

6. Secrets: `sops nixos/sauna/secrets.yaml`

   ```yaml
   alertmanager-discord-webhook-url: https://discord.com/api/webhooks/<id>/<token>
   alertmanager-env: |
       DISCORD_USER_ID=<number>
   healthchecks-watchdog-ping-url: https://hc-ping.com/<uuid>
   healthchecks-host-ping-url: https://hc-ping.com/<uuid>
   ```

7. Deploy, then try exercising alerts
   - `systemctl stop prometheus-nginx-exporter` for ~5 min
   - `systemctl stop victoriametrics` for ~15 min
   - `systemctl stop alertmanager` for ~10 min
   - `systemctl stop healthchecks-host-ping.timer` for ~10 min

---

## Add a rule

1. Set `expr` to the MetricsQL alert condition. Run it live and backtest
   against retained data. For each deploy, reboot or known incident to
   check, set `from` and `to` to its UTC bounds and query at 1m cadence.

   ```sh
   expr='<expr>'
   just o11y vm query "query=$expr"
   just o11y vm query "query=count_over_time(($expr)[90d:5m])"
   just o11y vm query_range start="$from" end="$to" step=1m "query=$expr"
   ```

2. Add `alert`, `expr`, `for`, `labels.severity` and `annotations` to a
   group in `nixos/mods/o11y/server/rules.nix`. State the problem in
   `summary` and the next check in `description`. For module-specific
   groups, append to `services.vmalert.instances."".rules.groups`.
3. Add non-trivial cases to `nixos/mods/o11y/server/tests/rules.yml`.
   Check the alert labels and exact annotations.
4. Run `just alerting-test` for the dry run, rule cases, config and routing.
   For routing or template changes also run
   `nix build -f . nixosTests.o11y-alerting -L`.

---

## Silence

1. As the operator, open the alert's `silence` link in Discord or go to
   Grafana > Alerting > Silences > Alertmanager `Alertmanager`. Check the
   matchers and duration before submitting. For CLI access on sauna,
   run these commands from the dotfiles repo.

   ```sh
   sauna_amtool() {
     nix shell -f . pkgsUnstable.prometheus-alertmanager --command \
       amtool --alertmanager.url=http://127.0.0.1:9093 "$@"
   }
   sauna_amtool alert query
   sauna_amtool silence add alertname=TargetDown instance=sauna job=nixbot \
     -d 2h -c "nixbot upgrade"
   sauna_amtool silence query
   ```

2. For downtime of VictoriaMetrics, vmalert, Alertmanager or the host,
   pause `sauna-host` and `sauna-watchdog` in healthchecks.io too.
3. After maintenance, resume paused checks and expire any remaining
   silence with `sauna_amtool silence expire <id>` or the UI.

---

## Agent access

1. On sauna and phlipdesk, activate the NixOS and home configs. From
   the dotfiles repo check the installed clients.

   ```sh
   command -v just python3 jq profilecli pprof mcp-grafana
   ```

2. For Grafana access, reuse `~/.config/grafana/mcp-sa-token` if present.
   For first setup, go to Grafana > Administration > Users and access >
   Service accounts. Create `phlipdesk` with role `Editor`. Add service
   account token > Generate. Copy the token and save on each host in Bash.

   ```sh
   install -d -m 0700 ~/.config/grafana
   (
     umask 077
     IFS= read -rs -p 'Paste Grafana token and press Enter ' token
     test -n "$token" && printf '%s' "$token" > ~/.config/grafana/mcp-sa-token
   )
   ```

3. Run all three reads on each host. Expect `1` for node-exporter,
   a positive row count and a CPU sample group. Check loopback access on
   sauna and Grafana proxy access on phlipdesk.

   ```sh
   just o11y vm query 'query=up{instance="sauna",job="node-exporter"}' \
     | jq -r '.data.result[].value[1]'
   just o11y vl query start=-5m end=now \
     'query={host_name="sauna"} | stats count() rows'
   just o11y profilecli query top --from now-5m --to now \
     --query '{host_name="sauna"}' --top-n 1
   ```

4. Run `just grafana-outline overview` on each host with `GRAFANA_USER`,
   `GRAFANA_PASSWORD` and `GRAFANA_TOKEN_FILE` unset. Expect panel titles.
   For failures, see [access](../../.agents/skills/o11y/references/access.md).
5. Optional MCP check. In the dotfiles repo, approve `grafana` from
   `.mcp.json` in the MCP client. Ask for `user_info` and expect
   `phlipdesk`, role Editor. Ask for `list_loki_label_values` with
   `datasourceUid=victorialogs`, `labelName=host_name` and explicit
   `startRfc3339` and `endRfc3339` for the last day. Expect `sauna`
   and any desktop active in that interval.
