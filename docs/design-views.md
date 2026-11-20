# Views and splits

Status: design, written before the code (2026-11-20). The roadmap's "Later: splits" says what is needed; this says how, and what was decided.

## The words

- A **document** is a buffer: the text, its undo history, decorations (diagnostics, debug and version-control marks), the recorded macro, the file.
- A **view** is a window onto one document with its own carets, scroll position and search. Two views of one document share the text and its undo
  history. A view does not know about screens: where it is drawn is the host's.
- A **pane** is the host's: a rectangle of the screen that shows one view. The tree of panes (the layout) is the host's, and so are focus by direction,
  resizing and dragging. The core knows views and which one has the focus; it knows no geometry.

## What belongs to which

| Per document (shared by its views) | Per view |
|---|---|
| text, undo and redo stacks, version counters, macro | carets (`sels`, `primary`, `selecting`) |
| decorations, change marks, debug marks | the viewport (`top`, `left`, `visible`, `cols`) |
| completion state and its LSP document | the search (query, options, matches, current match) |
| the file's path, disk state, line endings (the Workspace's) | |

Completion stays per document: it is tied to the caret of the view being typed in, and it is dismissed when the focus moves to another view.

## The decision that keeps the change small: parked views

Today `Buffer` holds one set of carets, one viewport and one search, and there are some 120 places that read them. The design keeps them where they are:
**the `Buffer` holds the focused view's state in its fields, and the state of every other view of that document is parked** in a list inside the buffer.
Giving the focus to another view of the same document swaps the two states (`activateView`). Nothing that reads `ed.sels` changes.

Giving the focus to a view of another document is what `buffer.switch_to` does today.

## Decisions

1. **Edits move the other views' carets.** Every text change goes through `transact`, `undo` or `redo`, and each already calls `mapDecorations(edits)`;
   the same call maps the parked views (carets with `mapStart`/`mapEnd`, as decorations are). A caret inside a replaced range goes to its start.
   A parked view's `top` and `left` are clamped to the text. There is no second path.
2. **Undo and redo belong to the document.** A transaction remembers which view made it. When that view has the focus, undo puts its carets back, as now.
   When another view has the focus, undo changes the text, restores the carets of the view that made the edit (parked) and maps the focused view's.
   The focused view's scroll is not moved by an edit made somewhere else.
3. **Search is per view.** A parked view keeps the query and its options; the matches are computed again when it gets the focus.
4. **A new view is a copy of the one it comes from** (carets, scroll, search), and it takes the focus. (As the split did in fcod.)
5. **The last view of a document cannot be dropped through the document**; the workspace closes a document when its last view goes (see below).
6. **Ids.** A view has a stable `ViewId` (like `BufferId`), never reused in a session.
7. **A view may show any document.** Splitting shows the same document; opening another file in a pane makes that pane's view a view of the other
   document. The workspace keeps `ViewId -> BufferId`.
8. **Closing.** Closing a view never closes the file unless it was the document's last view; then the existing unsaved-work guard is the host's, as for
   buffers today.

## The steps

1. **Views in a buffer** (`Buffer`): `addView`, `activateView`, `dropView`, parked views mapped through edits, undo as in decision 2. Unit tests on both storages.
2. **Views in the workspace and the runtime:** `ViewId -> BufferId`, the focused view, `Command.view` (`split`, `close`, `focus: ViewId`, `next`, `previous`),
   catalog entries for the ones with no argument. The `Snapshot` is made for any view (`Runtime.snapshotOf(view)`) so a host can draw several panes; the
   focused one is what hosts draw today.
3. **Terminal layout** (`src/keymap` for what both share): the pane tree, directional focus, resize, `Alt+W` mode, chords.
4. **Window layout**, the same.
5. **`--embed` and the protocol:** a view is a surface.
6. Session restore of the layout (later).

## Keys

- `Alt+arrows`: focus the neighbouring pane. They replace three keys that are moved: add caret above and below go to `Ctrl+Alt+Up` and `Ctrl+Alt+Down`
  (and keep `Alt+K e` chords), and go back (`Alt+Left`) goes to `Alt+,` (and keeps `Alt+K l b`).
- `Alt+W`: a one-key mode with its hints shown. An arrow splits the focused pane that way (the new view takes the focus), `W` closes the focused view,
  `Shift+arrow` moves it, `Esc` leaves the mode. The key that ends the mode must not also be typed into the text (fcod had that bug: the key's text
  event outlived the mode); a test pins it.
- The same actions have leader chords (`Alt+K w ...`) and palette entries, so a terminal that cannot send a key still has them.
