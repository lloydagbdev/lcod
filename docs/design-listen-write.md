# Letting an agent change a buffer: proposals

Status: design, written before the code (2026-11-21). Nothing here is built. `docs/design-listen.md` says what a peer
can read today; this says how a peer may change text without the editor ever doing something the user did not see and
choose. The one-line version: **an agent proposes, the user reviews a diff and accepts, and the editor applies the
change as one undo step that is marked as the agent's.** There is no op that edits directly.

## Why proposals, and not a write op

A write op that edits at once would make the listener a second keyboard. The things that make that wrong are the same
that made the read side careful: the agent may be prompt-injected, it may be wrong, it acts on a text that has moved
under it (the user keeps typing), and `fugon-mcp` is not a boundary (anything running as the user can speak the socket).
A proposal is data until the user accepts it. What the agent can do to a user who does not look is: fill the screen with
proposals, which is capped; nothing else. What it can do to one who looks and accepts is what the diff showed, and the
design makes the diff the whole truth.

## The words

- **Proposal**: a set of replacements to one buffer, from one session, waiting for the user. It has a number, a state,
  and the text it wants to replace (so it can be checked again at the moment of accepting).
- **Anchor**: a range of the buffer that follows the text as it is edited. A proposal's ranges are anchors, so the user
  may go on typing while it waits.
- **Author**: who made a change: the user (the default, as today) or a session of a peer, by number and name. A name is
  a label (`docs/design-listen.md`): it is shown, never trusted.
- **Review**: the screen where the user sees the diff of one proposal and accepts or rejects it.

## What an agent sends

The primary form is the one agents already use for editing files: **replace this exact text with that text.**

```
propose  {buffer, edits: [{old, new}...], summary?}      ->  {proposal, status: "pending", edits: n}
```

- `old` must occur **exactly once** in the buffer as it is when the proposal arrives. Not found is `not_found` (the
  agent read an old text: it reads again), more than once is `ambiguous` (it adds context to `old`). Each edit carries
  its own anchor, so there is no offset to get wrong and no version to match: the user's typing between the agent's read
  and its proposal does not make the proposal stale, only typing *inside the text it names* does.
- An insertion is a replacement that keeps its neighbours: `old` is a line that stays, `new` is that line with the
  addition. `old` is never empty (an empty range cannot be an anchor: the editor drops a decoration that is empty, see
  below).
- `edits` must not overlap one another. Up to `max_edits` per proposal (64), and the whole `old` plus `new` at most
  `max_proposal_bytes` (256 KiB): a change that big is not something a person reviews, and the agent is told so
  (`too_big`).
- `summary` is the agent's own words about it: untrusted text, length-limited (200 bytes), shown to the user labelled as
  what the agent says, never styled like the editor's own messages.

A second form, for a peer that has offsets (a formatter, a script):
`{buffer, base_version, ranges: [{start, end, new}...]}`. It is accepted only when `base_version` is the buffer's
version now (else `stale`), and then it is turned into the same thing: ranges, the text they cover, and the new text. It
needs no review UI of its own.

Other ops, all about the session's own proposals (a peer never sees another's):

| op | payload | answer |
| --- | --- | --- |
| `proposals` | `{status?}` | `{proposals: [{proposal, buffer, status, summary, edits, created}]}` |
| `withdraw` | `{proposal}` | `{}` while it is pending; `failed` `not_pending` after |

States: `pending` -> `accepted` | `rejected` | `conflicted` (the text it names changed) | `expired` (it waited past
`proposal_ttl`, 15 minutes) | `withdrawn`. The peer finds out through `events` (`proposal_accepted`,
`proposal_rejected`, `proposal_conflicted`, `proposal_expired`, each with the proposal number and, for an accepted one,
the buffer's new version) or by asking `proposals`. A buffer that is not shared (outside the root, a secret, ignored by
git) is `no_such_buffer`, as for every op.

## Grants

`session` answers `grants: [...]`. Today it is `["read"]`. A session of kind `agent` also gets `propose`; one of kind
`script` or `ui` does not (a script that wants to edit says it is an agent). The kind is the peer's own word, so this is
not a boundary: it is what keeps a well-behaved script from proposing by accident, and the **caps** below, which the
editor enforces whatever a peer says, are what bound a hostile one. Nothing grants applying: only the user does that, in
the editor.

Caps (named constants with their reasons, as everywhere): `max_pending_per_session` 8, `max_pending` 32,
`max_pending_bytes` 1 MiB over all of them, `proposal_ttl` 15 minutes. Past a cap, `propose` is `too_many` and says
which; a proposal that expires is told to its peer. A paused or dropped session (`Alt+K a d`) loses its pending
proposals.

## How a proposal is kept: anchors, not versions

The editor already keeps decorations (diagnostics, search matches) aligned with the text through every change:
`Buffer.mapDecorations` runs in `transact`, `undo` and `redo`, maps each range with `mapStart` and `mapEnd`, and **drops
a decoration that lies wholly inside text an edit replaced, or that has become empty**. A proposal's ranges are
decorations of a new owner, `.proposal`, with `id` saying which proposal and which edit. That gives, with no new
mechanism:

- unrelated typing, above, below or between the ranges, moves them and the proposal stays good;
- an edit that replaces a range whole (or more) removes its anchor, and the proposal is `conflicted` at once;
- an edit *strictly inside* a range does **not** remove it (checked in the code and pinned by a test in unit 1): the
  anchor stays, longer or shorter, so the proposals store compares the text under each anchor whenever it reads them
  (the host's `readBytes`) and marks a proposal `conflicted` as soon as one differs, without waiting for the user to
  accept;
- a reload or revert (the text is replaced whole) clears decorations: every proposal for that buffer is `conflicted`;
- a partly overlapping edit leaves a range that has shrunk or moved but no longer covers the old text, which the same
  comparison catches.

**Accepting re-checks the text.** Each proposal keeps the text its ranges covered when it arrived. At accept, the text
under each anchor must equal it, byte for byte; if one does not, the proposal is `conflicted` and nothing is applied.
Applying is all of a proposal's edits or none. This check, not the anchor's survival, is what makes accepting safe, and
it is also the defence against a bug in the anchors. Unit 1 pins `mapDecorations` at each edge with a test: an insertion
at an anchor's start pushes it right, one at its end leaves it, a whole replacement drops it, an edit strictly inside
keeps it with a different length, a revert clears it.

As a bonus the same decorations let both interfaces *draw* what a pending proposal wants to change, by the existing
decoration painting, with no new drawing path.

## Applying: one path, one undo step, the author on it

Every text change in the editor goes through `Buffer.transact` (rule 1 of `AGENTS.md`), and changes to a buffer that is
not the current one already do, with `.keep`, in language-server rename and in replace-in-files. Accepting is the same
call:

```
// one transaction, After.keep, the author on it; the buffer and the language server hear of it like any edit
Runtime.applyEdits(id, edits, author)
```

- **`.keep`**: the user's carets, in every pane, are mapped through the change (they are not moved to the agent's edit),
  and the parked panes' carets follow (`docs/design-views.md`, decision 1).
- **The transaction is tagged.** `Transaction` gets an `author` (0: the user, the default). Its `view` field, which undo
  uses to put a view's carets back, is set to "no view" for an authored change, and **undo of such a change maps the
  carets instead of restoring the old ones**: the user may have moved them since, and an undo must not throw them back.
- **Undo stays one stack per buffer.** `Ctrl+Z` after an accepted proposal undoes the proposal, in one step, and the
  editor says so: `undid the change claude-code proposed`. A selective undo ("undo the user's last edit and keep the
  agent's") is not offered: when edits overlap it has no answer, and it is not needed here, because nothing arrives
  unseen.
- **Not recorded** into a macro, since it does not go through `Command`; **the search matches and completion are
  refreshed** as after any edit; **the buffer is dirty** and the user saves. There is no save op: an agent cannot write
  a file.
- The version rises once; peers see `changed` as for any edit, and the proposer additionally gets `proposal_accepted`.

## The user's side

Both interfaces, from `src/keymap` (shared host code, rule 6), driven like the listener actions of `Alt+K a`:

- **The bar** says `PROPOSALS 2` in the badge tone of the listener's, next to `AGENTS 1: ...`, whenever something is
  pending, and a message when one arrives: `claude-code proposes 3 changes to src/a.zig: Alt+K a p`. It is never modal
  and never steals the keys the user is typing.
- **`Alt+K a p`** opens the list (the existing picker): `claude-code  src/a.zig  +12 -3  "says: rename the helper"  2m`.
  Up and Down move, Enter opens the review, `d` rejects without opening it. Enter in the list never accepts.
- **The review** is an overlay (the existing list overlay with two new row styles, added and removed, mapped to colours
  by each host) of every edit as a hunk: the file and line, three lines of context, the replaced lines marked removed
  and the new ones added, nothing elided:

```
 claude-code proposes 2 changes to src/a.zig        y accept   n reject   Esc back
 says: rename the helper
 @@ src/a.zig:41 @@
   fn main() void {
-      const n = helper(x);
+      const n = helperRenamed(x);
   }
 @@ src/a.zig:77 @@
...
```

**Accept (`y`) is enabled only once the last hunk has been on screen**, so a change cannot be accepted whose tail the
user never saw. The text shown is the stored edit itself, the same bytes that are applied: nothing is fetched again
between the review and the apply.
- **Text from the agent is shown safely.** Control characters (escape sequences, backspace, carriage return) are drawn
  as visible marks (`⟨ESC⟩`), not sent to the terminal, as session names already are; lines are clipped to the width
  with a marker, never silently; a non-ASCII character in a name or a summary is shown as it is (confusables are not
  solved here and the diff is the source of truth, which is why the summary is labelled).
- **Reject (`n`)** drops it, and the peer is told. **Esc** leaves it pending.
- Nothing pending is accepted for the user by a timer. Expiry only removes.

## What this deliberately does not do

- **Edit without review.** A mode where a session's proposals apply at once ("let claude-code edit this buffer for ten
  minutes") is the next step and a separate decision: it needs its own always-visible bar state (`AGENTS 1 (edits)`) and
  an expiry, and it is not part of this design.
- **Per-hunk acceptance.** All of a proposal or none. A peer can send small proposals.
- **Create, rename or delete files, save, run anything.** Proposals are about the text of a buffer that is already open.
  Files, if they come, come as proposals of their own kind with the same review.
- **Rebase a proposal through an edit inside it.** That is a conflict, and the agent proposes again.
- **Selective undo** (see above), **merging two agents' proposals** (the second is `conflicted` if it names text the
  first changed).

## What an agent could still do, and what stops it

| | |
| --- | --- |
| propose a harmful change (a backdoor) | the user sees all of it in a diff first; accept needs the last hunk seen |
| flood proposals | caps per session and overall; over a cap, `too_many`; the bar shows a count, not a modal |
| mislead with the summary or the name | both are labelled as the agent's words and clipped; the diff is the decision |
| smuggle terminal escapes in diff, summary or name | drawn as marks, never sent; `session` refuses such a name |
| propose a change that no longer applies | the text under any anchor is checked at accept; a mismatch applies nothing |
| change what the user saw after they chose | the stored edits are the displayed and the applied bytes |
| edit a buffer it may not read (a secret, outside the root, git-ignored) | `no_such_buffer`, as for read |
| act as another session | proposals are listed and withdrawn per session; the number alone grants nothing |

## Tests (each seen to fail first)

- Core: `applyEdits` is one undo step; the user's carets in the focused and in a parked pane are mapped, not moved; undo
  of an authored change maps the carets where the user now has them; a failing edit (out of range) applies nothing; the
  text version rises once; anchors follow typing, undo, redo, a reload (cleared) and an edit inside (dropped), each edge
  on its own.
- Listener: `propose` validation (not found, ambiguous, overlap, too big, too many, not shared, no grant), the caps and
  the expiry, `withdraw`, per-session visibility, events to the proposer; a flood from 16 connections stays within the
  per-turn budget (it already does for every op); random bytes, never a panic.
- Keymap: the list and the review are built from a proposal exactly, with the control characters made visible and
  nothing elided; accept is refused before the last hunk was seen; reject and Esc; the chords and the palette entries
  (the catalog test); the desktop says what it can.
- Real editor (pty): a peer proposes, the bar shows the badge, the user reviews and accepts with keys, the file's buffer
  has the new text, one `Ctrl+Z` takes it back, and the peer was told; reject; a conflict (the user edits inside the
  text) shows as conflicted and applies nothing; the cap; a dropped session's proposals are gone.
- Adapter: `propose_edit`, `list_proposals`, `withdraw_proposal`; and the same run through Claude Code and through
  OpenCode as before, to see an agent propose and the user accept.

## The units, in order

1. **Core** (`src/editor`): the `author` on `Transaction`, `Runtime.applyEdits`, the `.proposal` decoration owner and
   accessors to set and read anchors by buffer id, with their tests. Touches `root.zig` and `runtime.zig`, which the
   views work also edits: **ask that session first** and keep the change small and additive.
2. **Proposals in the listener** (`src/listen`): the store, `propose` / `proposals` / `withdraw`, the grants, caps,
   expiry and events, with a test-only accept so the whole path is exercised before any UI exists. Host code; no core
   change beyond unit 1.
3. **Review in the keymap** (`src/keymap`): the list, the review overlay with the two row styles, the actions, the
   chords, the badge, the sanitising; both hosts' tone mappings.
4. **Wiring**: the terminal editor (the bar, the message, the accept path calling `applyEdits`), the window editor's
   mapping, the pty tests.
5. **The adapter**: the three tools, and the live runs with Claude Code and OpenCode.
6. **Docs**: `design-listen.md` ("Not done" loses its writing line), the user guide.

Each unit ends with `scripts/check.sh --release` and is a commit of its own, so any of them can be dropped.

## Not only agents

Nothing in the core of this is about AI. A proposal is a reviewable, anchored, authored change from **a source that is
not the user typing**. Other sources fit the same path: a formatter or linter autofix run by a script, a codemod, a
collaborator's or a review tool's suggested change, a pasted patch, and the editor's own language-server rename, code
actions and replace-in-files, which today apply at once and could offer a preview. So:

- An **author** is one of the user, a peer session, or an editor-internal source with a name.
  `applyEdits(id, edits, author)` and the anchors know nothing of agents; the agent specifics (the `propose` grant for
  sessions of kind `agent`, the `AGENTS` badge, `summary`, the MCP tools) live in the listener, the keymap's labels and
  the adapter, where they already are.
- Routing the editor's own features through proposals would change behaviour users have today, so it is not part of this
  design; if it comes, it is a setting ("preview before applying") and a decision of its own.
- A source the user trusts (a formatter on save) wants to apply at once. That is the "edit without review" mode above,
  and it should be per source.

## Decisions (taken 2026-11-21)

The criteria, in order: **(1) nothing is applied that the user did not see and choose; fail closed.** (2) Work with how
agents and users really behave: the user keeps typing while an agent thinks. (3) One way to do each thing (`AGENTS.md`,
rule 1): reuse `transact` and decorations. (4) The smallest first version that is useful, with the rest named as not
done. (5) Extendable without breaking the protocol. (6) Spend the user's attention only where it protects them.

1. **Content-anchored `old`/`new` is the main form; offsets with `base_version` are the second.** By 2 and 5: it
   survives the typing during the agent's thinking, and the second form can be added to the same op without changing it.
2. **A whole proposal is accepted or rejected.** By 4 and 3: per-hunk acceptance is a review-screen feature that needs
   no protocol change, so it can come later. A peer can send small proposals now.
3. **`propose` is granted to sessions of kind `agent` by default.** By 1 and 6: a proposal changes nothing, the caps
   bound a flood, and a prompt for every first proposal would train the user to click through.
4. **Accept is enabled only after the last hunk has been on screen.** By 1: it closes "accepted a change whose end I
   never read" for one scroll.
5. **One undo stack per buffer; `Ctrl+Z` undoes an accepted proposal as one step and says whose it was.** By 3 and 4: a
   selective undo has no answer when edits overlap, and nothing arrives unseen.
6. **`propose_edit` may wait for the decision** (`wait_seconds`, at most 60, default 0), else it returns `pending`. By
   2: an agent in a chat benefits from the answer, but MCP clients time out, so the cap stays under the usual limits.
7. **Accepting does not move the user's pane**; the message gives the line number. By 6: seeing the change is useful,
   being moved is a surprise.
8. **Authorship is neutral** (user, peer session, or named internal source), as in "Not only agents". By 3 and 5.
9. **The units are implemented in the OpenCode workflow** (`x/OPENCODE-WORKFLOW.md`): I write the skeleton and all the
   tests and see them fail, a flash model writes the bodies in a worktree, and I review and run the gate. Each unit is a
   branch `claude/<unit>` based on the previous one, merged with `--ff-only` after the gate, so each can be dropped.

## Risks and things to verify first

- `mapDecorations` is the foundation. It was read, not tested, at the edges that matter here (a range whose neighbours
  are replaced, adjacent edits, an edit exactly equal to the range, a reload). Unit 1 starts with tests that pin each.
- The decoration list is per owner, and setting one replaces the owner's whole group: a buffer's proposals live in one
  group and are rewritten together when one is added or removed. Fine at the caps above; to check that it is cheap.
- `Transaction.view` is read by undo in several places; giving it a "none" must not change what a user's own undo does
  (the existing tests are the guard).
- Two accepted proposals in a row, then undo twice: the order and the carets. Tested in unit 1.
- A proposal whose text contains a character the diff cannot draw safely: the safe drawing is a function with its own
  fuzz test before the overlay uses it.
