// Probe the packaged daemon, CLI, nginx and relay inside the Paseo test.
// Overlap HTTP checks with startup and reuse one direct WebSocket session
// for RPCs, plugin checks and launching the agent and terminal fixtures.
// see: nixos/tests/paseo.nix

import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { readFileSync, statSync } from "node:fs";
import { setTimeout as sleep } from "node:timers/promises";
import { promisify } from "node:util";

const [packages, PASEO_BIN, PASSWORD_FILE] = process.argv.slice(2);
const PASSWORD = readFileSync(PASSWORD_FILE, "utf8").trim();
const DAEMON_HTTP = "http://[::1]:6767";
const execFileAsync = promisify(execFile);

// Use the client and builtin list shipped with this daemon.
const { DaemonAuthenticationError, DaemonClient } = await import(
  `${packages}/client/dist/daemon-client.js`
);
const { createHostClient } = await import(
  `${packages}/client/dist/node/index.js`
);
const { builtinPlugins } = await import(
  `${packages}/server/dist/server/server/plugins/builtin/index.js`
);

// Allow absolute URLs for nginx and relative paths for the direct daemon.
function request(path, options = {}, timeoutMs = 10_000) {
  return fetch(new URL(path, DAEMON_HTTP), {
    ...options,
    signal: AbortSignal.timeout(timeoutMs),
  });
}

// Wait for the agent or shell to publish a complete marker.
async function waitForFile(path, timeoutMs = 15_000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    try {
      if (statSync(path).size > 0) return;
    } catch (err) {
      if (err.code !== "ENOENT") throw err;
    }
    await sleep(10);
  }
  throw new Error(`Timed out waiting for non-empty file: ${path}`);
}

// Wait for HTTP readiness before checking routes and WebSockets.
async function waitForHealth(timeoutMs = 45_000) {
  const deadline = Date.now() + timeoutMs;
  let lastErr;
  while (Date.now() < deadline) {
    try {
      const resp = await request("/api/health", {}, 2_000);
      if (resp.ok) return;
      lastErr = `HTTP ${resp.status}`;
    } catch (err) {
      lastErr = err;
    }
    await sleep(25);
  }
  throw new Error(`Daemon health timed out: ${String(lastErr)}`);
}

// Wait for wsServer to finish built-in plugin load (503 at start).
async function connectDirect(timeoutMs = 25_000) {
  const deadline = Date.now() + timeoutMs;
  let lastErr;
  while (Date.now() < deadline) {
    const client = new DaemonClient({
      url: "ws://[::1]:6767/ws",
      clientId: "paseo-rpc-probe",
      password: PASSWORD,
      connectTimeoutMs: 5_000,
      reconnect: { enabled: false },
    });
    try {
      await client.connect();
      return client;
    } catch (err) {
      await client.close().catch(() => {});
      if (err instanceof DaemonAuthenticationError) throw err;
      lastErr = err;
      await sleep(25);
    }
  }
  throw new Error(`Direct connect timed out: ${String(lastErr)}`);
}

// Verify HTTP auth, CORS allowlist, and nginx web UI proxy while the
// daemon finishes loading built-in plugins.
async function assertHttpAndNginx() {
  const [unauth, authed, badCors, goodCors, webUi] = await Promise.all([
    request("/api/status"),
    request("/api/status", {
      headers: { Authorization: `Bearer ${PASSWORD}` },
    }),
    request("/api/health", { headers: { Origin: "https://app.paseo.sh" } }),
    request("/api/health", { headers: { Origin: "http://paseo.test" } }),
    request("http://paseo.test/"),
  ]);

  assert.equal(unauth.status, 401);
  assert.equal(authed.status, 200);
  const statusBody = await authed.json();
  assert.equal(statusBody.status, "server_info");
  assert.equal(statusBody.passwordConfigured, true);
  assert.equal(statusBody.passwordManagedByEnv, true);

  // Only the env-provided web UI origin may make CORS requests.
  assert.equal(badCors.status, 200);
  assert.equal(
    badCors.headers.get("access-control-allow-origin"),
    null,
  );
  assert.equal(goodCors.status, 200);
  assert.equal(
    goodCors.headers.get("access-control-allow-origin"),
    "http://paseo.test",
  );

  assert.equal(webUi.status, 200);
  const html = await webUi.text();
  assert.match(html, /<html/i);
}

// Exercise the packaged CLI wrapper, CLI PASEO_PASSWORD_FILE patch, and
// valid-password Noise NK relay auth in a single CLI invocation.
async function assertCliRelayAuth(pairingUrl) {
  const env = { ...process.env, PASEO_PASSWORD_FILE: PASSWORD_FILE };
  delete env.PASEO_PASSWORD;
  const { stdout } = await execFileAsync(
    PASEO_BIN,
    ["ls", "--host", pairingUrl, "--json"],
    { env, timeout: 15_000 },
  );
  JSON.parse(stdout);
}

// Verify relay client auth rejects missing/wrong passwords. Retries
// transient connect failures while relay-control finishes attaching.
async function assertRelayAuthRejected(
  pairingUrl,
  password,
  expectedReason,
  timeoutMs = 15_000,
) {
  const deadline = Date.now() + timeoutMs;
  let lastErr;
  while (Date.now() < deadline) {
    const relayClient = createHostClient(pairingUrl, {
      clientId: `relay-reject-${expectedReason}`,
      ...(password !== undefined ? { password } : {}),
      connectTimeoutMs: 5_000,
      reconnect: { enabled: false },
    });
    try {
      await relayClient.connect();
    } catch (err) {
      await relayClient.close().catch(() => {});
      if (err instanceof DaemonAuthenticationError) {
        assert.equal(err.reason, expectedReason);
        return;
      }
      lastErr = err;
      await sleep(25);
      continue;
    }
    await relayClient.close().catch(() => {});
    throw new Error(
      `Relay client admitted (expected ${expectedReason})`,
    );
  }
  throw new Error(
    `Relay auth reject timeout (${expectedReason}): ${String(lastErr)}`,
  );
}

// Check the complete catalog and independently pin the excluded IDs.
async function assertBuiltinsLoaded(client) {
  const catalog = await client.getPluginCatalog();
  // Builtins run independently of the global plugin switch.
  for (const id of [
    "cloudflared-tunnel", "tailscale-funnel", "omp-usage-source",
  ]) {
    assert.ok(!catalog.some((plugin) => plugin.id === id), id);
  }
  assert.deepEqual(
    catalog.map(({ id }) => id).sort(),
    [...builtinPlugins].sort(),
  );
}

// Exercise source installs and both registry RPCs.
async function assertPluginInstallsDisabled(client) {
  await Promise.all([
    assert.rejects(
      () => client.installPluginSource({ source: "npm:left-pad" }),
      /Managed plugin installs are disabled/,
    ),
    assert.rejects(
      () => client.listPluginRegistry(),
      /Managed plugin installs are disabled/,
    ),
    assert.rejects(
      () => client.getRegistryPlugin("acme/example"),
      /Managed plugin installs are disabled/,
    ),
  ]);
}

// File auth must survive config reloads and live password edits.
async function assertManagedPassword(client) {
  await client.reloadDaemonConfig();
  for (const password of [null, "changed-password"]) {
    await assert.rejects(
      () => client.setDaemonPassword({
        currentPassword: PASSWORD, password,
      }),
      { code: "managed_by_env" },
    );
  }
  const resp = await request("/api/status");
  assert.equal(resp.status, 401);
}

// Check the server even when our client hides unsupported actions.
async function assertSharingDisabled(client) {
  const features = client.getLastServerInfoMessage().features;
  for (const key of [
    "mcpServer", "mcpServerOAuth", "tunnelProviders",
    "workspaceScriptTunnels", "networkTunnel", "routedNetworkTunnel",
  ]) {
    assert.notEqual(features[key], true, key);
  }
  await assert.rejects(
    () => client.sendNamespacedCorrelatedSessionRequest({
      message: { type: "network.tunnel.create_ticket.request" },
      timeout: 5_000,
    }),
    /Network tunnel is not available/,
  );
  // Stale config must not activate pre-auth external MCP/OAuth routes.
  for (const path of ["/mcp", "/mcp/agents", "/oauth/register"]) {
    const resp = await request(path, { method: "POST" }, 5_000);
    assert.equal(resp.status, 404, path);
  }
}

// Keep inspection available while blocking provider self-updates.
async function assertProviderUpdatesDisabled(client) {
  const [inspect, check, update] = await Promise.all([
    client.inspectProviderInstallation("claude"),
    client.checkProviderUpdates("claude"),
    client.updateProvider("claude"),
  ]);
  assert.equal(inspect.error, null);
  assert.equal(inspect.installation?.canUpdate, undefined);
  assert.equal(check.error, null);
  assert.equal(check.updateCheck, null);
  assert.equal(update.update, null);
  assert.match(update.error ?? "", /Provider updates are disabled/);
}

// The env probe records both shell environments and exits before ACP init.
async function spawnAgentEnvProbe(client) {
  const project = await client.openProject("/tmp/paseo-agent-env");
  assert.ok(
    !project.error && project.workspace,
    `openProject failed: ${project.error}`,
  );
  await assert.rejects(
    () =>
      client.createAgent({
        provider: "env-probe",
        cwd: "/tmp/paseo-agent-env",
        workspaceId: project.workspace.id,
        initialPrompt: "env-probe",
      }),
    /exited before initialization/i,
  );
  await waitForFile("/tmp/paseo-agent-env/login-env");
}

// Single workspace terminal covering PTY I/O, capture, env inheritance,
// and a detached child left alive for the daemon stop cgroup check.
async function runTerminalProbe(client) {
  const cwd = "/tmp/paseo-terminal-test";
  const project = await client.openProject(cwd);
  assert.ok(
    !project.error && project.workspace,
    `openProject failed: ${project.error}`,
  );
  const created = await client.createTerminal(
    cwd,
    "vm-terminal",
    undefined,
    { workspaceId: project.workspace.id },
  );
  assert.ok(
    !created.error && created.terminal,
    `createTerminal failed: ${created.error}`,
  );
  assert.equal(created.terminal.name, "vm-terminal");
  assert.equal(created.terminal.cwd, cwd);

  const cmd =
    "env > terminal-env.tmp && mv terminal-env.tmp terminal-env && " +
    "(nohup sleep 600 >/dev/null 2>&1 & echo $! > child-pid) && " +
    "echo $$ > shell-pid && " +
    "echo paseo-terminal-output-ok && " +
    "echo ok > terminal-ready\r";
  client.sendTerminalInput(created.terminal.id, {
    type: "input",
    data: cmd,
  });
  await waitForFile(`${cwd}/terminal-ready`);

  const deadline = Date.now() + 10_000;
  let lastLines = [];
  while (Date.now() < deadline) {
    const captured = await client.captureTerminal(created.terminal.id, {
      start: 0,
      stripAnsi: true,
    });
    lastLines = captured.lines;
    if (lastLines.includes("paseo-terminal-output-ok")) return;
    await sleep(20);
  }
  throw new Error(
    `Terminal capture missing marker: ${JSON.stringify(lastLines)}`,
  );
}

// Check password policy before sharing the session across independent probes.
async function runWsChecks() {
  const client = await connectDirect();
  try {
    await assertManagedPassword(client);
    const pairing = await client.getDaemonPairingOffer();
    assert.equal(pairing.relayEnabled, true);
    assert.ok(
      typeof pairing.url === "string" &&
        pairing.url.startsWith("http://paseo.test/#offer="),
      `unexpected pairing url: ${pairing.url}`,
    );
    // Offers pin clients to replay-protected (Noise NK) relay sessions.
    const rawOffer = pairing.url.split("#offer=", 2)[1];
    const offer = JSON.parse(
      Buffer.from(rawOffer, "base64url").toString("utf8"),
    );
    assert.equal(offer.minimumSecurityMode, "protected");

    // Gate the single-shot CLI call on `password_required` so
    // relay-control is guaranteed attached before the CLI connects.
    const relayReadyAndCli = assertRelayAuthRejected(
      pairing.url,
      undefined,
      "password_required",
    ).then(() => assertCliRelayAuth(pairing.url));

    await Promise.all([
      assertSharingDisabled(client),
      assert.rejects(
        () => client.getHubStatus(),
        /Hub relationship management is unavailable/,
      ),
      assertBuiltinsLoaded(client),
      assertPluginInstallsDisabled(client),
      assertProviderUpdatesDisabled(client),
      spawnAgentEnvProbe(client),
      runTerminalProbe(client),
      assertRelayAuthRejected(
        pairing.url,
        "wrong-password",
        "incorrect_password",
      ),
      relayReadyAndCli,
    ]);
  } finally {
    await client.close();
  }
}

await waitForHealth();

// Overlap HTTP/CORS/nginx checks w/ built-in plugin load + WS checks.
await Promise.all([assertHttpAndNginx(), runWsChecks()]);
