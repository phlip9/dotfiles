---
name: tighten-prose
description: >-
  Use when asked to edit, tighten, or polish prose in a doc, README, ticket,
  message, post, or skill.
---

# Tighten prose

Every rule below serves one goal: minimize the total cognitive effort required
for readers to understand a given text.

By default, agents save writing effort at future readers' expense; since
artifacts are read far more often than written, this is a false economy. This
skill biases toward saving readers effort.

AIs often leave phrases for the reader to complete, write sentences without a
verb, make up ad-hoc terms, use analogies, state conclusions before reasons,
and join clauses with dashes and colons in place of clearer connectives. This
skill aims to correct these bad habits.

Assume your audience is a competent reader, who knows the field but not this
subject, who has nothing but the text. Always hold the intended audience in
mind while editing.

The sections below were originally written for code comments, so the word
"comment" recurs below and many examples are in Rust. However, the rules apply
to any prose.


## Guidelines

### Write for the future reader

Write Comments and docs assuming that future readers don't have access to the
context in our current chat session. For example, a bug fix which was a major
achievement for us is completely irrelevant to a future reader who lives in a
world where the bug no longer exists and poses no threat. The fixed bug is only
worth documenting if the bug could plausibly be reintroduced without such a
warning. Judge what's worth documenting based on the future reader's standards,
not our own.

Comments and docs should be written from the vantage point of a future reader,
for whom our changes are already history. For example, if we are leaving behind
cruft (such as a redirect from an old URL), documentation should focus on why
the cruft must continue to be kept, rather than our original justification for
the change that introduced the cruft (e.g. "/pricing is a better and simpler
URL than /fees-and-pricing"), unless that justification is still relevant to
the future reader. Such justifications belong in commit details or the
changelog, not in permanent documentation.


### Tighten clause by clause

Tighten clause by clause, cutting rather than rewording. If the code below or
another clause shows that A implies B, state A and cut B. Rewrites must still
preserve meaning. For example, "attempts to cooperatively close" does not mean
"cooperatively closes", and "a completed sweep" does not mean "a sweep".


### Spell out elided phrases and stand-ins

When the reader must fetch words from elsewhere to resolve a clause, write
those words out. This rule covers auxiliaries with no main verb ("once they
are", "retry if it does", "unless `budget_limit` is"), a possessive with no
noun ("its `lsp_payment` row's" for "the status of its `lsp_payment` row"), a
preposition left at the end of a clause ("which the user can change the limit
of"), and a stand-in for a phrase ("do so", "that way", "the same", "this
one"). Writing the words out makes the clause longer, and other rules here
favor the shorter wording. This rule outranks the other rules, so write the
words out.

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

A pronoun such as "it", "its" or "them" that stands for a thing makes the reader
look back for the noun. So repeat the noun, or rewrite the sentence so that
neither is needed. The one exception is a pronoun that stands for the subject
of the previous clause in the same sentence. In that position a reader expects
the pronoun to stand for that subject, and a repeated noun is jarring. So such
a pronoun may stay if no noun in between fits, as in "GDrive offers rollback
protection, so it is the primary source of truth". When unsure, repeat the
noun. A pronoun for a person, such as "they" for the reader, may stay when the
person's noun is in the same sentence or the sentence before, and no other noun
there fits.


### Don't let a comma stand in for a verb

AIs often write sentences as a noun phrase, a comma, and a modifier, with
no verb. Write the verb. A modifier after a comma is fine in a sentence that
has a verb, as in "Returns the payments, sorted by creation time."

**Old text**:
```
Four examples, in order.
```
**Suggested**:
```
The four examples below are in order.
```


### Use plain language

**Use only standard terminology, simpler terms preferred.** The point of
technical writing is to explain without ambiguity. A term is standard when
everyone who reads it arrives at the same precise meaning, ideally even without
context. We see common words in context all the time, so common words are
standard by convention; rarer terms of art like "CSPRNG" are standard by
industry definition. A made-up term like "tick-granular" is neither, so each
reader must guess its meaning from the surrounding context, and different
readers may guess differently. Thus, use standard terms. In practice standard
terms are usually the simplest words for the thing: not "renewers" but the tasks
that renew, not "tick-granular" but only checked once per tick, not "dispatch"
but send, not "intervening" but in between.

**Say the thing directly, not through an analogy.** An analogy makes the reader
understand a second thing and then map the second thing onto the subject, so an
analogy costs more than a direct statement. A single word can be a subtle
analogy that anthropomorphizes a thing, as when a button "says", a mark "tells"
the person something, or a cursor "promises". Such a word is often a verb of
speech, thought or will, and the word is an analogy even in a common phrase. So
state what the thing literally is or does. Analogies are common in AI writing,
so treat each analogy as a candidate for replacement.

**Old comment**:
```rust
// Treat the server's index as the high-water mark: once it rises above
// ours, everything we cached sits below the waterline, so drain the cache.
```
**Suggested**:
```rust
// Clear the cache if the server's latest update is ahead of ours.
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


### Write comments as forward chains of reasoning

When a comment states a claim before the justification, the reader must
remember the claim without yet knowing why the claim holds, and then re-read
the comment backwards to check the logic. Thus, order the sentences so that
every sentence is fully motivated by earlier sentences. Set up the situation,
walk through what can happen, and state the rule or mechanism last, as the
conclusion. A comment long enough to have structure should read as a
derivation, not as a conclusion followed by reasons.

These rules govern how to order a long comment, not whether to write a long
comment. Reader effort still comes first, so cut any justification or low-value
detail that a competent future reader doesn't need. If a forward-chain rewrite
grows a comment noticeably, that's a sign to reconsider whether the
justification is needed at all.

**Old comment** (conclusion first, justification backfilled):
```rust
// `GREATEST` keeps the expiry monotonic, since a renewal that stalled
// server-side can commit after a faster retry and would otherwise
// overwrite the newer expiry with an older one.
```
**Suggested** (the hazard first, the mechanism as the conclusion):
```rust
// A renewal that stalled server-side can commit after a faster retry,
// overwriting the newer expiry with an older one. `GREATEST` prevents
// this by keeping the expiry monotonic.
```

**Prose is not the only chain.** In a sequence of steps, case split, or
lifecycle, each item depends on the items before. Here the list layout _is the
logic_; flattening the list into prose hides the structure. Carry such content
as a list, with prose supplying the premises and conclusions around the core
list items:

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
sentence, mark the relationship explicitly with a connective ("so", "thus",
"however", "instead", "otherwise", ...) or a phrase that points back ("this",
"in this case", "by then", ...). A bare sentence is reserved for two roles: (1)
introducing a new premise, which is not inferred, so a connective would falsely
present the premise as inferred; and (2) stating a conclusion that the earlier
sentences already imply, where a connective adds nothing.

An example where every step is marked and both bare roles appear:
```rust
// Google and Lexe have valid but non-matching files. This could happen if
// persistence partially failed, updating one copy but not the other. GDrive
// offers rollback protection, so it is the primary source of truth. We'll
// update Lexe with Google's version.
```

**Marks must point forward.** Pick the connective that matches the true
relationship, preferring forms that continue the chain over forms that
backfill the chain:

- Consequence: ", so ..." / "Thus, ..." / ", which ..."
- Contrast, or substitution after a rejected action: ", but ..." /
  "however, ..." / "Instead, ..."
- Requirement: justify with what goes wrong when violated (", otherwise
  ...") rather than a "because" that has to describe the hypothetical.
- Reason (", since ..." / ", because ...") points backwards. Restructure
  the sentence into a forward chain instead.

**Old comment** (backwards "since" delays the justification):
```rust
// Skip the release if any meganode is still running (hung shutdown), since
// releasing would let the backend grant our users to another runner while the
// hung meganodes may still be running their usernodes.
```
**Suggested** (the hazard first, the rule last):
```rust
// If a meganode hung during shutdown, its usernodes may still be running, and
// releasing our lease would let the backend grant those same users to another
// runner. So if any meganode is still running, skip the release and let the
// lease expire.
```

**Don't splice the chain with punctuation.** An em-dash, colon, semicolon, or
parenthesis that joins two clauses leaves their true relationship unstated, so
the reader must infer the connective the writer skipped. Heavy use of these
splices is a sign the writing has not been worked through. Rewrite nearly all
such splices with the connective spelled out, per the table above. Exceptions:
a colon is fine when attaching a label rather than joining two claims, as in
`// Hot: ...` or `/// Default env: ...`. A semicolon is fine between parallel
statements, like two cases described side by side.

**Old comment** (a colon in place of a causal link):
```rust
// Report our initial capacity immediately: acquisition (re)seeded the backend
// with an empty report.
```
**Suggested** (the cause first, the instruction follows):
```rust
// Acquisition (re)seeded the backend with an empty report, so report our
// initial capacity immediately.
```

**Separate facts that aren't inferred.** The converse also holds, so don't
chain two facts when neither follows from the other. "The latest update read so
far, `None` while the wallet has no payments" joins a definition and a special
case; "Starts the cursor at `latest_update`, so polls only read updates after
it" presents a parallel fact as a consequence. Give each such fact a separate
sentence. In a short doc comment, each sentence may go on a separate line.

A parenthetical that contains a premise or the substance of a claim forces the
reader to leave the chain, read the aside, and return to the chain. Instead,
write the parenthetical's content as a full clause in the main line, or drop
the parenthetical.

**Old comment** (premise is hidden in an aside):
```rust
// We expect exactly one HTLC per side; only trampoline forwards (which we
// don't route) have more than one.
```
**Suggested** (premise is carried in the main line):
```rust
// Only trampoline forwards have more than one HTLC per side; since we don't
// route trampoline forwards, we expect exactly one HTLC on each side.
```
