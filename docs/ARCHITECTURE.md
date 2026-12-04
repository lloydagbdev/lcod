# Lcod architecture

How the editor is put together: what the core knows and what the interfaces know, the seams between them, the shape of the API, and how it is
tested. Moved out of `ROADMAP.md` on 2026-12-04 without changes to the text (the roadmap says what is next; this says how the parts fit). The rules
the code follows are in the roadmap ("Rules").

### Starting list of text tools

Selection mode (extend instead of move); recording and replaying a sequence of commands; change case (upper, lower,
title); trim trailing and leading spaces; sort lines (and reverse, unique); insert a sequence at each caret (numbers
with a start and a step, letters); add a caret above or below; split a selection into carets by line; select the next
match; duplicate, delete and move lines; join lines; wrap in quotes or brackets. Each is a `Command`, written once for N
selections, with a test.

### Shaping the API for a separate process

Nothing here is implemented; it decides what the in-process API may look like.

- **Commands are data** (a union, no callbacks), so they serialize, and recording a macro is storing them.
- **Stable ids** (`DocId`, `ViewId`), not pointers, cross the API.
- **Results are asynchronous.** An interface redraws when an update arrives, not from a command's return value.
- **The read side converges on a snapshot** (a first version exists: `editor.Snapshot`): the visible rows with text,
  spans and carets, plus a stream of change events. Per-line queries do not survive a process boundary; the current `text()` accessors are for in-process use and
  for things like copying.
- **The interface declares its capabilities** (true color, keyboard protocol, images); the core assumes neither a
  terminal nor a window.
- The core does its I/O through `Runtime`, on a `std.Io` its host gives it, and owns no loop (Decision 2). The day the core
is its own process, a small host executable would give it files, pipes and a loop instead, and would make remote editing (a
core on another machine, a local terminal interface) nearly free. It is a property to keep, not a goal.

## Separation of concerns

Two sides, and a rule for what is on which.

**The editor core** manages documents and everything about editing them: buffers and their editing interface,
tree-sitter, the language server client (LSP), the debug adapter client (DAP), and the like. It exposes an API and
nothing else. It knows no user interface: no menus, popups, panes, pickers, file trees, themes, keys, fonts or pixels. It
does keep the *view* of a document, measured in rows and columns of text: which lines are shown, where the cursor is
revealed, how the wheel scrolls.

**The user interfaces** (the TUI and the GUI, each on its own) are everything the user sees and touches: windows, panes,
tabs and splits, file trees, menus, pickers and prompts, the command palette, completion and hover popups, status and title
bars, themes, keymaps, painting, and turning input into calls on the core.

```
        tui (libvaxis)                  gui (gris)
              \                           /
               +--  calls and events  ---+
                           |
                    editor core
          text · selections · edits · history
          tree-sitter · LSP · DAP · search
```

Dependencies point one way: the core imports nothing from either interface, and the interfaces import the core. A
feature is placed by asking: *is this the editing and understanding of text, or how a person sees and drives it?*

### What goes where

| Thing | Core | Interface |
|---|---|---|
| Text, buffers, selections (N carets), edits, undo and redo | yes | |
| Commands (move, delete, indent, toggle comment, ...) | yes: a `Command` with arguments | which key or menu item calls which command |
| Tree-sitter | parse, incremental re-parse, highlight spans (as classes), fold ranges, indent hints, text objects | the theme that colors a class |
| LSP | the client: document sync, diagnostics, hover, completion, definition, references, rename, code actions, formatting, as data | underlines, the diagnostics list, the completion popup, the hover box, the references list, the code action list, the rename prompt |
| DAP | the client: breakpoints, stepping, stack, variables, watches, the console, as data | the debug pane and gutter marks |
| Find and replace in a buffer | search over text, matches as ranges, replacement as edits | the find bar, match highlighting |
| Dirty state, load and save, reload, changed-on-disk, the root directory, directory listings | yes: the document's state (pure tier) and the operations (the runtime tier, `Runtime`), reported as events | the dialogs, the unsaved-work prompt, the file picker and tree that show the listings |
| Viewport, scrolling (down and sideways), revealing the cursor, page size; later soft wrap, display columns, folding *display* | yes: the view layer, in rows and columns of text | pixels, fonts, the conversion from a mouse position to a row and column, painting |
| File tree, pickers, fuzzy finders, command palette, menus, prompts | no | yes |
| Several documents: the registry with stable ids; open, close, switch, next, previous, list (as commands and catalog actions) | yes | the buffer picker, tabs, how the list is shown |
| Splits, panes, layout and session restore | no | yes |
| Keymaps and key chords | no | yes (each interface maps its own keys to commands) |
| Themes, fonts, colors, pixels | no | yes |
| Clipboard (the system one) | exposes the selected text and takes text to insert | talks to the system clipboard |
| Settings | the editing and language settings it is given (tab width, servers, formatters) | everything else |

### Two tiers inside the core

The core is one module (`editor`) in two tiers. The split is not about who may call whom today; it is what lets the core
become its own process later without redoing the hosts.

- **The pure tier** (`Buffer`, `Workspace`, `Viewport`, `Snapshot`): text, selections, edits, history, the registry of
  buffers, the view. No files, no clock, no threads, no `std.Io`. A `Workspace` only *holds* what a buffer knows about its
  file (path, what the file looked like when read, whether it is in conflict); it never touches the disk.
- **The runtime tier** (`Runtime`, `src/editor/runtime.zig`): everything that needs the outside world. It takes a
  `std.Io` and a `Workspace` and does the I/O: open, save, save as, reload, revert, the root directory, directory
  listings, and watching the open files for changes made by someone else (polling, driven by the host's tick, no thread
  of its own). It is also where the language-server and debug-adapter processes and their pipes and tree-sitter's budgeted
  parsing run.

Both tiers belong to the core, so they move together: when the core becomes a separate process (the `fgn` protocol), the
runtime goes with it, and the hosts are untouched. That is why the hosts do not read or write files themselves. A host
hands the runtime a path (`.file = .{ .open = path }`), reads what it reports (`Info.path`, `Info.conflict`, the `Event`s:
saved, reloaded, conflict, deleted, failed with a reason), and asks `listDir` for what a picker or a tree shows. The
hosts' whole job is UI: the file picker, the tree, the prompts (name a file for save as; "the file changed on disk,
overwrite?"), the status line.

The runtime's rules: a change on disk to a buffer with no unsaved changes is loaded silently; to one with unsaved changes
it is never applied, the buffer is marked in conflict, and `save` refuses until the host runs `save_overwrite`, `reload` or
`revert`. A file that is deleted is reported, not a conflict: a save writes it again. A failed I/O command changes
nothing and says why in an `Event.failed`; only running out of memory is an error. Files are at most 256 MiB, and bytes that are not valid UTF-8 are text: they open and are written back exactly (each shown as `U+FFFD`), while a file that looks binary (a NUL in its first 8192 bytes) is refused.

### The seams (inventory)

Most of the work so far, host features included, is defining these, not the code behind them: the storage, the buffer and
the runtime will be rewritten, and the hosts must not notice. A host sees the core as one handle, `Runtime`, with a few verbs
that are all data in and data out (ids, no pointers), so each is one request and one reply the day the core is its own
process. `tests/seam_check.zig` fails the build when a host or the keymap module names anything below it.

| Seam | Shape | State |
|---|---|---|
| Do | `Command` (data, no callbacks) through `Runtime.run`; the catalog of `actions` with stable dotted ids | shaped |
| Can it | `Runtime.available(command)` | shaped |
| Read | `Runtime.snapshot(&snap, rows, extra)`: rows (text, selections, carets, decorations), position, modes, and the document's name, file, modified and conflict state, buffer index and count. The snapshot owns everything in it | shaped; the change-only form (diffs) for the protocol is not |
| Notify | `Runtime.poll` and `events`: saved, reloaded, conflict, deleted, failed with a reason | shaped; the polling behind it is a placeholder (inotify, a timer thread or the protocol's push later) |
| Lists | `Runtime.buffers`, `listDir`, `currentPath` | shaped |
| Files | `FileCommand` (open, save, save over, save as, save all, reload, revert, set root) | shaped; saves are atomic (a temporary file and a rename next to the target, permissions kept), and bytes that are not valid UTF-8 are opened and written back as they are |
| Services into the core | `Runtime.setDecorations(buffer, owner, ranges)`: syntax classes, diagnostics and search matches as ranges with a kind (and an id into the owner's messages), handed to the hosts by the snapshot, themed by them. Text changes move them through the edit (shifted, stretched, or dropped when replaced away), so highlighting and diagnostics do not flash off while a service catches up | shaped |
| What changed | `Buffer.changeSeq` and `changesSince(seq)`: one note per transaction, undo and redo (the first start to the last end, as lines and byte columns); null when the buffer was loaded again or the consumer fell behind, which means start over. Each consumer keeps its own number | shaped; the log holds 512 notes |
| Syntax | `src/syntax`: tree-sitter for a buffer whose file has a language (by name), fed from the change log, parsed in slices (`Runtime.busy` says one is unfinished), the colours published as `syntax` decorations. Overlapping captures are resolved to what painting them in order shows. The same tree answers which delimiter pairs with which, the next larger piece around a selection and the bracket pair a caret is inside (`structure.zig`), used for the pair marks, expand and shrink selection and Enter's indentation; `brackets.zig` reads the text where there is no tree | shaped; the thirty-six languages of `src/syntax/highlight.zig`; files over 2 MB are left plain |
| Language servers | `src/lsp` and `Runtime`: one server per language, started when the first file of it is open (`zls` for Zig, replaceable with `LCOD_LSP_ZIG`, off with `LCOD_NO_LSP`), UTF-8 positions asked for and UTF-16 converted, full-text sync after the text has been quiet 150 ms, saves told, diagnostics placed as `diagnostics` decorations only while the text is still what the server heard, and the one under the caret in `Snapshot.diagnostic_*`. A server that is missing, or goes away, leaves the editor plain | shaped for diagnostics, completion, hover, definition, formatting (the whole document and a selection), references, rename and code actions, each with its place in the snapshot or the hosts (references reuses the list search in files shows, code actions reuse it too, the rename prompt is the one-line prompt, rename edits the buffers in one undo step per file, code actions are asked for and applied in the core); `codeAction/resolve` is still to do |
| Storage | `Text` (see `text.zig`): `replace`, `reserve`, `byteAt`, `chunks`, `copyRange`, line and column queries, `line` lent for one call. Nothing assumes one contiguous slice | shaped: the buffer runs on `ChunkTreeText` (a B+tree rope) and the flat `Text` stays as the reference storage; `conformance.zig` says a storage is right when it passes the same two suites |
| Clipboard | `Runtime.copyText` (what a copy takes: the selections, one per line) and `Runtime.cut` (the same, and the selections deleted); `Command.paste` (spread over the carets, one undo step), `Command.delete_selection`. Where the text lives is the host's: `keymap.Clipboard` (get and set), filled in at startup | shaped; a host whose ordinary clipboard is not the system's (the terminal's is an editor register) also gives `setSystem` and `requestSystem`, which `Alt+K e s` uses: a write is OSC 52, a read is a request whose answer comes later as an event that goes to `Ui.pasted`, if the terminal allows it. The terminal's own paste arrives as one paste |
| Display columns | `Position.cell`, `Selection.goal_col` and the `to_line_cell` motion are in display cells (`width.zig`: tabs to the next stop, wide characters two cells, marks none); `Row.cell(byte)` and `editor.expandTabs` are how a host places and draws a row. Hosts measure no strings: the desktop is a grid of cells | shaped; the width table is a placeholder (a few ranges, not the Unicode data) and may disagree with a terminal's own on exotic characters |
| Search | `Command.search` (a query, literal or a regular expression, smart case, whole word: set as it is typed), `search_next`, `search_previous`, `search_clear`, `replace_current` and `replace_all` (the last in one undo step). The matches are `search` decorations, the current one marked; `Runtime.searchStatus` and `Snapshot.search` say how many and which. Matches follow the text as it changes, and the commands record and replay in macros. `Runtime.searchProject` lists the matching lines of the project's files, and `Runtime.replaceInProject` edits every file with a match in its buffer (one undo step per file, nothing written: `file.save_all` writes them) | shaped; the matcher copies the text per search and folds ASCII case only. A pattern is a small non-backtracking engine (`regex.zig`): `.` sets, `\d \w \s \b`, `^`/`$` per line, lazy repeats, `\|`, capturing and non-capturing groups, up to nine groups in `$1`..`$9` replacements, and inline flags (`(?i)`, `(?s)`, `(?m)`, their `-` forms and scoped `(?i:...)`); no lookaround or backreferences |
| Buffer over storage | `BufferOf(Storage)`; the editor runs the same scenarios on each | shaped |

Not shaped yet, and the next things to decide before their features land: settings (which of them a buffer holds and which the runtime does), and how a service learns the text changed across a process boundary (in process it is the change log, `Buffer.changeSeq` and `changesSince`, which tree-sitter's incremental parse already consumes; the protocol needs the same record as a message). Project-wide replace is done in both interfaces (`Alt+K s e`, over `Runtime.replaceInProject`).

### Boundary cases (need a ruling)

- **Project search and git.** Walking the files and running `git` are not editing, and not interface either. Likely an
  extension or a helper both interfaces use. Today they are unplaced.
- **Fuzzy matching.** Both interfaces need the same pure code. Rule 3 says it becomes a shared helper library the day the
  second interface needs it, not before; it does not belong in the core. (Display-width layout does: it is part of the
  view layer, see Decision 1.)
  helper library the day the second interface needs it, not before; neither belongs in the core.
- **Vertical movement under soft wrap.** "Up" moves by visual line. Once wrap is in the view layer (Decision 1) the core
  does it; until then the core's up and down are by logical line.
- **Running things.** LSP and DAP need processes and pipes, files need reads and writes. The core must not own an
  execution model (Decision 2).

## What the core API looks like

Three kinds of things, all plain data; nothing is drawn.

- **Commands** (do): open and close documents, apply a command to a document's selections, edit, undo and redo, find and replace, save. A command is data (`Command` plus arguments), so a keymap is a table in the interface.
- **Queries** (read): the text of a range, line and byte positions, the selections, the highlight spans of a range, diagnostics, fold ranges, completion items, hover text, definition locations.
- **Events** (the core says): a document changed, diagnostics arrived, a server started or stopped, a debug event, a file changed on disk. The interface reads them from a queue in its own loop and decides what to show.

Illustrative only, not a decision:

```zig
var core = try Core.init(gpa, host, config);        // `host` is how it reads files, runs servers, tells time
const doc = try core.open(.{ .path = "src/main.zig" });
try core.run(doc, .{ .insert = "text" });           // a command, on every selection
const spans = core.highlights(doc, range);          // classes, not colors
while (core.nextEvent()) |event| switch (event) { ... }
```

## Testing

- **Core:** unit tests, property tests against a model for text and selections, no window and no terminal.
- **Syntax:** `src/syntax/fuzz_test.zig` checks, per language, that a tree moved through 30-50 random edits (tokens and raw bytes) colours exactly as a fresh parse, and throws the rule's hostile inputs at every grammar (random bytes, NULs, a 1 MiB line, deep nesting, unterminated strings and comments, lone CR/LF, the empty text). Every failure prints its seed; `replay_seed` replays it. It found two incremental/fresh divergences (SQL and TypeScript) that are in tree-sitter's error recovery with invalid bytes, not in `syntax.zig`; they are pinned by named tests and recorded in `REPORT.md`.
- **Terminal interface:** the pty harness (`tests/tui_pty.zig`): keys and mouse in, screen out.
- **Desktop interface:** headless gris windows with injected events and pixel readback.
- **One scenario, two drivers.** Write each user scenario once as data (keys in, expected rows and status out) and run it against both interfaces. That is what the parity gate measures.

