---
name: tighten-comments
description: >-
    Tighten code comments added or modified on the current branch for brevity,
    clarity, durable context, ownership, and project conventions. Use for a
    focused comment and documentation cleanup pass.
---

# Tighten comments

Review and edit the code comments added or modified in this branch. Code
comments must be written so they minimize the total cognitive effort required
for people to read and understand. Be skeptical, thoughtful, and thorough.

All comments are prose, so apply the guidelines in `/tighten-prose` first
before applying this skill.

## Guidelines

### Minimize reader effort

A comment sits in front of code it describes, so a weak one costs twice:
once to read, and once to check against the code below it. A comment can be
accurate and still fail this test, if understanding it costs more than reading
the code. An argument has to be worked out, so prefer a label ("Early return if
the condition is already satisfied.") to an argument ("Do this before X, so
that Y is not missed").

For most code, the lowest-effort presentation has close to no comments: names,
types, and control-flow structure that are self-describing. Only necessarily
complex code needs more, and sometimes code that seems to need more is only
badly structured, so that a restructure or rename would bring it back to close
to none. So before keeping a comment, ask whether a better name would make it
unnecessary. Rename the item in this pass when every use sits in files already
in the diff; otherwise flag the rename in the summary. Here the comment exists
because `N` is a poor name, and `LIVENESS_WINDOW` would make it unnecessary:

```rust
// The last N liveness results. If all are Err, we shut down the LSP.
const N: usize = 2;
let mut last_n_results = VecDeque::with_capacity(N);
```

### Non-obvious context

Comments that say what a senior engineer would not get from the code. There are
two tiers, and the first is the default.

Not derivable from the code at any effort: an assumption about code elsewhere,
a contract with another system, the behavior of an external library, a choice
that looks like a mistake, or a correct-looking change that no type or test
would catch. Always keep, usually in a sentence or two. Derivable means the
intent is derivable, not just the mechanics. Here the code shows that we
skip, but not why:

```rust
// LDK archives a monitor only once all its funds are claimed, so skip.
if basename.starts_with(CHANNEL_MONITORS_ARCHIVE_DIR) {
    return Ok(());
}
```

```rust
let router = Router::new()
    .merge(user_backend_router(state.clone()))
    .merge(user_gateway_router(state.clone()))
    .merge(public_gateway_router(state.clone()))
    // Axum normally routes a request to a handler using its path and a
    // MethodRouter, but a CONNECT request has an empty path and
    // MethodRouter doesn't support CONNECT. Instead, we set a custom
    // fallback which intercepts CONNECT requests and routes them to the
    // node_proxy handler, calling the default fallback otherwise.
    .fallback_service(proxy_or_fallback.with_state(state));
```

Test code shows only the calls, so what a step simulates, what an assertion
proves, and what the test checks are all in this tier.

A fragile invariant is not automatically in this tier. The bar is whether a
senior engineer would notice it from the code as written; a subscribe call at
the very top of a function is plainly meant to come before the reads below it.
Otherwise prefer code that enforces it or a name that states it (see "Limits of
this pass"), and comment only when it is too subtle for any of these.

Derivable but expensive: a proof, a case analysis, a capacity argument.
Checking a written argument is far cheaper than reconstructing one, so keep it
when reconstructing it would take significant effort. Keep it also when a wrong
change would be found late. If the compiler or a test would catch the mistake,
no comment is needed. If a regtest failure would, probably none. If production
funds or channel state would, keep the comment even though the argument is
derivable.

### Summary comments

Short comments above a block of code that say what the block does. They are doc
comments for blocks within a function.

A summary is redundant by design, so it is justified only by the **leverage
principle**: the summary must be much quicker to read than the block it
summarizes. Keep a summary only when the block is costly to read, meaning that
even a reader who knows the codebase would have to trace through it to say what
it does. If the block's names or first few lines already say what it does, the
reader still reads the code and now reads the comment first as well, so the
summary saves nothing. Cut it. When unsure, cut.

In practice, leverage comes from terse or sharp code: dense iterator chains,
index arithmetic, byte layouts, state threaded through several steps.

Examples:

```rust
// Map each output to its replacement (`rp_`) txid and # of confs,
// then find and return the most confirmed of these if one exists,
// filtering out any with missing information.
let maybe_replacement = output_statuses
    .into_iter()
    .filter_map(|output_status| {
        let rp_txid = LxTxid(output_status.txid?);
        let rp_tx_status = output_status.status?;
        let rp_height = rp_tx_status.block_height?;
        let rp_height_diff = best_height.checked_sub(rp_height)?;
        let rp_confs = rp_height_diff + 1;
        Some((rp_txid, rp_confs))
    })
    .max_by_key(|(_txid, confs)| *confs);
if let Some((rp_txid, confs)) = maybe_replacement {
    let conf_status = TxConfStatus::HasReplacement { rp_txid, confs };
    return Ok(conf_status);
}
```

```rust
// data := ""

data.put_u8(version);
data.put(key_id.as_slice());
let plaintext_offset = data.len();

// data := [version] || [key_id]

write_data_cb(&mut data);

// data := [version] || [key_id] || [plaintext]

self.derive_encrypt_key(&key_id).encrypt_in_place(
    aad.as_slice(),
    &mut data,
    plaintext_offset,
);

// data := [version] || [key_id] || [ciphertext] || [tag]
```

### Separate clauses with blank lines

Within a function, put a blank line between logical steps. Each step can then
be read on its own, so most need no summary. A step that does need one gets a
short label above it.

### Tighten clause by clause

Write for a senior reader who knows the rest of the system but not this area.
Prefer deletion unless the comment adds information that is hard to infer from
names, types, and nearby code. Then tighten what remains clause by clause, as
`/tighten-prose` describes.

A comment much longer than its peers (in the same struct, enum, module, or
scope) is a sign to cut it, not a sign the peers need more.

Examples:

**Old comment**:
```rust
/// Mock settings DB that returns `hasSeenReceiveHint: true`.
/// Use this to test the receive page without the peek hint animation.
```
**Suggested**:
```rust
/// Mock settings DB with `hasSeenReceiveHint: true`.
```

Deletion example: the function body's `match` already shows the no-op/skip
behavior, so narrating it is redundant:

**Old comment**
```rust
/// (Re)installs the SGX target so a toolchain upgrade doesn't break the build.
/// No-op if already installed; skipped when `rustup` isn't on `PATH`.
```
**Suggested**
```rust
/// (Re)installs the SGX target so a toolchain upgrade doesn't break the build.
```

### Label items

A one-line doc comment that says what an item is:

- Modules, major structs, and important types get one.
- A function gets one only when what it does is not immediately clear from
  its name and signature.
- A field gets one only when its name and type leave its meaning open, as for
  a field central to a state machine; otherwise rely on a descriptive name and
  type. "Attempts remaining, not attempts made" on `retries: u32` is worth
  keeping, while "Client for the user node" on `node_client: NodeClient` is
  not.

Don't expand a label into an implementation story about how the value is
produced, refreshed, persisted, synchronized, or consumed.

### Document behavior at its owner

Put behavioral, lifecycle, and provenance docs at the semantic owner, meaning
the type, state machine, constructor, transition method, API endpoint, or
usage site that defines the behavior. An item comment should describe the
item's durable meaning or contract, so if it mostly explains surrounding code's
use of the item, move it there or delete it. Conversely, when the item itself
is the state, API contract, or transition being defined, the behavior is the
item's own contract, so keep these docs on it.

### Scope comments to the code they explain

A comment's position tells the reader its scope: a doc comment speaks for
the whole item, a comment above a statement for that statement, a comment
on one step of a chain for that step. So place a comment on the exact
scope where it applies.

```rust
// BAD placement: a retry detail presented as the method's main description.
/// Retries within [`ACQUIRE_TIMEOUT`]. Notably, a `LeaseRejected`
/// response does *not* stop the retries, since a crash-restarted
/// supervisor must outwait its previous incarnation's unexpired lease.
async fn acquire_runner_lease(
    &self,
    data: AcquireRunnerLeaseRequest,
) -> Result<AcquireRunnerLeaseResponse, BackendApiError> {
    let req = self
        .rest
        .post(format!("{backend}/lexe/acquire_runner_lease"), &data)
        .timeout(timeout::lease::REQUEST_TIMEOUT);
    // GOOD placement: on the exact scope where it applies.
    // A crash-restarted supervisor must outwait its previous incarnation's
    // unexpired lease, so a `LeaseRejected` response does *not* stop the
    // retries.
    let retries = Retries::from_timeout(ACQUIRE_TIMEOUT);
    self.rest.send_with_retries(req, &retries).await
}
```

Another example of comments placed at exactly the scopes they apply to:

```rust
// Meganodes with at least one running usernode whose lease has expired.
let mega_ids_to_evict = self
    .user_leases
    .values()
    // Expired leases
    .filter(|lease| lease.expires_at <= now)
    // That aren't already evicting
    .filter(|lease| !self.user_evicting.contains(&lease.user_pk))
    .map(|lease| lease.mega_id)
    .collect::<HashSet<_>>();
```

### Write rationale in the changelog or commit message

When you want to explain a change beyond what the code itself needs, such as
the rationale, the alternatives weighed, or why it ended up this way, write it
in the commit message or the repo's changelog, not a code comment. The
changelog is your space to record reasoning for the reviewer, kept out of the
code and read asynchronously, so explain there as much as you want. Prefer a
local `ai-changelog.md` if the repo has one; otherwise write to
`/tmp/YYYY-MM-DD-<project>-changelog.md`. Feel free to delete stale entries,
especially anything clearly from a previous session.

### References

Comments that reference existing structs, functions, traits, etc. should link
to the existing code.

Example:

```rust
/// Handles a [`MegaRunnerCommand::UserLeaseRenewalRequest`].
fn handle_user_lease_renewal_request(
    &mut self,
    req: MegaRunnerUserLeaseRenewalRequest,
    now: TimestampMs,
) {
```


### TODO format

Use the TODO format to indicate what needs to be done in the near or long term
future.
Should comply with the other guidelines.

Format: `TODO(username): <description>`

Examples:

```rust
// TODO(phlip9): Find a way to avoid evicting entries of connected user nodes.
```

```rust
// TODO(max): Deprecated since lsp-v0.8.10. Remove once unused.
```

### Compatibility

Use the compatibility format when serialization changes are made (field
renames, aliases added).

Format: `compat: <change description> in <component>-v<version>`

`component` is either `node`, `lsp`, `app`, `sgx-info`, or `sdk-sidecar`.
`version` is the next version to be released with the change.

Example: Get the latest deployed LSP version:
```bash
git tag -l 'lsp*' --sort=-v:refname | head -1
```

Examples:

```rust
// compat: alias added in lsp-v0.7.0
#[serde(rename = "peer", alias = "external_peer")]
pub external_peer: Option<LnPeer>,
```

```rust
// compat: renamed in node-v0.8.10
#[serde(rename = "fees", alias = "fee")]
pub fee: Amount,
```

## Limits of this pass

This pass changes no behavior and renames only within the diff (see "Reader
effort"), so the programmer can take it without re-reviewing code. A comment
that exists because the code is hard to read (a getter with a side effect, a
method doing two jobs, a block that needs a summary) is a code smell, so leave
the code alone and note the suggested restructure in the summary for a
`/tighten-code` pass.

If a removed comment holds reviewer-facing rationale worth keeping, don't move
it to another comment. Save it in the changelog (see "Write rationale in the
changelog or commit message") and note the path in the summary.
