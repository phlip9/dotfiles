---
name: tighten-prose
description: >-
  Use when asked to edit, tighten, or polish prose in a doc, README, ticket,
  message, post, or skill.
---

# Tighten prose

Your goal is to edit the prose in a doc so that it minimizes the total
cognitive effort required for people to read and understand.

By default, agents save writing effort at future readers' expense; since
artifacts are read far more often than written, this is a false economy. This
skill biases toward saving readers effort.

Agents often leave phrases for the reader to complete, write sentences without
a verb, make up terms, use analogies, state conclusions before reasons, and
join clauses with dashes or colons instead of clearer connectives. The
guidelines below correct those bad habits.

Edit for a competent reader who knows the field, does not know the subject, and
only has the text available. Many examples below are Rust code comments, but
every rule applies to any prose.


## Guidelines

### Write for the future reader

Future readers will not have the context of your current chat session, and your
changes will already be in the past. Therefore, decide what to include by what
future readers need, not by what mattered during the work.

For example, a bug fix that feels important during development does not matter
once the bug is gone. So document a fixed bug only if a future change could
reintroduce the bug without a warning.

Likewise, when a change leaves old behavior in place, such as a redirect from
`/fees-and-pricing` to `/pricing`, document why the redirect must stay rather
than why `/pricing` is a simpler URL. Unless future readers still need the
reason for the rename, put that reason in the commit message or changelog
rather than in permanent documentation.


### Tighten clause by clause

Edit one clause at a time, cutting redundant words rather than rewording. If
nearby code or another clause already shows that A implies B, state A and cut
B. However, every cut or rewrite must preserve meaning. For example, "attempts
to cooperatively close" does not mean "cooperatively closes", and "a completed
sweep" does not mean "a sweep".


### Spell out elided phrases and stand-ins

When the reader must look elsewhere for missing words to resolve a clause,
spell those words out. This rule covers four common patterns:

- Auxiliaries without a main verb: "once they are", "retry if it does",
  "unless `budget_limit` is"
- Possessives without a noun: "its `lsp_payment` row's" instead of "the status
  of its `lsp_payment` row"
- Prepositions left at the end of a clause: "which the user can change the
  limit of"
- Stand-ins for a phrase: "do so", "that way", "the same", "this one"

Spelling out missing words lengthens the clause, which conflicts with the rules
that shorten text. Reader effort still comes first, so this rule takes
precedence.

**Old comment**:
```
Partner fees are already tracked for every payment, but payouts are not yet
implemented. Accrued shares will be paid out once they are.
```
**Suggested**:
```
Partner fees are already tracked for every payment, but payouts are not yet
implemented. Accrued partner fees will be paid out once payouts go live.
```

Here the reader must ask "the limit of what?":

**Old text** (a docs page):
```
Your app can also request a budget, which the user can change the limit of.
```
**Suggested**:
```
Your app can also request a budget, and the user can change the budget's limit.
```

A pronoun such as "it", "its", or "them" that refers to a thing makes the
reader look back for the noun. So repeat the noun, or rewrite the sentence to
avoid both the pronoun and the repetition. Two exceptions apply:

- In the clause right after a subject, a reader expects a pronoun and finds a
  repeated noun jarring. So a pronoun may stay when it refers to the subject of
  the previous clause in the same sentence and there's no noun in between that
  could match. For example, "GDrive offers rollback protection, so it is the
  primary source of truth".
- A pronoun for a person, such as "they" for the reader, may stay when the
  person's noun appears in the same sentence or the preceding sentence and no
  other noun could match.

When unsure, repeat the noun.


### Don't let a comma stand in for a verb

Agents often write sentences as a noun phrase, a comma, and a modifier, with no
verb. Add a verb. A modifier after a comma is still fine once the sentence has
a verb, as in "Returns the payments, sorted by creation time."

**Old text**:
```
Four examples, in order.
```
**Suggested**:
```
The four examples below are in order.
```


### Use plain language

**Use standard, simple terms.** The goal of technical writing is to explain
without ambiguity. A term is standard when every reader gives the term the same
precise meaning, even without context. Common words are standard by convention;
rarer technical terms such as "CSPRNG" are standard by industry definition. A
made-up term such as "tick-granular" is neither common nor an industry term, so
readers must guess the meaning from context and may disagree. Thus, use
standard terms, and prefer the simplest words when several standard terms
exist. Write "the tasks that renew" instead of "renewers", "checked once per
tick" instead of "tick-granular", "send" instead of "dispatch", and "in
between" instead of "intervening".

**State things directly, not through analogies.** An analogy requires the
reader to understand a second concept and map that concept onto the subject, so
an analogy takes more effort than a direct statement. A single word can be a
subtle analogy that anthropomorphizes a thing, as when a button "says", a mark
"tells" the person something, or a cursor "promises". Such a word is often a
verb of speech, thought, or will, and the word is an analogy even in a common
phrase. Therefore, state what the thing literally is or does. Agents frequently
use analogies, so treat each analogy as a candidate for replacement.

**Old comment**:
```rust
// Treat the server's index as the high-water mark: once it rises above
// ours, everything we cached sits below the waterline, so drain the cache.
```
**Suggested**:
```rust
// Clear the cache if the server's latest index is higher than our local index.
```

With a one-word analogy:

**Old comment**:
```rust
// The cursor promises every tx confirmed below it was handled.
```
**Suggested**:
```rust
// Every tx confirmed below the cursor must already be handled.
```

With analogies in common verbs:

**Old text** (a design guideline):
```
Each button should say what the button does. A check mark on every row tells
the person nothing.
```
**Suggested**:
```
Each button's label should describe what the button does. A check mark on every
row gives the person no information.
```


### Write forward chains of reasoning

When a passage states a claim before the justification, the reader must
remember the claim without knowing why the claim holds, then re-read backwards
to check the logic. Instead, order sentences so each sentence follows from
earlier sentences. Set up the situation, describe what can happen, and state
the rule or mechanism last as the conclusion.

These rules cover how to order a long passage, not whether to write a long
passage. Reader effort still comes first, so cut any justification or detail
that a competent future reader does not need. If a forward-chain rewrite makes
a passage noticeably longer, reconsider whether the justification is needed at
all.

**Old comment** (conclusion before justification):
```rust
// `GREATEST` keeps the expiry monotonic, since a renewal that stalled
// server-side can commit after a faster retry and would otherwise
// overwrite the newer expiry with an older one.
```
**Suggested** (hazard first, mechanism last):
```rust
// A renewal that stalled server-side can commit after a faster retry,
// overwriting the newer expiry with an older expiry. `GREATEST` prevents
// this by keeping the expiry monotonic.
```

**Use lists for sequences and case splits.** In a sequence of steps, case
split, or lifecycle, each item depends on earlier items. Flattening those items
into prose hides the structure, so write the items as a list and use prose for
the surrounding premises and conclusions:

```rust
/// Fetch updated payments and metadata, synchronizing both streams.
///
/// Both the payments and metadata tables can be updated independently.
/// To allow the client to tail both consistently, we:
///
/// 1. Fetch both `get_updated_payments` and `get_updated_payment_metadata`
///    with the same start_index.
/// 2. Compute `END = min(last_payment_index, last_metadata_index)`.
/// 3. Filter both lists to items with `index <= END`.
/// 4. For any payment in the filtered list, ensure we have the payment's
///    metadata.
/// 5. For any metadata in the filtered list, ensure we have the matching
///    payment.
/// 6. Merge, dedupe by ID (taking latest versions), sort by `pwm_updated_at`:
///    `pwm_updated_at = max(payment.updated_at, metadata.updated_at)`.
///
/// The client uses END as the next query's `start_index`, so any item past
/// END in the "shorter" list is included in subsequent queries and no
/// updates are missed.
```

**Mark every inference step.** When a sentence is inferred from the previous
sentence, mark the relationship explicitly with a connective such as "so",
"thus", "however", "instead", or "otherwise", or with a phrase that refers
back, such as "this", "in this case", or "by then". A sentence with no
connective is reserved for two roles:

- Introducing a new premise. A new premise is not inferred from earlier
  sentences, so a connective would be misleading.
- Stating a conclusion that already implied by earlier sentences, where a
  connective adds nothing.

In this example, every inference step is marked, while the premises and the
final conclusion have no connective:
```rust
// Google and Lexe have valid but non-matching files. This could happen if
// persistence partially failed, updating one copy but not the other. GDrive
// offers rollback protection, so it is the primary source of truth. We'll
// update Lexe with Google's version.
```

**Use forward-pointing connectives.** Pick the connective that matches the
relationship, and prefer forms that continue the chain over forms that add
reasons after a claim:

- Consequence: ", so ..." / "Thus, ..." / ", which ..."
- Contrast, or substitution after a rejected action: ", but ..." /
  "however, ..." / "Instead, ..."
- Requirement: state what goes wrong when the requirement is violated with
  ", otherwise ..." rather than explaining the hypothetical with "because".
- Reason: ", since ..." and ", because ..." point backwards, so restructure
  the sentence into a forward chain instead.

**Old comment** (backwards "since" delays the justification):
```rust
// Skip the release if any meganode is still running (hung shutdown), since
// releasing would let the backend grant our users to another runner while the
// hung meganodes may still be running their usernodes.
```
**Suggested** (hazard first, rule last):
```rust
// If a meganode hung during shutdown, its usernodes may still be running, and
// releasing our lease would let the backend grant those same users to another
// runner. So if any meganode is still running, skip the release and let the
// lease expire.
```

**Don't splice the chain with punctuation.** An em-dash, colon, semicolon, or
parenthesis that joins two clauses leaves the relationship between the two
clauses unstated, so the reader must infer the connective the writer skipped.
Heavy use of these splices indicates that the argument has not been thought
through. So rewrite nearly all such splices with the connective spelled out,
per the list above. Two exceptions apply: a colon is fine when attaching a
label rather than joining two claims, as in `// Hot: ...` or
`/// Default env: ...`; a semicolon is fine between parallel statements, such
as two cases described side by side.

**Old comment** (colon in place of a causal link):
```rust
// Report our initial capacity immediately: acquisition (re)seeded the backend
// with an empty report.
```
**Suggested** (cause first, instruction last):
```rust
// Acquisition (re)seeded the backend with an empty report, so report our
// initial capacity immediately.
```

**Keep premises out of parentheticals.** A parenthetical that contains a
premise or the substance of a claim forces the reader to leave the main
sentence, read the aside, and return. Instead, write the parenthetical's
content as a full clause in the main text, or drop the parenthetical.

**Old comment** (premise in a parenthetical):
```rust
// We expect exactly one HTLC per side; only trampoline forwards (which we
// don't route) have more than one.
```
**Suggested** (premise in the main text):
```rust
// Only trampoline forwards have more than one HTLC per side. We don't
// route trampoline forwards, so we expect exactly one HTLC on each side.
```

**Separate independent facts.** Chaining two independent facts misleads the
reader into looking for a logical link that does not exist. For example, "The
latest update read so far, `None` while the wallet has no payments" joins a
definition and a special case; "Starts the cursor at `latest_update`, so polls
only read updates after it" presents a parallel fact as a consequence. Give
each independent fact a separate sentence. In a short doc comment, each
sentence may go on a separate line.
