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

## Step 2: the workspace and its views

The `Workspace` keeps a list of views, each `{id, document, hidden}`, and the focused one. What a host sees: `focusedView`, `views` (the shown ones, in the order they
were made: `{id, buffer, focused}`), `viewBuffer(id)`. `Workspace.current()` stays what it is: the document of the focused view, so everything that uses it
keeps working. Giving the focus to a view makes its document current and gives that view the focus inside the document (`activateView`).

Rules:

1. **Every document has at least one view.** A view that no pane shows is *hidden*: it keeps the document's carets, scroll and search, so coming back to the file
   finds them where they were. Hosts never see hidden views (`views` leaves them out, `focus` refuses them).
2. **A pane keeps its `ViewId` when it shows another file.** `buffer.switch_to`, `next`, `previous`, `new` and `open` act on the focused view: it is
   *retargeted*. The document it leaves loses it (it becomes the document's hidden view when it was the last one: `renameView` to a fresh id); the
   document it goes to gives it a state: its hidden view, if it has one (adopted: `renameView` to this id), else a copy of its focused view (`addView`).
   So a host maps panes to `ViewId`s once and asks `views` which file each shows.
3. **`view.split`** makes a copy of the focused view (decision 4) of the same document, shown, and gives it the focus. **`view.close`** closes the focused
   view (the document stays open, and becomes hidden-viewed if that was its last one); the focus goes to the view that had it before. Both need two or
   more shown views to close: there is always a shown view. **`view.focus`** takes a shown view's id. **`view.next`/`previous`** go round the shown views in the order they were made.
4. **`buffer.close`** closes the focused view's document. The other views of that document (the ones other panes show) are retargeted, like the focused one,
   to the most recently used remaining document (the last document is replaced by an empty one, as today). A host never loses a pane to it.
5. **The ids are never reused** (`Workspace.next_view`).

## Reading a view without the focus

`Runtime.selectionsOf(gpa, view)` tells the selections of any shown view (the focused one or a parked one) and which is the primary, as a copy, without moving the
focus or changing the text (so `text_version` stays): what a program that reads the editor (`--listen`) needs to answer for a view that is not the one the user is in.

## Keys

- `Alt+arrows`: focus the neighbouring pane. They replace three keys that are moved: add caret above and below go to `Ctrl+Alt+Up` and `Ctrl+Alt+Down`
  (and keep `Alt+K e` chords), and go back (`Alt+Left`) goes to `Ctrl+Alt+Left` (and keeps `Alt+K l b`).
- `Alt+W`: a one-key mode with its hints shown. An arrow splits the focused pane that way (the new view takes the focus), `w` closes the focused view,
  `m` starts the move mode, `Shift+arrow` moves it, `Esc` leaves the mode. The key that ends the mode must not also be typed into the text (fcod had that bug: the key's text
  event outlived the mode); a test pins it. A terminal sends Escape then a character as Alt+that character, so in the mode an Alt+printable key is
  the cancel followed by the typed character.
- The move mode (`Alt+W m`): the arrows step through the five places the focused pane can take on each other pane (left, in its place, right, above,
  below) with `nextSpot`, Enter applies the chosen one with `Layout.move` (or the window's `tiles.State.drop`) and Esc leaves the panes as they were. The
  focused pane keeps the focus; a terminal's pane can be moved too. Hosts draw the choice: the window as the drag's preview, the terminal as a box saying
  `Move here` in the middle of the place.
- The same actions have leader chords (`Alt+K w ...`) and palette entries, so a terminal that cannot send a key still has them.
