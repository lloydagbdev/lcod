# Markers as annotations

**Status: proposed (2026-12-03), nothing built; scope decided the same day: no collaboration for now, project marks private by default, suggestions wanted.** [design-markers.md](design-markers.md) describes what a user marker is today and stays
true: a line mark with an optional note, kept in `.lcod/marks.zon`, that moves with the text. This file is about what the mark can grow
into so that the same thing serves the person, an agent ([design-agents.md](design-agents.md)), the `--listen` consumers
([PROTOCOL.md](PROTOCOL.md)) and, later, other people. The first mark was simple on purpose (pin a line, walk the pins, add a note).
It has no author and no other data, so it can be reworked without breaking a promise.

## The rule that keeps it small

**A field is added when a consumer needs it, not before.** A protocol that grew ahead of its users is how Xi-editor died (the lesson
in `design-agents.md`); marks are the same risk in miniature. The record stays **flat and small: a note at a place.** Anything bigger,
such as a long conversation, a plan or a diff, belongs elsewhere (the agent's thread, the diff view) and a mark only points to it.

## Who needs what

| Consumer | What it needs from a mark | Step |
| --- | --- | --- |
| The person | Today's pins and notes, unchanged. | 0 (exists) |
| An agent | To leave findings ("these 5 places call it") and reasons ("changed because …") as places to walk to; to read the marks the person made as instructions ("why is this slow?"). | 1 |
| Review | Open and resolved; what is mine and what is the agent's; accept (remove) or reject (revert the hunk). | 1 |
| `--listen` consumers | To list, add and watch marks; a statusline showing "3 open". | 1 |
| A mark whose file changed outside the editor | To find its place again, or say it is stale. | 2 |
| A person and an agent talking about a line | Several notes on one mark. | 3 |
| Proposed edits (an agent now, a peer later) | A replacement for the marked range that can be applied, or refused. | 4 (wanted) |
| Collaboration | Marks that name a peer, and ids that mean the same thing on two machines. | not now (the `peer` kind is reserved, unused) |

## The record

Today: `path`, `line` (1-based), `note`. The proposed record, by step. Each step is useful alone and is a change to the file format that
an older file survives (below).

**Step 1: who, what, how long, open or closed.**

- `id`: a stable string, unique in the store. Today's decoration id lives in a buffer and is not stable across sessions or processes. It only has to be unique in one project's store: there is no collaboration for now, so nothing needs it unique across machines.
- `author`: `{ kind, name, source }`. `kind` is one of `user`, `agent`, `tool`, `peer` (`peer` is reserved for collaboration and nothing sets it). `name` is the agent's name from its table, the
  tool's name, or the person. `source` is the thread or connection it came from, so a mark can be traced and removed with its thread.
- `kind`: what the mark is: `pin` (today's mark), `todo`, `finding`, `question`, `change`, `warning`. A small fixed set the gutter and
  the filters can rely on; a free `tag` string is for anything else.
- `scope`: `project` (kept in `.lcod/marks.zon`, today's behaviour) or `session` (kept with a thread or a connection, gone when it
  ends). The scope is what stops an agent from filling the person's file. Both are private to the person's checkout by default (below).
- `status`: `open`, `resolved` or `dismissed`, and who set it and when.
- `created`, `updated`: times.

**Step 2: a better anchor.**

- The anchor becomes a **range** (start and end, byte in line, as `Position.byte_in_line` does) plus a short **snapshot** of the text
  it covered.
- Edits inside the editor keep moving it, as the decoration does today. The snapshot is for what happens outside: after a reload or a
  git checkout the runtime looks at the line; if the text there is not the snapshot it looks a short way around for it, and if it
  cannot find it the mark is **stale** (kept, shown differently, listed) and is never silently dropped or moved to a wrong line.
- A line mark stays a range of one line from its first byte, as now.

**Step 3: replies.** A mark's note becomes an ordered list of notes, each `{ author, time, text }`; the first is today's note. It covers
an agent asking a question on a line and the person answering. It is deliberately short and flat: a mark is not a chat, and a long
exchange stays in the thread with a link to the mark.

**Step 4: a suggestion (wanted; last in the order).** A mark may carry a proposed replacement for its range: `{ range, text }` with the
snapshot of the text it replaces. It is a proposal, not a write.

- **Applying** is an ordinary buffer edit through the same path as a person's: one undo step, the conflict rules, reparse and
  diagnostics. It **checks the snapshot first**: if the text under the range is not what the suggestion was made against (the line
  changed, or the mark is stale), applying is refused with a message, never merged or guessed. The mark's status becomes `resolved`,
  with the person as who.
- **Refusing** is removing the mark or setting it `dismissed`. Nothing was written, so nothing is undone.
- **Showing it.** The suggestion is drawn as the hunk it would make, with the same diff view the changes use, in the mark's place; the
  note says why. Walking the suggestions is walking the marks of kind `change` with a payload (next, previous, apply, refuse).
- **Who may make one.** Anyone who may add a mark may add a suggestion, on any file the editor can read, because creating one writes
  nothing. Only the person applies it. This is what makes it the **propose-first** mode of an agent, next to **apply-and-review** (the
  edit is applied with a checkpoint, `design-agents.md`): a setting chooses, and the permission rules say which an agent gets by default.
- **Limits.** One range per suggestion, in one file, at most a few KB of replacement text; a larger change is an applied edit with a
  checkpoint, not a suggestion. Several suggestions on overlapping ranges are all kept; applying one makes the overlapping ones stale.
- **Apply all** for one source (one thread, one turn) applies its suggestions in file order as one undo step per file, stopping at the
  first one that is refused.

## How the core handles it

- **The host sets the author, never the caller.** A mark's author comes from where the command came from: the person's own keys, a
  child agent lcod spawned, or a `--listen` connection. A client cannot claim to be the person. This is the same line the agent design
  draws for the file seam.
- **Permissions.** The person can change or remove any mark. An agent or a tool can change and remove **its own** marks only; a mark
  of the person's changes only by their own action. Pins the person made are the person's.
- **Commands stay in the catalog.** The existing family (`mark_toggle`, `mark_note`, `mark_next`, `mark_previous`, `mark_goto`,
  `mark_remove`, `mark_clear_file`) keeps its meaning and gains the author from the host, and a few are added: set the status,
  clear a source's marks (`mark_clear_source`), and the lists below. Everything still goes through `Runtime.available`, one undo
  step where text changes, and the message channel the markers already use.
- **Lists get filters.** `markList` takes a filter (author kind, kind, status, scope, file). Next and previous walk the filtered list
  ("next open finding", "next mark of the agent"), across files, wrapping, as they do now. The picker groups by author and shows the
  status.
- **Events.** A change to the marks is an event (`mark_added`, `mark_changed`, `mark_removed` with the id and the author), delivered
  in `get_events(since)` to `--listen` consumers. A statusline consumer, an agent and, later, a peer all use the same stream. This is
  also the **second consumer** `design-agents.md` asks for before the `--listen` contract is called stable, and a different kind of
  one from the agent: a read-only watcher.
- **A mark is one of several kinds of decoration.** It keeps its own owner and kind (`decoration.Owner.mark`, the `user_mark` kind); the
  author and the other fields are data beside the decoration in the buffer (like `mark_notes` today), keyed by its id, so the edit
  mapping does not change. The agent's marks use a **different kind** in the same owner (or their own owner) so the snapshot can
  give them their own row flag and glyph without touching the person's.

## The file

`.lcod/marks.zon` gets a `.version`. A file without one is version 1, which is today's file; reading it gives every mark `author =
user`, `kind = pin`, `scope = project`, `status = open`. Nothing the person has stays unreadable. The reading rules stay as in
`design-markers.md`: guarded `.zon`, size and nesting limits, a file that fails to parse is no marks, never a crash, and the next change
rewrites it.

- **Private by default.** `marks.zon` is the person's, not the project's. The first time lcod writes it, it makes sure `.lcod/.gitignore`
  lists it (creating that file if there is none, and never rewriting a line the person already has). The person shares marks by
  removing the line; lcod does not commit, and does not touch git. `.lcod/launch.zon` and the like are not affected.
- `session` marks are not in the file: they are kept with the thread's saved state ([design-session.md](design-session.md)) and
  with a `--listen` connection's own state, and disappear with them.
- The agent's reading of the person's marks is a request the person starts (an action sends them with their notes and lines, or the
  agent asks for them with a tool); nothing is sent without it.

## The interface

- **The gutter** shows the author kind by tone from the palette (the editor's tints, no fixed colours) and the kind by glyph. The person's
  pin stays as it is today. A stale mark looks different from a live one.
- **The status line** counts: `marks 3 open (2 agent)`. It is the one place the agent's activity shows without taking focus.
- **The picker** lists marks with their author, status and first note, and filters by them. In the agent's thread buffer a
  `path:line` is a place that opens (and can become a mark in one key), and a helper's report of references can be turned into a list of
  `finding` marks, walked with next and previous like a quickfix list. A cap per turn and one action to clear a source's marks keep the
  list from filling.
- **Review** pairs this with the checkpoint idea in `design-agents.md`: the diff against the checkpoint shows what changed, and a
  `change` mark with a one-line reason shows why. Walking the marks is walking the review; resolving or removing a mark accepts it, and
  reverting the hunk rejects it.

## Rules

1. **Marks are the person's by default.** Nothing but the person's own action writes to their `project` marks. An agent's marks are
   `session` unless the person promotes them (a command, and only the person can run it).
2. **Nothing is pushed.** A mark an agent adds does not move the caret, change focus or open a file; it shows in the gutter and the
   counts. The person walks to it.
3. **Never lose a mark silently.** An anchor that cannot be found makes the mark stale, not gone.
4. **The record stays flat.** Fields are added by consumers' needs, in the steps above, each with tests first.
5. **Old files read.** Every format change reads the one before it.

## What is deliberately not here

A chat in a mark (the thread is the place for that), a plan in a mark, a suggestion that spans files, ranges across several files, marks on files that are not
text, a sync protocol for peers, and a conflict resolution for the same mark edited in two places. Collaboration is not a goal for
now. If it becomes one it gets its own design; this one only avoids closing the door (stable ids, an author with a source, an event
stream, the reserved `peer` kind).

## Decided (2026-12-03)

- No collaboration for now: ids are unique in one store, `peer` is reserved, replies (step 3) wait for a use.
- Project marks are private by default (the `.lcod/.gitignore` line above); the person shares by removing it.
- Suggestions (step 4) are wanted, designed above, and come last.
- **An agent proposes first by default.** Its edits arrive as suggestions the person applies or refuses; apply-and-review (the edit
  applied with a checkpoint, `design-agents.md`) is a setting the person turns on, per agent or per thread. This matches "the diff is
  shown before the question" and keeps the editor quiet; it costs a step on a long turn, which the "apply all" action for one source
  softens.
- **Session marks come back with the thread.** A thread's `session` marks, including suggestions not yet applied or refused, are kept
  with the thread's saved state (`design-session.md`) and put back when the thread is reopened. A mark whose anchor no longer
  matches comes back stale, as anywhere else. Closing a thread for good (deleting it) drops them; a `--listen` connection's session
  marks are not kept, since the connection does not come back.

## Open questions for the user

- **Does the person's `session` mark become `project` by an action** ("keep this one")? Probably yes, as a command only the person can
  run; the rule above says so, but the key and the name are not chosen.
- **Does a thread's saved state keep a mark's text snapshot?** It must, for the stale check on return; the question is how much to
  keep (the line, or the whole range up to a limit).

## Order of work (if and when lcod takes it)

1. Tests first, as for the current markers: `runtime_marks_test.zig` gains the cases for the author, kind, scope and status fields and
   for reading a version-1 file; the filters and permissions are tested through the runtime.
2. The record and the file (step 1), with the filters on `markList` and the permission rule. The hosts change only to show the
   author and to filter.
3. The events for `--listen`, with the dumb stdio client as the first consumer (`design-agents.md`).
4. The agent's side: `session` marks from a thread (findings and reasons), the action that sends the person's marks, and the
   `path:line` handling in the thread buffer.
5. Step 2 (the anchor) before any consumer depends on marks surviving outside the editor, and before step 4: a suggestion needs the
   snapshot check. Then step 4 (suggestions), with the diff view as its display and the apply-all action. Step 3 (replies) when a use
   asks for it.
