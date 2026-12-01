# Lcod roadmap

**Goal:** a proper code editor, usable every day for real work, in a terminal and in a desktop window, from one editor
core. The terminal comes first because it gets usable earlier and iterates faster; the desktop follows at each milestone
gate.

This is a draft for discussion. Everything marked **Decision** needs an answer before the milestone it blocks.

## What it is for

Lcod aims at a gap in the current landscape: a **non-modal code editor that brings over what is good in modal
editors**, and that works the same in a terminal and in a window.

- **Non-modal, with a leader.** Typing is typing. Everything else is reached through a leader chord (Alt+K, or whatever
  is chosen at the end) followed by plain letters, with a which-key style menu to learn them. Selection mode, recording
  and the rest of the actions live behind it.
- **Layout-neutral.** It must be comfortable on non-US keyboards (the author types Spanish). On those layouts brackets,
  braces, backslash, pipe, `@`, `#` and `~` are AltGr combinations, and on Windows AltGr arrives as Ctrl+Alt. So: no
  Ctrl+Alt chords, no chord that needs a symbol, Ctrl+Shift avoided in the terminal; mnemonics are letters after the
  leader; the leader is configurable with a fallback. Layouts are tested (at least es, de, fr).
- **Multiple carets are first-class**, not an add-on: every command is written for N selections, and an edit with N
  carets is one undo step.
- **The text tools that usually come from plugins are built in:** change case, trim spaces, sort lines, insert a
  sequence at each caret (1, 2, 3, A, B, C, ...), and more as the author finds them useful in daily use. They are added
  as we dogfood; the list below is a starting point, not a scope.
- **The same UX in the terminal and in the window.** The window may add fancier presentation (ligatures, smooth
  scrolling, inline hints), never different behavior.
- **A separate process later.** Today the core is linked into each interface at build time. The plan is for the core to
  become its own process, spoken to over the protocol of the earlier prototypes (typed messages, MessagePack, a
  conformance suite). That shapes the core API now (see "Shaping the API for a separate process").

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

## Where we are

| Piece | State |
|---|---|
| `src/editor/` (module `editor`) | The core: a `Buffer` and its `Command`s for N selections (typing, moves, selection mode, undo, recording, the text tools), a catalog of 110 named actions with a test that fails a new `Command` that is neither catalogued nor takes its argument from the moment, the `Snapshot` both hosts paint from, a `Workspace` of stable ids, the `Viewport` the buffer owns, and `Runtime`, the one handle hosts hold (see "The seams"). The runtime does the files (open, save, save over, save as, reload, revert, the root, directory listings, the project's file list for quick open), tree-sitter, the language servers (diagnostics, completion, hover, go-to-definition, find references, formatting, rename, code actions, and completion as you type that is off at first), debugging through `DAP` (breakpoints with their conditions and log messages, stepping, the stop's frame, and the pane's data: frames, threads, scopes, variables, watches and the console), search in files, and version control (`runtime_vcs.zig`: the marks of how a buffer differs from the last commit, the branch, the revert of the changed stretch under the caret and the changed files from `git status`, git read through the `vcs` module), all polled on the host's tick. The runtime and the buffer are split by concern (`runtime_lsp.zig`, `runtime_dap.zig`, `runtime_syntax.zig`, `runtime_vcs.zig`, `runtime_search.zig`, `runtime_session.zig`, `runtime_marks.zig`, `diff_view.zig`, `runtime_diagnostics.zig`; `buffer_lines.zig`, `buffer_marks.zig`, `buffer_search.zig`, `buffer_completion.zig`). The buffer is a `BufferOf(ChunkTreeText)` (`text_chunktree.zig`, a B+tree rope), with the flat `Text` kept as the reference storage and both held to `conformance.zig`; placeholders inside are whole-text scans and ASCII-only case mapping, while saves are atomic (a temporary file and a rename, permissions kept) and a directory watcher says when the disk or git changed. The session (the open files and the focused one, restored at start in both editors), user markers (line marks with notes, kept in `.lcod/marks.zon`) and the diff view (the file against its commit as hunks) live in the same runtime. Unit tests, including ones that inject an out-of-memory error at every allocation. |
| `src/syntax/`, `vendor/` (module `syntax`) | Tree-sitter for one document, ported from zcod: the vendored C runtime, the thirty-six languages' grammars as pinned dependencies with their highlight queries, a parser wrapper that reads the text in chunks, takes edits as byte ranges and parses in slices against a step budget (no clock read), and the resolution of overlapping captures. Unit tests; files over 2 MB are left plain. |
| `src/rpc/` (module `rpc`) | What a language server and a debug adapter share, ported from fcod: `Content-Length` framing with a 64 MiB cap, a small `json` reader, a PATH probe before a spawn so a missing program leaves no zombie, and `Transport`, a program on pipes pumped in non-blocking rounds, on posix and Windows. |
| `src/lsp/` (module `lsp`) | The language-server client, with no editor types in it: the wire format and the UTF-16 conversion, `Session` as a state machine with no I/O (handshake, full-text sync after 150 ms of quiet, diagnostics, completion, hover, definition, references, formatting, rename, code actions, the server's own requests answered), and `client.zig` joining it to `rpc.Transport`. Actions that need `codeAction/resolve` are not done yet. |
| `src/dap/` (module `dap`) | The debug-adapter client, with no editor types in it: `.lcod/launch.zon` (`launch.zig`: several configurations, a default, `${...}` variables, a line and column for a bad file, `render`), `Session` as a state machine with no I/O in the order lldb-dap wants (initialize, launch, breakpoints per file with their conditions and log messages, the top frame of a stop, continue and stepping, adapter output capped at 100 pieces, the adapter's console output as console lines), and `client.zig` joining it to `rpc.Transport`. A stop can also be inspected lazily (frames, threads, scopes, variables, watches, the debug console: `inspect`, `selectFrame`, `selectThread`, `expand`, `addWatch`, `evaluateRepl`), all cleared per stop by a generation. |
| `src/keymap/` (module `keymap`) | Host code both hosts share, not the core: the default leader chord tree (what follows the leader) and the `Chord` state machine that walks it, with labels and availability from the editor's catalog, and shell actions (quit) beside editor actions. The `Ui` ties the shared state together for the hosts: the buffer picker, the file picker, the one-line prompt, the `Finder` behind the palette (F1) and quick open (Ctrl+P), go-to-line, the find bar, the lists that search in files, references and code actions fill, the quit guard, the clipboard, and the mouse click state machine (double click selects a word, triple a line). `overlay.zig` is the one shape of the lists at the bottom of the screen (which-key, buffers, files, the finder): the shared code builds them and each host has one function that draws it. `hover.zig` lays out the hover box (wrapping, placing, scrolling) the same way, and `cli.zig` parses `--version` and `--help`. |
| `src/tui/main.zig` | The terminal editor on libvaxis (`lcod`, `zig build run`): gutter, text, selections and carets, status bar, mouse, resize, the leader (Alt+K, fallback Ctrl+K) with a which-key list drawn from the editor's catalog and dimming what does not apply, the buffer and file pickers, palette and quick open, the find bar, the completion box, hover and the diagnostic word on the status line, breakpoint and execution marks and the git change bars in the gutter, the root folder and the branch in the status line, the hover box, the code action list, the debug pane in the bottom dock and the diff pane in the right dock, prompts on the status row, and the quit guard for unsaved work. All the I/O is the core's `Runtime`, ticked from a timer so changes on disk are noticed while idle; the loop handles every event that is waiting and draws once, and adds up the wheel, so a touchpad's stream does not lag behind; `tests/tui_pty.zig` drives the real binary through a pseudo-terminal (113 scenarios). |
| `src/desktop/main.zig` | The desktop editor on gris (`lcod-desktop`, `zig build run-desktop`), with its own layout and painting on a monospace cell grid: the same leader and which-key list, the same pickers, find bar, completion box and code action list, chords by the character a key types (layout-neutral), the system clipboard, the two text sizes (`Alt+K a i`, `a o`, `a r`), the theme switcher and its reload (`Alt+K a t`, `a l`), breakpoint and execution marks with a tinted execution line, the git change bars, the root folder and the branch in the status bar, the hover box, the debug pane in the bottom dock, the diff pane in the right dock, and the `[CHANGED ON DISK]` mark. The runtime looks at the disk on gris's own timer (`requestFrameAfter`), with no thread, and a tick with nothing new draws nothing. Headless tests cover the gris wiring, the drawing, the key handling and the lists. |
| gris | Own repository (`fugon-gris`), pinned in `build.zig.zon`. Rework list in its `docs/gris-rework.md`. |
| `tests/` | The tools the suite runs on: `fake_lsp.zig` and `fake_dap.zig`, servers for the tests; `tui_pty.zig`, the terminal editor driven through a pseudo-terminal; `zls_real.zig` and `dap_real.zig`, the editor against the real `zls` and `lldb-dap` (`zig build test-zls` and `zig build test-dap`, skipped when they are not installed); `cli.zig`, which runs the built programs with `--version` and `--help`; and `seam_check.zig`, which fails the build when a host or the keymap module names anything below the `Runtime`. |

Not done yet, from the milestones and the open decisions: no tabs, no file tree, no tabs for panes in the window (its splits, gaps, rounded corners, dimming, the controls at a pane's top right corner and drag-and-drop of panes are done; the terminal editor has the same commands, and the docks are done in both editors, the bottom one holding the debug pane while a session runs: see "Next, before the debug pane: docks"), the debug pane is drawn in the bottom dock in both editors (stack, variables, watch, breakpoints, console, output; opens at a session's start, closes at its end; the core's rows and actions, the model in `src/keymap/debug_pane.zig` and the `Ui` side are shared), with conditional breakpoints and logpoints done in the session, the core and both hosts' keys and prompts (`c` and `l` in the Breakpoints tab, 2026-11-23) and the breakpoint list done, and typing to a program from the Output tab (`.input = true`, `i`; a pipe given to `lldb-dap`, Linux only, 2026-12-01), while the thread list still needs its rows in the pane's model; regex flags `i`, `s` and `m` are done and lookaround and backreferences are ruled out by design (the patterns themselves, groups and `$1`..`$9` replacements are in search and replace); folds and text objects are still ahead (bracket pairs, expanding the selection and Enter's indentation come from the tree: `syntax/structure.zig`, `runtime_pairs.zig`, `runtime_expand.zig`, `runtime_indent.zig`; `move.pair` and `select.pair` go to and select the matching bracket); `vendor/tree-sitter` is not yet replaced by the upstream dependency; and from version control: staging and committing (a decision; blame is done, 2026-11-24), and the inline and side-by-side diff modes (the unified pane is in both hosts' right dock, `Alt+K h d`, 2026-11-24); the revert chord (`Alt+K h r`) and the changed-files picker (`Alt+K h f`) are done (2026-11-24). The session keeps the open files and the focused one and is restored in both editors (2026-11-24); the layout (splits, docks) is not saved. The diagnostics list over the open files (`Alt+K l e`) is the problems list: servers report open files only, so a list over unopened files would need the newer `workspace/diagnostic` request. Project-wide replace is done in both interfaces (`Alt+K s e` over `Runtime.replaceInProject`, one undo step per file, buffers left unsaved), and so are code actions (`Alt+K l x`: the list the server's answers fill, Enter applies one) and rename (`Alt+K l n`, across files). The settings file holds the syntax style, auto-close, tab width, format on save, the two save options and the user's leader chords so far; direct key bindings follow.

Prior art, by you, to consult and not to copy blindly (the rewrite is by hand):

| Repository | What it is | Use it for |
|---|---|---|
| `fcod` | A full GUI editor, about 51k lines (0.1.0 preview): multi-caret, tree-sitter (19 grammars), language servers, find/replace, project search, pickers, split panes, terminal panes, file tree, settings, packaging. 239 commits. | The scope of "proper"; `docs/ROADMAP.md`, `docs/design-large-files.md`, `docs/performance.md`. |
| `zcod` | fcod's editing half with no window: text, history, find, wrap, brackets, fuzzy, editor, syntax (tree-sitter), `session.zig`, workspace, picker, a service adapter. About 11.5k lines, 27 commits. | Closest to the core described here. Its `Session` also does layout and a picture, which this separation puts on the interface side. |

## 0.0.1ab and what follows

0.0.1ab is polish on what exists, found by using the editor every day, and a first set of the things a daily editor needs; the user guide describes all of it
and `docs/RELEASE_0.0.1ab.md` lists what changed since 0.0.1a. Done on `dev-agents`:

- The leader tree and the palette, chrome that follows the terminal's colours, syntax styles (quiet, rich, none, six variants each), bracket pairs, expand/shrink
  selection and tree-based Enter, the electric closer, `lcod --embed` (`docs/EMBED.md`) and the screen tool.
- Typing: auto-closing brackets and quotes (wrapping a selection, stepping over a closer, Backspace in an empty pair; in a Rust file `'` after `<` or `&` is
  a lifetime and does not pair), per language kind: a backtick pairs only where it is a quote, a single quote not in markdown or the Lisp and ML family.
- Comments: toggle comment over the lines a multi-line selection touches, in both editors, with the prefix of the file's kind (`//`, `#`, `;`, `--`, `%`
  and the build and ignore file names).
- Files: atomic save (a temporary file next to the target replaces it in one step; permissions are kept, a link is followed), "Save all" (`Alt+K f l`),
  and the two save options, trailing whitespace and a final newline (`trim_trailing_whitespace`, `final_newline`; Markdown keeps its trailing spaces).
  Files whose bytes are not valid UTF-8 open and are written back exactly (each invalid byte is shown as `U+FFFD`, one cell); a file that looks binary
  (a NUL in its first 8192 bytes) is refused.
- A settings file (`settings.zon`: syntax style, auto-close, tab width, format on save), opened from the editor (`Alt+K f c`, which creates it from a template).
- Search: regular expressions (a small engine without backtracking, `regex.zig`) in the find bar, in replacements (`$1`..`$9`) and in search in files; replace
  in files (`Alt+K s e`: every file with a match is edited in a buffer, unsaved, one undo step per file).
- Language servers: format the document (`Alt+K l f`) and format on save, format the selection (`Alt+K l v`), find references (`Alt+K l r`), rename
  (`Alt+K l n`, across files).
- Long lines: the view scrolls sideways with the caret, keeping a few cells of margin, in both editors; a click lands on the
  display cell under the pointer, and what is left of the view is not drawn. Soft wrap is still to do.

Still to do, in the order they are meant to be taken:

1. **Typing code, the edges.** Done (see above).
2. **Saving safely.** Done: files with bytes that are not valid UTF-8 open, show each invalid byte as `U+FFFD`, and are written back exactly; a file that looks binary (a NUL in its first 8192 bytes) is still refused.
3. **The settings file.** Key bindings for leader chords are done (`.bindings`, section 12 of the user guide: new chords, additions to a built-in menu, replacing
   one, `none`, `shell:<name>`, and a bad entry skipped with one line). Direct keys such as `Ctrl+S` are still to do.
4. **Finding things.** Regex flags (`(?i)`, `(?s)`, `(?m)`, the `-` forms and `(?i:...)`) are done; lookaround and backreferences are ruled out by design (the engine never backtracks), pending your word.
5. **Language-server basics.** Format selection is done (`Alt+K l v`: the range of the first selection, the same edits path as the whole document).
   Code actions are done in both editors (`Alt+K l x`: the request for the selection or the caret, the list of the actions with their
   own edit, Enter applying one like a rename's edits, Esc applying none); still to do: `codeAction/resolve` and actions that are only a
   command.
6. **Looking and checking.** A look at the terminal editor in real terminals and at the window (everything so far was seen through `zig build screen` and the
   pseudo-terminal tests); the known gaps of `--embed` are closed: events are a core op, an answer over the frame limit is a `failed` reply ("too big") instead of
   an internal error, `NO_COLOR` is read from the environment, and clicks and scroll are tested. Nothing is left in the embed list. Format, references and rename
   are also tested against the real `zls` (`zig build test-zls`); the real `clangd` has `zig build test-clangd` (one syntax-error test, skipped without `clangd`; written on a machine without it, so it has never been seen to pass).

Items 5 and 6 may move to 0.0.1b.

### Later: splits

Splits (and with them tabs and the file tree, which are the same kind of work) are not in 0.0.1ab, and have to be worked on at some point. What they need, so the
design is not a surprise when it comes:

- **In the core: views.** Today there is one set of carets and one scroll position per document. A split needs *a view*: a window onto one document with its own
  carets, scroll and search state, where two views of one document share the text and its undo history (milestone 4 already says so). The registry then has
  documents and views, and commands act on the focused view. The snapshot is per view.
- **In the hosts: the layout.** The tree of panes, focus, resizing, closing, moving a document between panes, and the chords and mouse that drive them
  (`src/keymap` holds what both interfaces share; the tiling itself is each host's drawing). Splits come to both interfaces together (rule 6).
- **Through `--embed` and the protocol:** a view is a natural grid surface, so a client that hosts the editor (the workspace idea in `docs/EMBED.md`) can show
  several; the protocol's `surfaces` already lets a tool list more than one.
- **Order:** views in the core first (with tests that two views of one text stay consistent through edits and undo), then the terminal's layout, then the window's.

Step 1 is done: views in a buffer. `Buffer` holds the focused view's carets, scroll and search in its own fields and parks the rest
(`addView`, `activateView`, `dropView`); edits, undo and redo move the parked carets and keep their scroll inside the text, so the two
views of one document stay consistent (`src/editor/views_test.zig`, on both storages; the decisions are in `docs/design-views.md`).

Step 2a is done: views in the workspace. The `Workspace` keeps `ViewId -> BufferId`, the focused view (whose document is `current()`), the
view commands (`split`, `close`, `next`, `previous`, `focus`), and retargets the focused view on `buffer.new`/`open`/`next`/`previous`/`switch_to`
while `buffer.close` keeps every pane (`src/editor/workspace_views_test.zig`). Step 2b is done too: the runtime lists the views and takes the
`Snapshot` of any of them (`focusedView`, `views`, `viewBuffer`, `snapshotOf`, `setViewWidthOf`), swapping a parked view in and out of the
document and keeping the buffer's counter steady so drawing one pane does not make the others look changed (`src/editor/runtime_views_test.zig`).

Step 3a is done: the pane tree (`src/keymap/panes.zig`) holds the layout of split views, with split, close, placement, directional neighbours,
resize and exchange as pure geometry (`src/keymap/panes_test.zig`). Step 3b is done too: the shared pane commands are in `src/keymap`
(`Alt+K w`, the `Alt+W` mode, and the pane tree following the core's views). Step 3c is done: the terminal editor draws the panes (one
snapshot per pane's view, the seams between them, which the mouse can drag, the focused pane's completion list, hover box, overlay and cursor),
and its own keys drive them (`Alt+W` then an arrow, `w`, `m`, `Shift+arrow` or `Esc`; `Alt+W s` resizes with the arrows; `Alt+arrows` for the focus;
a click and the wheel follow the pane under the pointer). The window editor is on the reworked gris (`gris.run`), and its panes are the `tiles` module (`src/tiles`, the window editor's own tiling model) behind the same `keymap.panes.Backend` (`src/desktop/panes.zig`): the same keys, a gap, rounded corners and a border (settings), a status bar per pane, dimming of the panes without the focus, and the controls at a pane's top right corner (grab, split down, split right, close) to drag it onto another. `Alt+W m` moves a pane by the keyboard in both editors (2026-11-26): `nextSpot` steps through the five places a pane can take on each other pane, Enter applies the choice (`Layout.move`, or the window's `tiles.State.drop`), and the place is previewed as the drag's in the window and as a `Move here` box in the terminal; a terminal's pane in the window moves too.

### Next: more lists, and lists that stay open

Decided 2026-11-21. The lists a user browses (search in files, references) closed on Enter, so looking at one hit meant searching again. From here
a list of places **stays open until Esc**: Enter opens the place and the list keeps its rows, its filter and its selected row, and the view scrolls so
the caret's line is not under the list. The lists that are a choice (palette, quick open, code actions, the syntax picker, recent files and
directories) still close on Enter. A list opts in with one flag per `FinderKind`. Each item below is one unit (failing tests first, the chord in the
`golden` table, a palette entry, the user guide, both interfaces) and goes through the OpenCode workflow, in this order:

| # | Unit | Chord | Notes |
|---|---|---|---|
| 0 | **done** Lists of places stay open until Esc | - | the flag per `FinderKind`; the caret's line stays visible above the list |
| 1 | **done** Diagnostics list | `l e` | open files, errors first (typing a file name narrows it to one file); next / previous diagnostic commands are not part of it |
| 2 | **done** Recent files | `f e` | Enter closes; saved between sessions in a small state file next to `settings.zon` (50 files; gone files skipped) |
| 3 | **done** Recent directories | `f t` | sibling of `f d` (change root); Enter changes the root; the same state file (20 directories) |
| 4 | **done** Changes list (git hunks of the open buffers) | `h h` | the changed files are in the core (`Runtime.changedFiles`); their picker follows later (`design-vcs.md`) |
| 5 | **done** Breakpoints list | `d l` | Enter jumps to it |
| 6 | **done** Reopen the last list of places | `s l` | search in files or references, as it was |
| 7 | **done** Document symbols (outline) | `l o` | `textDocument/documentSymbol`; fake server and real zls tests |
| 8 | **done** Workspace symbols | `l w` | `workspace/symbol`: a prompt for the text, then the list (not asked as you type: a request per keystroke is for later; tested against the fake server only, not zls) |
| 9 | **done** Implementations, type definitions | `l i`, `l t` | the references list again |

After those, **actions inside the lists** (decided 2026-11-21; first step built: `Tab` on a row opens its menu with close buffer, copy path and copy relative path; more actions such as close all others and save are still to come): the buffer list gets close (and close all others, save), and the file lists (find **Second step built (2026-11-27, ideas from the `lced` prototype):** a letter per row action, open in a split beside or below, copy name, show in file browser, and breadcrumb headers (`Alt+K › text`, `Buffers › a.txt`). **Questions before work is lost (2026-11-28, `src/keymap/guards.zig`):** closing, quitting (the window button too), saving over a change on disk and reloading ask with one key. Not built: save as over an existing file (the core has no command for it). **Also from `lced` (2026-11-28):** copy the current file's path (`Alt+K f y`), a chord for the disk checks (`f w`), the wheel moving a list's selection, going up in the file browser selecting where you were, its size and time columns, and `All`/`Top`/`Bot`/`45%` in the pane's bar.
file `f f`, browse files `f b`) and the buffer list (`b b`) get **copy path** and **copy relative path** (to the root) on the selected row. The
way to reach them (a key chord inside the list, or an action menu on the selected row) is a design question for that step; whatever it is, both
interfaces get it, and the recent files and directories lists use it too.

Maybe later: call hierarchy, a TODO / FIXME list (search in files with a preset pattern), a jump history list.

### Next: status bars, the palette key, paths with suggestions

Decided 2026-11-22; **built the same day**: the pane bars and the global bar (`keymap.status.pane` / `.global`, both interfaces), `Alt+P`, and path suggestions with `Tab` (`keymap/path_complete.zig`, the prompts and the file browser). Each item is a unit through the same workflow, after the lists above.

- **Status bars that only say what they are responsible for.** Today each pane has its own status bar and it shows more than the pane owns (branch, diagnostic word, recording, mode, messages...). The pane's bar becomes small: on the left the file's name, the path relative to the root; on the right `<line>:<col>` and the total number of lines. Everything else moves to **one global status bar** for the window (the root folder with the home folder as `~`, then the branch, the language server and debugger state, recording and selection mode, the message line, the buffer count). Both interfaces; the words come from the shared `keymap.status` so they cannot drift.
- **`Alt+P` opens the command palette** (a direct key beside `F1`). Both interfaces; the palette shows it as the action's keys, and the chord `Alt+K p` stays.
- **Paths with suggestions and `Tab` completion wherever a path is typed:** the open-path prompt (`f p`), change root (`f d`), save as (`f a`), and the file browser (`f b`) filter. While typing, the directory's entries that match are listed under the prompt; `Tab` completes the common prefix (a directory gets its `/`), a second `Tab` cycles through the matches, `Esc` closes the suggestions and not the prompt. One shared completer in `src/keymap` over the core's directory listing (`Runtime.listDir`, so no new I/O in the hosts); relative paths follow the root (no `~`: the editor reads no environment).

Note on global status bar style: no background color neigher in tui nor gui. it must just sit in the bottom.

### Next: more languages (grammar, language server, file detection)

The language table and the Tier 1 and 2 grammars are done (2026-11-22), and so is most of Tier 3: the thirty-six languages in `src/syntax/highlight.zig` each have a row and a grammar, and each one with a server starts it. Injections are done for Markdown (inline text, fences, front matter, HTML blocks) and HTML (`<script>`, `<style>`). Left: CMake and diff from Tier 2, the rest of Tier 3 (HCL/Terraform, LaTeX, Dart, GraphQL, WGSL, Razor), the injections of the languages other than Markdown and HTML, and the line-based files.

**Plumbing (done, one table).** What a language is lives in one table in `src/syntax/highlight.zig`: its name, the language id the server is told, its extensions, its exact file names (`Makefile`, `Dockerfile`, `.bashrc`...), its default server command, the environment variable that replaces it (`LCOD_LSP_<NAME>`, built from the name) and the interpreters a `#!` line may name. `langForPath`, `langFor`, the server table and `languageId` in the runtime, the variables `configureServers` reads and the ones `--help` lists all come from it, so a language is a dependency in `build.zig.zon`, a line in `build.zig` and a row in the table. A test fails when a `Lang` has no row, no grammar, or two languages claim one extension.

**Shebang detection (done, 2026-11-22).** `langFor` takes the first line as well as the path: a name with no extension at all (`deploy`, `configure`, `.envrc`) takes its language from a `#!` line, through `env` and its options, with a trailing version taken off the interpreter's name (`python3.11` is `python`). The interpreters are the table's `interpreters` field. The runtime reads at most 256 bytes from a buffer's start on each service round, in chunks and without allocating, so a shebang typed or deleted changes the parser and the language-server document on the next round. It does not pick a language for a name whose extension says nothing (`notes.txt` stays plain), does not know an interpreter the table does not list, and does not change the extension-only users (auto-close quoting, the comment prefix, trailing whitespace), which still read the name alone. **Left:** injections (a fenced block in Markdown, `<script>` in HTML) and files that need no tree (`.env`, `.gitignore`: a line-based highlighter would be a second path, so for now they are plain).

**Injections (done for Markdown and HTML, 2026-11-22).** A grammar may hold another language: Markdown's inline text is `tree-sitter-markdown-inline` (a grammar that is only injected, not a file language), its fences are the language the info string names, its front matter is YAML or TOML and its HTML blocks are HTML; an HTML `<script>` is JavaScript and a `<style>` is CSS. `src/syntax/syntax.zig` runs the host's `injections.scm`, parses each `@injection.content` with a parser restricted to those ranges (`ts_parser_set_included_ranges`), highlights it with the injected grammar's own query and puts its spans after the host's. The layers are parsed in the same time slices as the text, up to `max_inject_depth` (4), `max_inject_layers` and `max_inject_bytes`; past a limit the text is plain, and a language named that no grammar has is plain. **Left:** the other packages' injections (JSDoc, regular expressions, tagged templates) and the inline grammar's own (`html_tag`, LaTeX), which need their own decision: several would colour inside a comment or a string. Bold and italic (`@text.emphasis` and `@text.strong` in the inline query) need a colour group in both hosts' themes before they can be coloured.

**Tier 1 (done; the ones the author is most likely to open):** Markdown (its block and inline grammars, fences coloured as their language, front matter and HTML blocks), Python (`pyright-langserver`), C# (`csharp-ls`), SQL (no server: dialects differ, highlighting only), JavaScript / TypeScript / TSX (`typescript-language-server`), HTML and CSS (the `vscode-*-languageserver` ones; `<script>` is JavaScript and `<style>` CSS), YAML and TOML (`yaml-language-server`, `taplo`), shell (`bash-language-server`).

**Tier 2 (done except two):** Rust (`rust-analyzer`), Go (`gopls`), C++ (`clangd`; C and C++ each start their own copy), Java (`jdtls`), Kotlin (`kotlin-language-server`), Dockerfile (`docker-langserver`), Makefile (highlighting only: no server), XML (`lemminx`; also `.csproj`, `.svg` and the other XML-shaped files), Lua (`lua-language-server`), PHP (`intelephense`), Ruby (`solargraph`). **Left:** CMake (the pinned release has no generated parser: it needs a pin on a commit that has one, or a generated parser) and diff (its captures `diff.plus` and `diff.minus` have no colour group: it needs an added/removed group in the hosts' themes, a decision).

**Tier 3 (done in part, 2026-11-22):** Swift (`sourcekit-lsp`), Haskell (`haskell-language-server-wrapper --lsp`), OCaml (two grammars from one package: `.ml` and the `.mli` interface; `ocamllsp`), Elixir (`elixir-ls`), Protobuf (`protols`), Nix (`nil`), PowerShell (highlighting only) and GLSL (highlighting only), and SCSS (`some-sass-language-server --stdio`). **Left:** HCL/Terraform (its `v1.2.0` tag and its `main` branch have no `highlights.scm`, so there is no package query to compile against the grammar), LaTeX (its `parser.c` is git-ignored in every tag, so no release ships a generated parser), Dart, GraphQL, WGSL and Razor.

Each language comes with a highlight test, a detection test and a line in README and USER_GUIDE. A grammar that does not ship its generated `parser.c` is not added, except SQL, whose parser comes from its repository's `gh-pages` branch (Decision 3). Every server is optional: a missing one leaves the editor plain (rule 4).

### Next: a list of the languages, and a health check (done 2026-11-22: the core's data and the interface; what is left is below)

`Alt+K l l` (free in the language menu; a palette entry too) opens a list with one row per language of the table: its name, what the build has for it (syntax: always, built in), whether its server is **found** on the machine, whether it is **running** now, and how many open buffers use it. It is the answer to "why does this language do nothing": the editor never shows a missing program as an error (rule 4), so this is the one place where the state is said out loud.

**Done in the interface (2026-11-22):** the list, its rows and the health check (`src/keymap/languages.zig`: `rowText`, `commandLine`, `report`), its Ui part and its row menu (`showLanguagesFrom`, `.languages`/`.language_report`, and `Check health`, `Copy server command`, `Copy install hint` in `row_actions.zig`), and the USER_GUIDE section; both hosts draw it through the shared finder. **The core's data is done too (see below). What is left:** looking at it in both editors by hand (the pty test that `Alt+K l l` lists every language and runs the health check from a row's menu is in `tests/tui_pty.zig`).

- **Row actions** (`Tab`, the menu lists have already: `row_actions.zig`): `Check health` (the report below, as a list of lines, one per check), `Copy the server command`, `Copy the install hint`. Enter on a row does `Check health`.
- **The report for a language:** syntax (the grammar loads and its query compiles: a build fact); the server command (from the table, or from `LCOD_LSP_<NAME>` and which of the two is in force), whether the program is on `PATH` (the same probe `rpc` runs before a spawn: a `stat` of each entry, no process is started to answer); the server's state this session (not started, running, failed to start, went away); if it is running, the features it said it has in its `initialize` answer (completion, hover, definition, references, rename, formatting, code actions, symbols), which says why `Alt+K l r` does nothing for one server and works for another; whether servers are off (`LCOD_NO_LSP`); the debugger (`LCOD_DAP` or `lldb-dap`: found or not, and for which languages debugging makes sense); git, for the branch and the change marks. Each failing line has a hint, the same one `Copy the install hint` copies (`npm i -g typescript-language-server typescript`, `pip install pyright`, `dotnet tool install -g csharp-ls`...): a `hint` field in the language table, next to `server`.
- **In the core (done 2026-11-22),** as data (rule 2): `Runtime.languageHealth` gives one `LanguageHealth` per language (counts, the command and where it came from, found, state, the advertised features as a small set, the hint) and `Runtime.toolHealth` the debugger, git and the servers' switch. A check never blocks: the probe is a handful of `access` calls on the host's `PATH` (kept by `configureServers`), the state is already in the runtime's server table, and the session now keeps the capabilities its `initialize` answer advertised (as a small set of flags, not the JSON). Nothing is started, and only the returned slice is allocated. A host builds the list and the report from it with the shared list code in `src/keymap`; both interfaces have it now. No new command in the catalog is needed unless the list is wanted as an action for the palette's sake (then one, named as the exception).
- **Tests:** a fake `PATH` folder with and without an executable (found / not found), `tests/fake_lsp.zig` for running / failed / went away and for the advertised features, the report's lines in order, a language with no server (SQL) saying "highlighting only" and not "missing", and a pty test that `Alt+K l l` lists every language and Tab on a row shows the actions.
- **Not in the first version:** starting a server from the list, installing anything, per-language settings.
- **Saying why a server failed (done 2026-11-22).** Found when a pip `pyright-langserver` made for Python 3.14 shadowed the npm one and died at once (`ModuleNotFoundError: No module named 'pyright'` on its standard error): the list said `failed to start` and the cause was only visible by running the command by hand. The transport now opens the server's standard error on POSIX, keeps its first bytes (`rpc.Transport.stderrText`, capped by `stderr_keep`), reads and drops the rest so a chatty program cannot block, and the runtime keeps the first line of it with the server (cut at a newline, at most `said_max` bytes, control bytes as `?`, trailing blanks off) for the health check: `server said: ModuleNotFoundError: No module named 'pyright'` under `server failed to start`. `rpc.program.whereIs` names the copy that runs and counts the others, so the report says `runs from {path}` and `{n} more on PATH behind it (which -a {program})`; a server is started from that same resolved copy. Tests: the fake server that prints a line to standard error and exits, a server that writes a megabyte there, and two fake executables on a test `PATH`. **What it does not do:** there is no exit status (only the program's words), and on Windows the standard error is still not read (`stderrText` is empty there), so a server that dies there says only `failed to start`.

### Later: the debugger's launch configuration in `.zon`, and a default when there is none (done 2026-11-22, except three pieces)

**Done (2026-11-22).** The debugger reads `.lcod/launch.zon` and no longer reads `launch.json`: several configurations, a `.default`, `${workspaceFolder}`, `${file}`, `${fileDirname}` and `${fileBasenameNoExtension}`, and a bad file says `launch.zon:LINE:COLUMN: ...`. `Runtime.launchList` is the data the picker is built from (the current buffer's language first, then the others, each in file order, with the default and the one run last), and `Runtime.launchPlan` says what `F5` would do. `debug_start_with`, `debug_start_builtin` and `debug_create_launch` are in the catalog. `launch_default` (`ask`, `create`, `builtin`, `off`) decides what happens with no file, and the built-in default exists for Zig, Rust (from `Cargo.toml`'s `[package]`), C and C++ (`src/editor/launch_default.zig`). A configuration's adapter comes from its `.language` (or the current buffer's), its own `.adapter`, or `LCOD_DAP` (`Runtime.debuggerCommand`). The runtime tests are `src/editor/runtime_launch_test.zig`, `src/editor/runtime_debug_test.zig`, `launch_default.zig`'s own, and the settings and language-table tests.

**Done (the launch picker, 2026-11-22).** `Alt+K d s` always opens it, and `F5` opens it when it cannot choose: a row per configuration, the current buffer's language first, `{name}  {language or any}  {program}`, the default and the one run last marked and the last used selected. `Enter` starts that configuration (`debug_start_with` with its file index), `Tab` offers `Start`, `Copy program path` and `Open launch.zon`, and `Esc` closes it. With no file it offers `Run the built-in default for {language}` (from memory) and `Create .lcod/launch.zon for {language}` (writes it, then shows the new row); a language with no default has neither. `F5` continues a stopped program, else runs the last or default configuration, and with no file does what `launch_default` says (`ask`: the picker; the others: the runtime's start); `Alt+K d r` is `F5` when nothing is stopped. The shared list is `src/keymap` (`Ui.showLaunchPicker`, `row_actions.zig`), the data is the core's; the tests are the end of `src/keymap/row_actions.zig` and a pty test in `tests/tui_pty.zig` (`Alt+K d s`, the two rows, Down and Enter on the second, Esc).

**Left.** What the plan below still asks for, beyond this unit: per-language adapters other than `lldb-dap` (the language table's `debugger` column: Go, Python, C#, JavaScript and TypeScript), the `launch.json` converter, and the per-language debugger line in the health report (`Alt+K l l`). The plan the unit was built from:

- **`.lcod/launch.zon` instead of `launch.json`.** A `.zon` file, as the settings file already is (`settings.zig` has the reader to build on: a struct, comments, trailing commas, no quoting of keys). Several configurations, not only the first: `.{ .configurations = .{ .{ .name = "main", .language = "zig", .program = "${workspaceFolder}/zig-out/bin/app", .args = .{ "--verbose" }, .cwd = "${workspaceFolder}" } } }`. `name` and `language` are optional, `program` is required, as today; `${workspaceFolder}` stays and `${file}`, `${fileDirname}` and `${fileBasenameNoExtension}` (the current buffer's) are added; the core reads no environment, so no `${env:...}`. A bad file says where (line and column, from the `.zon` parser) instead of only `bad launch file`.
- **`Alt+K d s` opens a launch picker** (decided 2026-11-22; the shared list code, like the language list, so both interfaces get it): one row per configuration of `.lcod/launch.zon`, `{name}  {language}  {program}`, the ones for the current buffer's language first. `Enter` starts that configuration, `Tab` on a row offers `Start`, `Copy program path` and `Open launch.zon at this entry`. `F5` (and the palette's "Start debugging") starts the configuration used last in the session without asking, or the one `.default = "name"` names at the top of the file, or the file's only configuration, and opens the picker when there are several and none is chosen (and when there is no file: see below); `Alt+K d s` always opens it. `Alt+K d s` with one configuration still opens the picker (one row): that chord always does the same thing.
- **When there is no launch file** (today's message): the picker still opens, with rows for what can be made instead: `Create launch.zon with a default for {language of the buffer}` (writes it, then the picker shows the new row) and `Run the built-in default for {language}` (from memory, writes nothing); and a setting, `launch_default`, decides what `F5` does without a file: `ask` (opens that picker; the default), `create` (write the default file and say so, `created .lcod/launch.zon: check the program`, then start it), `builtin` (run the language's default configuration from memory, writing nothing), `off` (say there is none, as today). The default configuration is per language, from the language table as `server` is: the adapter, and a `program` guessed from the project (Zig: `zig-out/bin/<root folder name>`; Rust: `target/debug/<name from Cargo.toml>`; C and C++: `a.out` or the first `add_executable` of a `CMakeLists.txt`; Go: `go run` is not a debuggable program: `dlv debug`'s own request; Python: the current file under `debugpy`). A guess that finds nothing leaves `program` as a clearly marked placeholder in the created file and does not start.
- **The adapter belongs to the language and to the configuration.** Today one adapter (`lldb-dap`, `LCOD_DAP`) serves everything, which only fits native code. The table gets a `debugger` column (command and arguments, like `server`: `lldb-dap` for Zig, C, C++ and Rust; `dlv dap` for Go; `debugpy`'s adapter for Python; `netcoredbg --interpreter=vscode` for C#; `js-debug` for JavaScript and TypeScript), a configuration may name its own with `.adapter = .{ "lldb-dap" }`, and `LCOD_DAP` stays the override for all of them. The health report (`Alt+K l l`) already has a debugger line: it becomes per language (found or not, and the install hint).
- **Old files.** `launch.json` is no longer read. If only that exists, the message says so and offers (a palette entry, "Convert launch.json to launch.zon") to write the `.zon` from it, since its shape is small (`program`, `args`, `cwd`, `name`); open question: whether to read it for one more release with a note.
- **Tests:** the `.zon` parser (good files, comments, several configurations, a bad one with its position, `${...}` variables), the picker (rows and their order by language, `Enter`, the `Tab` menu, `F5` with a last-used or `.default` configuration and with neither), each `launch_default` mode with a temporary root (the file created with the guessed `program`, not overwritten when it exists, nothing written for `builtin` and `off`), the guesses for each language from small fixture projects, the fake debug adapter (`tests/fake_dap.zig`) for the start with a built-in default, and a pty test of the picker (`Alt+K d s`, Enter, Esc).
- **Both interfaces or neither (rule 6):** the picker is shared list code in `src/keymap`; the core gets `Runtime.launchDefault`-like data (the configuration to create or run, and the file's text), not a prompt.

### Done: font sizes in the desktop editor (decided 2026-11-22, done 2026-11-22; first of two, the themes follow)

Done: the two settings, the two faces, the keys and their leader chords (`Alt+K a i`, `a o`, `a r`) and palette entries, the layout in two sets of metrics, and the headless tests. What is left: the shell's own font family (today the chrome is the monospace family at `shell_font_size`), which belongs to the themes step below.

Desktop only; the terminal editor has nothing to do here (the terminal owns its font). Two sizes, because what a person reads in a buffer and the editor's own chrome are not the same size to choose:

- **`font_size`** (the buffer views: the text, the gutter, the carets and selections, the line marks) and **`shell_font_size`** (everything else: the pane bars and the global bar, the lists, the prompts, the hover box, the which-key list, the completion list's text). Both are settings in `settings.zon`, in logical pixels, `font_size_min` to `font_size_max` (8 to 48), both 13 by default (what is drawn today). The core keeps them in `Settings` like the other look settings; the terminal reads and ignores them.
- **gris already does the hard part:** `gris.Fonts` has two faces (`sans`, `mono`) and `Context.setFontSize(role, px)` reloads one in place, so the `*Font` pointers the draw code holds stay valid. The window asks for `mono` at `font_size` (the buffer) and for `sans` as the monospace family at `shell_font_size` (the chrome stays monospace; a family of its own belongs to the themes step).
- **`Ctrl+=`, `Ctrl++`, `Ctrl+keypad plus` make the buffer text bigger, `Ctrl+-` and `Ctrl+keypad minus` smaller, `Ctrl+0` back to the setting**, by the character the key types (a Spanish keyboard has `+` on a key of its own), one pixel a step, clamped to the range. They never change the shell's size. The change lasts for the session: the settings file is only ever written by the person. Each also has a leader chord (`Alt+K a i`, `a o`, `a r`: an `appearance` menu, which the themes will join) and a palette entry (`Bigger text`, `Smaller text`, `Reset text size`), host actions like opening a list; the terminal answers them with `the terminal's font is the terminal's`.
- **Layout:** two sets of metrics. A bar's height, the lists' rows, the prompts and the hover box follow the shell's line height (`barHeight(shell)`); the rows of a pane, the gutter's width, the caret, the selection, the click-to-cell mapping and the width the core is told (`Runtime.setViewWidth` and the rows a view shows) follow the buffer's. A change of size makes the host measure again and tell the core again before the next frame. `Layout.computeWith(window, buffer metrics, shell metrics, lines)` is the pure part; the old `Layout.compute(font)` stays for the tests that use one font.
- **Keys to check first:** `gris.Key` has `minus`, `equal`, `kp_add`, `kp_subtract` and `n0`, and the key event carries the typed character: the host decides by the character first, then by those keys.
- **Tests:** the settings (the two fields, their ranges, the template), `Layout.computeWith` with two different sets of metrics (bars follow the shell's, rows and gutter the buffer's), the key decision as a pure function (`+`, `=`, keypad, `-`, `0`, with and without Shift, a layout where `+` needs Shift), the step and the clamp, and headless desktop tests through the real loop: the keys change the mono face's size by one and leave the sans face alone, the rows a pane shows follow the buffer size, the bar's height follows the shell size, `Ctrl+0` returns to the setting, the palette and chord entries do the same, and nothing breaks at the smallest and the largest size or in a tiny window.

### Themes in the desktop editor (first version done 2026-11-22; the overrides and the rest are later)

**First version (done 2026-11-22):** the built-in pair `dark` and `light` (the look the window has always had, and a light palette derived from its `Theme`), theme files `themes/<name>.zon` (`theme_file.parse`, with the built-in pair as their bases), the switcher (`Alt+K a t`: the built-ins and the files found, the current one marked and selected, a bad or missing file named in one line while the theme in force stays), and the reload (`Alt+K a l`: re-reads the current theme from its file without restarting). Both interfaces answer the chords; the terminal says themes are a window editor feature. **Syntax and comment colours per theme (done 2026-11-23):** `Theme` gained the optional `.syntax_keyword`, `.syntax_string`, `.syntax_number`, `.syntax_function`, `.syntax_type`, `.syntax_operator` and `.comment` (null: the shared hue table), and a theme file names each as a hex string. `derive` uses a named colour as the colour before the guard: exactly when it reads on every surface it is drawn on, otherwise with only its lightness moved (the hue kept) as little as it takes, in the direction of the theme's text. This closes the "syntax hues" open point. **Left for later:** the overrides of the other tokens (the panes, the bars, the status colours; the last step below), `theme = "system"` following the desktop's dark/light preference, a reload of `settings.zon` itself (the reload is of the theme only), a font family of its own for the shell (today the chrome uses the monospace family), and the swatches list (every token, its contrast ratio).

The terminal editor's chrome follows the terminal's own colours and stays that way (no built-in themes there). The window has more freedom, and more to configure (borders, gaps, pane backgrounds, dimming), so its theme is a system of its own. The strategy:

- **One base colour, everything else derived.** The theme starts from a **background colour**. The colours of the other surfaces (the pane body, the gutter, the bars, the lists and popups, the borders, the unfocused panes' dimming, the selection and match backgrounds) are computed from it by a blend with a named operation (multiply, screen, a plain mix) and a few parameters, which are the values to play with. A pure module (`src/desktop/theme.zig`) builds a `Palette` from the base and the parameters, deterministically: every colour the draw code uses today (the `colors` struct in `src/desktop/main.zig`) is a field of it, and the draw functions take a `*const Palette` instead of reading constants.
- **A readability guard for glyphs.** The colours text is drawn in (the syntax groups, the dim text, the badges, the gutter numbers) are checked against the surface they sit on, by contrast (relative luminance), and nudged lighter or darker until they reach a minimum (a higher one for the text, a lower one for the dim text; named constants with their reasons). It is applied when the palette is built, so no theme can make the text unreadable whatever the base is; a test over many bases (including very light, very dark and saturated ones) checks that no text colour comes out below its minimum and that a base that is already readable is left alone.
- **Overrides come after that.** The syntax and comment colours are already a theme's own (done 2026-11-23); the other tokens can be overridden by hand (the panes, the bars, the status colours), and the guard still applies to what is overridden unless it is switched off for that field.
- **Built-in themes and theme files (decided 2026-11-22).** The window ships a **pair of built-in themes, `dark` and `light`**, and every other theme is a **`.zon` file** the person adds: `themes/<name>.zon` next to `settings.zon` (the same folder rules as the settings file: `LCOD_CONFIG`'s folder, else `XDG_CONFIG_HOME/lcod/`, else `~/.config/lcod/`). The built-ins are not special: they are values of the same `Theme` struct the files are parsed into (the base, the foreground, the accent, the elevation steps, the syntax hues, the guard's minimums, later the overrides), written in the source as data and covered by the same tests, so a file is a copy of a built-in with other numbers. `settings.zon` names the theme to use (`.theme = "dark"`, `"light"` or a file's name; `dark` by default). A file is read with the same care as the settings file (`rpc.zon_guard`: a size and nesting bound; unknown fields ignored; a bad file gives one line with its position, `themes/x.zon:3:5: ...`, and the editor keeps the previous theme, never a broken one). A file may name another theme to start from (`.base = "dark"`) and give only what differs: that is where the overrides of the last step live too. The switcher (a list: the built-ins and the files found, the current one marked) is shared list code under `Alt+K a`; the reload command re-reads the settings and the files. Still open: whether `theme = "system"` follows the desktop's dark/light preference. (Done 2026-11-23: a theme file names its own syntax hues and comment colour.)
- **The theme-file step (done 2026-11-22).** `src/desktop/theme_file.zig` is the pure reader of `themes/<name>.zon`: a private shape with every field optional, `dap.zon_guard` and a 64 KiB byte bound before `std.zon`, `#rrggbb` or `#rgb` colours, `.base` (`dark` when the file says nothing), surface steps from -0.5 to 0.5 and minimums from 1 to 21, unknown fields ignored, and one line (`themes/x.zon:3:5: ...`) for a bad file. `Settings.theme` names the theme (`.theme = "dark"` by default; checked only for file-name shape: no folder, no `..`, no leading dot, no `.zon` extension, at most 64 bytes). `Runtime.themeNames` and `Runtime.readTheme` list and read the `themes` folder next to the settings file, so the hosts still do no file I/O. **Then (done 2026-11-22):** `theme.derive` (the palette from a theme), the switcher under `Alt+K a`, and applying a chosen theme in the window (a bad file says so and keeps the previous theme).
- **Evaluation of this strategy (2026-11-22), and what it changes.** The shape is right (one input, derived surfaces, a guard, overrides last, and the refactor first). Six things to settle before the maths:
  1. *Multiply only darkens* (a result is never lighter than its inputs), so on a dark base it cannot make a surface lighter than the base, and dark interfaces raise their surfaces by making them lighter. Keep multiply for **dimming** (the unfocused panes) and derive surfaces with a small set of **elevation tokens**: a step in lightness (and a little chroma) from the base, towards the foreground (lighter on a dark base, darker on a light one), each token with its own tunable step (gutter, bars, lists, popups, selection, borders).
  2. *Do the arithmetic in a perceptual space* (OKLab/OKLCH: about forty lines), not in encoded sRGB, where equal steps look unequal and mixing gives muddy hues; the guard then moves **lightness only** and keeps the hue.
  3. *The background alone is not enough input:* a **foreground** (derived by default: black or white by the base's luminance) and an **accent** (caret, focus border, selection, badges) are the minimum; the **syntax hues** come from a small hue table at a fixed lightness and chroma, which the guard adjusts per surface, so they follow the theme too — and a theme that names its own syntax and comment colours uses those instead (done 2026-11-23), the guard moving them the same way.
  4. *The guard works on pairs and on the final colour:* every text colour against the surface it is actually drawn on (the pane, the bar, the selected row of a list, the selection and match backgrounds, the tinted execution row), after the dimming of an unfocused pane (so it runs on the composited colour, or the dimming runs first). Surfaces need a guard of their own: neighbouring surfaces and borders keep a minimum difference (about 1.1 to 1.3 in contrast ratio) or the pane structure vanishes.
  5. *A mid-grey base is the worst case:* neither black nor white text reaches 4.5 on a base of about 18% luminance. The policy: when the target cannot be reached, take the best of black and white and say so (the property test asserts "at least the minimum, or the best possible"), never loop or return a worse colour. The metric (the WCAG ratio to start) sits behind one function so APCA can replace it; the minimum can later depend on the font size (smaller text, higher minimum), which ties this to the font sizes.
  6. *Iterating on values needs a live loop:* a command that reloads the settings (and so the theme) without restarting, and a **swatches list** (every token, a sample of its text on its surface, its contrast ratio) built with the shared list code: the preview, a way to see a failing guard, and a headless-test target.
  Alternatives considered: hand-made palettes plus the guard (more control, more files, no single knob) and a derivation of every colour from several free inputs (flexible, hard to keep readable); the elevation tokens above are the middle way and keep "play with values" to a handful of numbers.
- **Order of work:** (1) the `Palette` type and the existing colours moved into it unchanged, no visible change (done: `src/desktop/theme.zig` holds the `Palette`, one field per colour the window draws, and `dark`, the look the window had before themes, and the draw code reads it, never a colour of its own); (2) the derivation from a base, with the guard on the pairs, done in `src/desktop/theme.zig` (`Theme` with the fitted dark numbers, `derive`, the built-in `dark_theme` and `light_theme`, and `pairs`: every one through `ensureContrast`, surfaces moved further from the base, repeated while anything moves); (3) the guard is part of (2) now; what is left is the theme file and the settings that name it, the switcher, and the overrides. The arithmetic behind both is `src/desktop/color.zig`: OKLab/OKLCH, WCAG contrast, the elevation and multiply of surfaces, and `ensureContrast`, which moves only the lightness and, for a middle-lightness background that cannot give the minimum, answers the better of black and white and says it did not reach it.
- **Tests:** the derivation (same input, same palette; the parameters move the colours the way the names say), the guard (properties), the settings parser, and headless desktop tests that a theme change repaints the pane and the bar and that the pixels read back are the palette's.

- **Known limit of the first version (2026-11-23):** the built-in `dark` is applied as the exact `theme.dark` palette the window always had, not as `derive(dark_theme)` (which is close to it, within the tolerances of `theme.zig`'s tests): fourteen older headless tests assert its exact colours. So a theme file with `.base = "dark"` and no other field looks very slightly different from the built-in dark. To unify: make `theme.dark` itself `derive(dark_theme)` (the golden test of the old values becomes "dark is the derived one") and let the pixel tests follow.

- **To watch: key latency grows with the file while the syntax colour is on (2026-11-24, `scripts/bench.py`, 0.0.3a ReleaseSafe, terminal editor in a pty, 120x40).** Median ms from a typed character to the first byte of the repaint: 20 KB 7, 200 KB 59, 1 MB 294, 2 MB 593 (the colour stops above `syntax.max_bytes`, 2 MiB); a 20 MB file, with no colour, answers in 0.9 ms. So the text storage is not the cost: something about the colour (the reparse, the highlight over the file, or the snapshot's spans) works on the whole file per keystroke, about 0.3 ms per KB. Memory with colour: 10 MB at 20 KB, 69 MB at 1 MB, 130 MB (peak 230) at 2 MB; 32 MB at 20 MB without it. Start is about 1.03 s for every file, so it is not the file: probably the wait for the terminal's answer to its queries. A 10 MB single line takes 90 ms per key and per PageDown. Idle CPU is 0.0 to 0.2% everywhere. Window not measured. The numbers are in `x/reports` only for this run: rerun the script to compare.
- **To watch: memory and idle CPU (2026-11-23).** Measured on the terminal editor in a pty (the core is shared): ReleaseSafe 6 MB with no file, 9 MB with a 20 KB `.zig`, 22 MB with a 190 KB `.zig` (the syntax tree and its spans cost about 1.2 MB of heap; the rest of the growth is the text, the highlight and the allocator's slack), idle CPU 0.0%; Debug is about 9 MB more. The desktop editor was reported at 25 MB -> 100+ MB (Debug) after opening a `.zig` file: the core cannot account for that, so look at the window side (glyph atlas and texture growth, per-frame arenas, frame retention) with a headless measurement. Idle CPU in the window must be 0%: `Desktop.step` asks `cx.wakeAfter(0.25)` every turn, so the window wakes four times a second to poll; make it sleep until the next real deadline (file watch, language server, git) or an event. **Measured again 2026-11-24 (window, ReleaseSafe, idle, a small `.zig`, zls running):** 67 MB with no file (the window itself: fonts, glyph atlas), +6.5 MB for a 118 KB file, +18 MB for a 211 KB file (about 85 bytes per source byte, the same ratio as the terminal: it is the core's placeholder buffer and syntax data, not the window). Idle wake-ups were 12 a second (0.5% CPU: each wake runs three loop turns); `Runtime.idleWake` now sleeps a second when a language server runs and the user has done nothing for 3 s, and half a second with no server, which gives 3 a second and about 0.1% CPU. **Done (2026-11-24):** the window sleeps on the descriptors of the language servers' and the adapter's pipes (`Runtime.watchFds` into gris's `Context.setWatchFds`; the pinned gris has had it all along) and on an inotify watch (`Runtime.watch`, on the open files' directories, the project root and the git directory). `poll` looks at the disk and at git only when the watcher says something changed, and `idleWake` returns the 30-second safety net instead of a timer (a git event inside its interval makes it return the time left, at least 50 ms). Measured on the window (ReleaseSafe, idle, a small `.zig`): with zls running 6 wake-ups in 60 s and no CPU ticks, with no server 0.3 wake-ups a second and no CPU ticks, which is 0%. Where there is no inotify (macOS, Windows) or a directory could not be watched, the old timers stay. The disk checks can be switched off (`settings.disk_checks`, palette entry, a dot in the status bar). The text storage is a placeholder and will be reworked before 0.1.0.

### Next, before the debug pane: docks (decided 2026-11-23)

The tiling area gets **three docks around it, left, right and bottom, empty by default**, in both interfaces. They are the place the debug pane's sections (call stack, variables, watch, breakpoints, output), a file tree later, and any other pane that is not a buffer will live, so each of those is added as content for a dock and not as its own layout work. This is the model of the `fgn` repository's desktop (`desktop/tiling.zig`, `desktop/guide.zig`), taken over here.

- **Keys:** `Alt+1`, `Alt+2` and `Alt+3` show or hide the left, right and bottom dock; `Alt+Shift+1/2/3` send the focused dock's pane to another dock; **`Alt+arrows` move focus to the neighbouring pane, tile or dock, as they do between buffer views** (a dock takes focus like any pane). Each also gets a leader chord and a palette entry, as the guide's keyboard facts require (the digits with Alt may not arrive on every layout or terminal). A dock is resized by its divider (mouse in the window; the same step keys the splits use in the terminal).
- **Both interfaces or neither (rule 6):** the model is pure and lives where the splits do: `src/tiles` is the window's tree and its pixel layout, so the docks join it there (three optional slots around the tree, a size and a visible flag each, drop rules), with the same ideas for the terminal's own layout in cells; the shared parts (the keys, the chords, which dock holds which content) go in `src/keymap`. The core knows nothing of docks (rule 2); it only offers what a dock shows (the debug sections as snapshot data) when that exists.
- **What a dock holds:** one pane at first, picked from a list of what suits a dock (nothing yet but a placeholder that says it is empty, then the debug sections, then a file tree). Hidden docks keep their pane and their size; an empty dock shown is an empty area, not an error.
- **Saved with the layout** if and when the layout is saved (the splits section decides that); until then docks start hidden.
- **Tests:** the layout with docks shown and hidden (the tiles keep every pixel the docks do not take, nothing overlaps, sizes clamp at a minimum), focus movement with `Alt+arrows` through tiles and docks in every direction, moving a dock's pane, the keys and chords, and the terminal driven through a pty for the same.
- **Order:** the model and its tests in `src/tiles`, then the window (drawing, dividers, drag), then the terminal, then the keys; then the debug pane becomes the first content.
- **Status (2026-11-23): done in both interfaces.** `keymap.panes.DockState.room` cuts the three docks from the room (left, right, then the bottom between them; a gap, the size kept between `dock_min` and the share, 0 when the area cannot hold it), and the window's `tiles` model has the same three docks with `toggleDock`, `moveDock`, `dragDivider` and its own `min_dock`/`max_dock_share` clamp. The shared dock commands (`dock_toggle`, `dock_send`, `focus_toward`, `resize`) run through each layout's backend: the terminal's `cell_docks` and the window's `Tiles.dock_vtable` over `tiles.State`. The six `Alt+K w d`/`w o` chords and the palette entries work on every layout; `Alt+1/2/3` show and hide the docks in both editors (`Alt+Shift+1/2/3` sends, where the key can be told: the terminal on a US layout arrives as `Alt+!` and needs the chords, the window reports the digit with Shift). `Alt+arrows` move the focus between panes and docks; Esc (or a click in a pane, or the pane's grab bar) leaves a dock; a click in a dock focuses it; the window drags a dock's divider with the resize cursor; and while a dock has the focus typing, Enter, Backspace, Delete, Tab and pastes go nowhere in either editor. An empty dock is drawn with its name and `empty` (the terminal on its own background, set apart by the seams; the window as a rounded, bordered surface like a pane, dimmed by `pane_dim` without the focus). The bottom dock holds the debug pane while a session runs (`docs/design-debug-pane.md`); the left and right docks are still empty. The terminal's pty tests cover the keys, the focus and the typing; the window's headless tests cover the same, the drawing, the mouse and the light theme. **Left: what else a dock holds** (a file tree) and **saving the layout** (docks start hidden until the layout is saved).

### Toward daily use: what is missing (2026-11-23)

Both editors are close to usable every day. This is the list of what is left, ranked by how often it would get in the way. Most of it is built now; each item says what is done and what is left, and each new piece became its own section when it started. Whether the editor stages and commits is **not decided** (see Version control, 3).

**Essential**

- **Debugging** (today: gutter marks, a status line, the launch configuration and picker, and the debug pane in the bottom dock of both editors with its stack, variables, watch, breakpoints, console and output tabs; what is left is below).
  Breakpoints the adapter could not place are shown (2026-11-23): the session remembers each breakpoint's adapter id and whether it was verified
  (`Session.breakpointVerified`, `unverifiedCount`), the gutter draws such a breakpoint hollow (`Row.breakpoint_unverified`) in both interfaces,
  and a program that ends without ever stopping says how many had no code and where (`exited with code 0 without stopping: 1 breakpoint had no
  code (a.zig:8)`).
  1. A **debug pane in the bottom dock** (see "Next, before the debug pane: docks"), shown only while a session is alive and hidden when it stops: call stack (a click jumps to the frame), variables (scopes, expandable), watch (expressions the user adds), breakpoints (list, go to, remove), the debuggee's output, and threads when there are several. Done 2026-11-23 in the session, the core, the shared pane model and both hosts (the halves below); left: the thread list's rows.
  2. Step controls (in, over, out, continue) on keys and as leader chords: done (`F5`, `F10`, `F11`, `Shift+F11`, `Shift+F5`, and `Alt+K d c/n/i/o/x`).
  3. An evaluate prompt or debug console: done (`e` in the Console tab). Good to have and still to do: variable values inline at the stopped line.
  4. Conditional breakpoints and logpoints: done in the session, the core and both hosts' keys and prompts (2026-11-23). A breakpoint carries a condition or
     a log message (a logpoint prints it as a console line and does not stop): `Session.setBreakpointSpecs` sends and remembers both
     (`condition`, `logMessage`), the buffer keeps them keyed by the breakpoint decoration's id so they follow edits, and `Command.debug_inspect`
     `breakpoint_condition` / `breakpoint_log` set them, with `BreakpointRow.condition` / `log_message` and `Row.breakpoint_kind` for a host
     (`session_condition_test.zig`, `runtime_breakpoint_details_test.zig`). In the Breakpoints tab, `c` asks for a condition and `l` for a log
     message (`1ef8e95`).
  5. Debug adapters beyond `lldb-dap` (Python, Go...): already listed under the launch configuration.
  Session half of 1: done (2026-11-23), in `src/dap/session.zig` (`inspect` and what follows: frames, threads, scopes, variables, watches, console; `docs/design-debug-pane.md`).
  Core half of 1: done (2026-11-23), in `src/editor/runtime_dap.zig` and `src/editor/debug_panel.zig` (the rows `Runtime.fillDebugPanel` fills,
  `Runtime.debugPanelVersion`, and `Command.debug_inspect`: inspect, frame and thread selection, expansion, watches, the console; `runtime_debug_panel_test.zig`).
  Model half of 1: done (2026-11-23), in `src/keymap/debug_pane.zig` (the sections, their rows and notes, the cursor and its scroll, and the key
  effects; `debug_pane_test.zig`).
  Shared Ui half of 1: done (2026-11-23), in `src/keymap/ui.zig` (`debugSync` refills from `debugPanelVersion`, opens the bottom dock for a session
  without the focus and closes only the dock it opened, tells the core `panel` only when what is shown changes; `debugView`, `debugOwnsKeys` and
  `debugKey`; the watch / evaluate prompts' Enter runs `watch_add` / `eval`; `ui_debug_pane_test.zig`).
  Drawing the pane in both hosts' bottom dock is done (2026-11-23), from the model's rows.
  The **breakpoint list** is done in the core and the pane's model (2026-11-23): `DebugPanel.breakpoints` holds every breakpoint of the open files
  with or without a session (`Runtime.fillDebugPanel`), the version follows a cheap fingerprint of the marks after every command and edit, and
  `debug_inspect.goto_breakpoint` / `remove_breakpoint` open the row's file at its line and take the mark off its buffer (telling the adapter when
  there is one); the pane's Breakpoints tab draws them, with `Enter` and `Delete` (`runtime_breakpoint_rows_test.zig`). Conditional breakpoints and
  logpoints are done in the session, the core and both hosts (2026-11-23; see item 4). The thread list still needs its rows in the pane's model.
- **Version control** (today: gutter marks, the branch, next and previous change, the revert chord, the changed-files picker, and the diff view in both hosts' right dock; `docs/design-vcs.md`).
  1. A **diff view**, in both modes: inline (removed lines shown dim in the buffer view, for review while typing) and side by side (in a split, which the splits model makes natural). The core is done (2026-11-24): `Runtime.diffView(arena)` answers the unified hunks with context and git's headers, capped at 5000 lines, and `Runtime.diffVersion()` tells a host when to ask again (`src/editor/diff_view.zig`, `runtime_diff_test.zig`). **The unified pane is done in both hosts (2026-11-24):** `Alt+K h d` / `Alt+2` shows it in the right dock (`keymap/diff_pane.zig` is the shared model: rows, cursor, Enter goes to the line, `n`/`p` hunks, `r` reverts the hunk). Left: the inline mode (removed lines shown dim in the buffer view) and the side-by-side mode.
  2. A **changed-files list** picker (like `git status`) that opens the file or its diff: done in both hosts (2026-11-24): the core's list is `Runtime.changedFiles` (`git status --porcelain=v1 -z -uall` polled) and `Alt+K h f` opens the picker, where Enter opens the file (`deecfc5`).
  3. **Stage and unstage a hunk, and commit with a message prompt.** Decision pending: the design doc keeps the editor from writing to the index. If it does, always as an explicit action, never implicit.
  4. **Blame** for the caret's line in the status bar: done (2026-11-24). `git blame --porcelain -L n,n` of the file on disk is asked once the caret has stayed on a line (`blame_quiet_ms`, 300) and the buffer has no unsaved edits; a changed line of a dirty buffer says `Not committed yet`, the others say nothing until a save (`vcs/git.zig` `blameLine`, `editor/blame.zig`, `runtime_vcs.zig` `serviceBlame`, `Snapshot.blame`, the global bar).
  5. The chord and palette wiring for **Revert change**: done (`Alt+K h r`, 2026-11-24; the core's `vcs.revert_hunk` is one undo step, no process). Left: discard file changes, then file history.
- **Editing and navigation** (named in the guide's "Not yet"; most are done now).
  1. Bracket matching and jump to the matching bracket: done (`move.pair` and `select.pair`, `Alt+K c b` and `Alt+K c s`; the pair next to the caret is marked too).
  2. Go to symbol, in the file and in the workspace: done (`Alt+K l o` for the document's outline, `Alt+K l w` for the workspace's symbols).
  3. A problems list: the list of diagnostics over the open files is it (`Alt+K l e`, `runtime_diagnostics.zig`), errors first and typing a file name narrows it. It covers what the servers report, which is the open files only; a list over files that are not open would need the newer `workspace/diagnostic` request, not asked yet.
  4. Soft wrap (decided in the design, not built), folds and indent guides.
  5. A file tree or sidebar, and tabs or a buffer list (the pickers cover opening files, so this weighs less).

**Good to have**

- **An integrated terminal pane**, wanted (the desktop editor first). The lower layer is in place (2026-11-26, `src/term`): a program on a
  pseudo-terminal (`forkpty` on POSIX, a ConPTY on Windows) and a terminal emulator over Ghostty's `libghostty-vt` (a source dependency), with
  tests that run a real shell. **The window's first version is in** (2026-11-26, `docs/design-terminal.md`: `Alt+K w t` opens a shell below the
  focused pane, `Alt+K w i` locks it, `Ctrl+Shift+Delete` unlocks, keys, pastes and the wheel reach the program, and the pane closes with the
  shell or with `view.close`, and the mouse selects by cell, word or line and copies with `Ctrl+Shift+C`); the terminal editor stays without it
  by an explicit exception to rule 6. Left: mouse reporting to programs, keeping terminals in the session, and asking before a quit ends a
  running program. The lighter form, a command whose output is shown and whose errors jump to (a problem matcher), remains an alternative.
- Reloading `settings.zon` without a restart; `theme = "system"`; theme overrides of the other tokens.
- Rename symbol and code actions: done (`Alt+K l n` and `Alt+K l x`; quick fixes come through the same list when the server offers them).
- Restoring a session: the core keeps the open files, their carets and which one was current in `.lcod/session.zon` (`runtime_session.zig`, done 2026-11-24; `docs/design-session.md`), and both hosts call it at start and quit when no file is named (2026-11-24). Left: the layout (splits, panes, docks).
- Search and replace across files: done (`Alt+K s e` over `Runtime.replaceInProject`, one undo step per file, buffers left unsaved).
- Merge-conflict helpers: accept ours, theirs or both from the marker lines.
- Per-language settings (tab width, formatter).
- Files that are not valid UTF-8: done (they open and are saved byte for byte, 2026-11-20). Left: images.
- **User markers** (asked for 2026-11-23). Not a common feature in other editors, and very useful: the user puts a mark in the code (a place, with an optional short note), lists the marks (a picker over the project, in the dock too), goes to one, renames or removes it, and steps to the next or previous mark. A mark follows its line when the text above it changes (like a breakpoint does), is kept with the project (not in the file), and shows in the gutter like a breakpoint with its own glyph and colour. One `Command` family in the core and the catalog, the list as a picker both hosts share, so both interfaces get it together (rule 6). **The core is done** (`runtime_marks.zig`, `docs/design-markers.md`: line marks that move with the text, notes, `.lcod/marks.zon`, the list, and every command); the hosts followed (leader chords, the picker over `Runtime.markList`, the gutter glyph). **Done 2026-11-24 in the core and both interfaces** (`runtime_marks.zig`, `docs/design-markers.md`; `Alt+K m t/n/p/l/e/c`; the list is a picker; marks are a `▪` / a flag in the gutter's first column). Still open: editing the note with the old text prefilled, a cap on a note's length, and showing marks in a dock.

**Housekeeping before calling it a daily driver:** the window's idle wakeups and memory growth (see "To watch: memory and idle CPU"), the desktop crash seen once, and the rest of the text storage work (below: the structure has landed, the large-file and undo limits are left).

**Suggested order:** (0) the docks (section above), which the debug pane and a later file tree sit in: **done**; (1) the debug pane, core data first, then its sections as dock content: **done** (the thread list's rows and the inline values are left); (2) the diff view with the changed-files list: **done** (the inline and side-by-side modes are left); (3) bracket matching, go to symbol and the problems list: **done** (jump to and select the matching bracket, document and workspace symbols, and the diagnostics list over the open files); (4) the window's idle CPU and memory, alongside: the wake-ups are done, the memory is still to measure. **Next:** the thread rows, the session layout; stage and commit wait for a decision; soft wrap, folds, the file tree and tabs need a design first; the terminal pane has its design (`docs/design-terminal.md`) and the window's first version is in.

### To watch: a desktop crash, and bars under lists

- A **crash of the desktop editor** was seen once (2026-11-22, build `ed62040`) and not reproduced: Debug on X11 with every new prompt, list, pane operation, mouse path and window resize showed nothing. Untried: the native Wayland backend, a Release build, a language server or debugger running. USER_GUIDE section 15 says what to report. Until it is found, the first thing to ask on a report is the terminal output of `lcod-desktop` run from a shell.
- A list now covers the lowest pane's bar (both editors; the pty and headless tests encode it); the global bar stays visible under it. If hiding the pane's name and place under a list turns out to be a loss, the alternative is to end the list above the pane's bar again and put the global bar's room above it.
- The modified mark (`*`) follows the undo history (a serial per undo step), so undoing back to the saved text clears it.

### Before 0.1.0: the real text storage

**Status (2026-11-24): the structure has landed.** `Buffer` is `BufferOf(ChunkTreeText)` (`src/editor/text_chunktree.zig`): a B+tree rope of 256..1024-byte leaves with byte, newline and codepoint summaries, so line queries are logarithmic, and `reserve` fills a node freelist so edits cannot fail. It passes `conformance.zig` and the fuzz tests next to `Text`, which stays as the reference storage (the gap buffer, `GapText`, was retired the same day: it disagreed with `Text` on columns of invalid UTF-8 and had catastrophic line queries). Still open from the list below: a 1 GiB file, a 10 MB single line, bounded undo memory and non-ASCII case mapping (saves are already atomic and the disk is watched, not only polled). **Decided 2026-11-24: the numbers in `scripts/bench.py` are acceptable for the 0.x line, and the buffer is revisited after 0.1.0** (the 1 GiB file, the 10 MB line, bounded undo memory and the per-keystroke cost of the colour on files over about 200 KB). The rest of this section is the original requirement.

The buffer's storage was a placeholder: `Text` is a flat array and `GapText` was a gap buffer, both behind the same contract (`text.zig`, held by
`conformance.zig`), chosen so the rest of the editor could be built and tested first. Inside the buffer there are whole-text scans (line queries that
count, search and the snapshot's rows that walk text), ASCII-only case mapping, in-place saves and polling for changes. None of that is meant to ship.
**Version 0.1.0 does not go out until a proper storage has landed.** What "proper" means:

- **A structure built for large files and many edits:** a piece table, a rope or a chunked tree with a line index, picked by measuring against fcod's numbers
  (`docs/design-large-files.md` and `docs/performance.md` there), not by taste. A file of 1 GiB opens without reading it all into one block, and an edit
  anywhere costs time that does not grow with the file.
- **Line queries that do not scan:** `lineCount`, `lineStart`, `lineOf`, column and display-cell queries answer from the index, and stay right after any edit.
- **No whole-text work on a keystroke:** search, the snapshot's rows, bracket matching, the change marks and the syntax's input read the part they need,
  through `chunks`, never a copy of the document.
- **Undo history that is bounded in memory** by what a long session needs, and does not copy the text.
- **Case mapping, word boundaries and width by Unicode** (not ASCII-only), with text that is not valid UTF-8 still kept byte for byte.
- **Saves that cannot lose a file:** a write to a temporary file and a rename that keeps the permissions, and a file that changed on disk noticed
  (watching, not only polling) where the platform allows it.
- **The seam stays.** The storage is swapped under `Text`; hosts and `src/keymap` never see it (`tests/seam_check.zig`). Views (`docs/design-views.md`)
  keep their carets as byte offsets mapped through edits, so they do not depend on which storage is behind.
- **How it is proved:** the new storage passes `conformance.zig` and the fuzz tests against the trivial model, a 1 GiB file and a
  10 MB single line open without a panic, a benchmark in `scripts/` records the numbers, and the flat `Text` stays as the model the tests compare with.

The splits work does not wait for this, and does not need to: it only relies on the contract. Open decision 5 below is the choice of structure.

## Rules

Carried over from fcod, because they held up; changed where lcod differs.

1. **One way to do each thing.** All text changes are one `replace`; all editor behavior is a `Command`. A feature that needs a second path is a design error.
2. **The core knows no interface** (the list above). If a core API needs the word "pane", "popup" or "color", it is in the wrong place.
3. **A seam, helper or abstraction exists only when a second user exists.** There are two interfaces, so the core API is justified now. Shared code between the interfaces (fuzzy matching, say) is extracted when the second interface needs it, not before.
4. **The core owns no execution model.** No threads, no async, no sleeping, no clock reads of its own: the host provides I/O and time through an explicit interface (Decision 2).
5. **Bounded, by named constants** with the reason beside them: file size, history, syntax size, message size.
6. **Any bytes in, no panic out.** Text is bytes. Nothing assumes valid UTF-8, a short line or a small file.
7. **A test seen to fail comes with each behavior.** Never weaken a test to pass it. The core is tested alone; each interface is tested through its own driver (the pty for the TUI, headless gris with injected events for the GUI).
8. **Docs are part of the change.**
9. **Parity gate.** A core capability is *done* when both interfaces can drive it. The terminal gets it first; the desktop gets it at the milestone gate, not per commit.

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

## Milestones

Each has a **done when** gate: we stop and use it before starting the next. Sizes are relative (S: a couple of days, M:
about a week, L: more), not estimates; fcod's hours were AI-assisted and do not transfer.

| # | Milestone | Done when | Size |
|---|---|---|---|
| 0 | **Skeletons**: core API, two interface skeletons, gris extracted, pty tests | `zig build test` green; both run | done |
| 1 | **Text foundation** (core). One mutation (`replace`) and cheap line queries (`lineCount`, `lineStart`, `lineOf`) behind a narrow API, so the storage can change. A flat buffer plus a line index first; measure before moving to a piece table. Change records out of every edit (history, tree-sitter and LSP all consume them). | Random edits checked against a trivial model; 100k lines and a 10 MB single line open without a panic; line queries stop scanning the whole text. | M |
| 2 | **Selections, commands, history** (core; API shaped, see Where we are). **Multiple selections are first-class**: N selections (anchor, head), kept sorted and merged, every command written once as "for each selection"; a selection mode (motions extend); undo and redo with grouping (N carets is one step); recording and replaying commands (commands are data). The text tools above are added here and afterwards, one `Command` each. | One keypress with N carets is one undo step; every command has a unit test; a recorded sequence replays to the same text. | L |
| 3 | **Separation pass** (done). The named-key enum became a `Command` and `Buffer.run`; the `quit` flag is gone; each interface owns its keymap. The viewport is the editor's view layer (`editor.Viewport`, owned by `Buffer`): the interface tells it the number of rows, and commands, pages and the wheel are the editor's. A latent bug went with it: the old view re-centered on the cursor every frame, so a wheel scroll away from the cursor snapped straight back. | The core builds and tests without importing anything about a window or a terminal; both skeletons run; the pty tests cover the wheel and page movement. | done |
| 4 | **Documents and files** (core API, host UX; the buffer registry, its commands and both hosts' pickers exist, the runtime tier does open, save, reload and watching; both editors use it). **The core manages several documents** (multibuffer): a registry with stable ids, and commands and catalog actions to open, close, switch, go to the next or previous one, and to list them, so a host can bind them to chords like any other action. Open, save, reload and watching go through the core's runtime tier, not the hosts (done: atomic save, files whose bytes are not valid UTF-8 open and are kept exactly, binary files (a NUL in the first 8192 bytes) are refused, a directory watcher says when the disk changed); dirty state; changed-on-disk events and conflicts. **The hosts own everything about choosing and showing them**: the buffer picker (it asks the core for the list and runs the switch action), tabs, splits, the dialogs and the unsaved-work guard. A view is a window onto one document with its own carets and scroll; two views of one document share the text. | The owner edits real files in the terminal, switching between several through a picker that is the host's; the core knows nothing about the picker. | M |
| 5 | **Search and replace** (core API; in-buffer search and replace are done in both interfaces, see "The seams": a literal or regular-expression query with smart case and whole words, highlighted as decorations, replace one and replace all in one undo step, with `$1`..`$9` from a pattern; search across files is done, and so is project-wide replace in both interfaces (`Alt+K s e` over `Runtime.replaceInProject`, one undo step per file); still to do: measuring replace-all at 10k matches). Search over a buffer, matches as ranges, replace one and all (one undo step). The find bar, match highlighting, go-to-line and the pickers are each interface's own; fuzzy matching is a shared helper once the second interface needs it. | Replace-all of 10k matches is one undo step and fast. | M |
| 6 | **Tree-sitter** (core; highlighting is done in both interfaces for the thirty-six languages of the table, see "The seams"; still to do: the rest of Tier 2 (CMake, diff), the rest of Tier 3, folds, indent hints, text objects). **Decision 3.** Spans as classes, folds, indent hints, text objects; incremental re-parse driven by M1's change records; a size cap checked before parsing. The themes are the interfaces'. | A real source file is highlighted in both interfaces; editing stays responsive. | L |
| 7 | **Terminal interface to daily-driver** (TUI). Menus, pickers, file tree, tabs and splits, prompts; real-terminal hardening: keyboard protocols with fallbacks, bracketed paste, true color, mouse, OSC 52 clipboard, Unicode width, tmux and ssh. | The owner uses the terminal editor for a week of real edits and what broke is fixed or written down. | L |
| 8 | **LSP** (core; done so far: a server per language with document sync, diagnostics, completion, hover, go-to-definition, find references, formatting and rename, all shown in both interfaces including the rename prompt and chord (`Alt+K l n`), and code actions, listed in both interfaces (`Alt+K l x`) with Enter applying one; still to do: `codeAction/resolve`). **Decision 2.** The client: document sync, diagnostics, hover, completion, definition, references, rename, code actions, formatting, as data and events. Each interface shows them. | zls works for editing Zig in the terminal. | L |
| 9 | **Desktop interface to parity** (GUI, plus the gris track below). The same UX built on the desktop: pickers, file tree, menus, splits, custom window decorations. | The same scenario suite passes against both interfaces. | L |
| 10 | **DAP** (core). Breakpoints, stepping, stack, variables, as data and events; the panels are each interface's. | Debug a Zig program in the terminal. | L |
| 11 | **Extensions.** Whether the "services as extensions" idea survives, and what is left for it once LSP and DAP are in the core and the file tree, menus and pickers are interface code. **Decision 4.** | Decided and written down. | S |
| 12 | **Release.** Builds and installers for Linux and Windows (macOS needs a backend and hardware or a CI runner), settings, docs, CI. | Someone else can download it and edit with it. | M |

The core milestones (1, 2, 3, 4, 5, 6, 8, 10) are frontend-neutral and mostly happen first for the terminal. Milestone 9 is
not "later": the desktop gets a parity check at the end of each earlier milestone, and M9 is where the larger work lands.

## Testing

- **Core:** unit tests, property tests against a model for text and selections, no window and no terminal.
- **Syntax:** `src/syntax/fuzz_test.zig` checks, per language, that a tree moved through 30-50 random edits (tokens and raw bytes) colours exactly as a fresh parse, and throws the rule's hostile inputs at every grammar (random bytes, NULs, a 1 MiB line, deep nesting, unterminated strings and comments, lone CR/LF, the empty text). Every failure prints its seed; `replay_seed` replays it. It found two incremental/fresh divergences (SQL and TypeScript) that are in tree-sitter's error recovery with invalid bytes, not in `syntax.zig`; they are pinned by named tests and recorded in `REPORT.md`.
- **Terminal interface:** the pty harness (`tests/tui_pty.zig`): keys and mouse in, screen out.
- **Desktop interface:** headless gris windows with injected events and pixel readback.
- **One scenario, two drivers.** Write each user scenario once as data (keys in, expected rows and status out) and run it against both interfaces. That is what the parity gate measures.

## The gris track

Documented in gris's `docs/gris-rework.md`; the items that block the desktop interface, in the order it will need them:

1. Fonts out of the atlas (a CPU-side `Font`), and scale changes: `measure` and sharp text on any screen.
2. Pointer capture (selection drags), IME preedit range, clipboard and primary selection: text input is the point of an editor.
3. Custom window decorations: regions with hit kinds, minimize, maximize, restore, the title bar's state and drawing, rounded corners. The geometry is already in `gris.chrome`.
4. A GPU device split from per-window targets, if the editor wants several windows.
5. Error paths: a lost GPU context, a failed swap.

## Open decisions

1. **Layout (decided 2026-11-15).** The view layer lives in the editor core, in the pure tier: which lines are shown, revealing the cursor, wheel and page movement, and later soft wrap, display columns (wide and combining characters, tabs) and folding display, all measured in rows and columns of text. The interfaces own pixels, fonts, the conversion from a mouse position to a row and column, and painting. That removes the duplicated layout math (done: carets, goals and clicks are in display cells, see "The seams"; `Buffer.column` and the status line's `Col` still count codepoints). Still open: the desktop interface must then be a monospace cell grid, so no proportional text in the editor view. Blocks M7 no longer.
2. **How the core runs I/O (decided 2026-11-15: a runtime tier in the core).** The core is two tiers (see "Two tiers inside the core"): a pure one with no I/O, and `Runtime`, which takes `std.Io` from its host and does the files, the root and the watching, still owning no loop (the host ticks `poll`). Hosts do no file I/O, so the core can later be a separate process with nothing changing in them. This replaces the earlier lean to a sans-IO core with a runner in each host. Settled with the first language server (2026-11-16): the language servers' processes and pipes are the runtime's too, and they are **polled on the host's tick with no threads** (as `fcod` did): a zero-timeout `poll` on the pipes in `Runtime.poll`, writes cut to what a pipe takes, so nothing blocks. A reply waits for the next tick (250 ms in both hosts) rather than waking the host; that is the one thing a thread or a watched descriptor would buy, and it can be added without touching a host's code. The debug adapter (M10) goes the same way.
3. **Syntax (decided 2026-11-16: tree-sitter, ported from `zcod`).** The runtime (vendored, `vendor/tree-sitter`) and a grammar per language, in a module of their own (`src/syntax/`, with the C in it, imported only by the editor's runtime). The parse is sliced by a step budget so no clock is read, the old tree moved through the edits keeps the colours right until the new one is done, and the editor's change log (`Buffer.changesSince`) is what tells it what changed. The queries' own capture names fold into the ten classes the hosts' themes know. This build has the thirty-six languages of the table in `highlight.zig`: Zig, C, JSON, the twelve Tier 1 ones, the eleven Tier 2 ones and the ten Tier 3 ones; zcod has eighteen, and each more is a grammar dependency in `build.zig.zon`, a line in `build.zig` and one in `src/syntax/`. The rest of Tier 2 and Tier 3 are next (plan: "Next: more languages"). SQL's grammar comes from the `gh-pages` branch of its repository (`DerekStride/tree-sitter-sql`, commit `2d088525`) because the tagged releases do not ship the generated parser; that `parser.c` is 47 MB of C, about 14 MB in the binary. Done for M6: highlighting. Not yet: folds, indent hints and text objects, which are more queries over the same tree.
4. **Extensions.** With LSP and DAP in the core and the UI pieces in the interfaces, do out-of-process services still have a role (git, project search, AI chat, custom tools), who hosts them, and how does each interface show their output? Blocks M11. The agents part of the answer — the editor hosting agents over ACP, and `--listen` for tools reading the editor — is written in [design-agents.md](design-agents.md) as decisions, ahead of any code.
5. **Text storage.** A flat buffer plus a line index first, with a piece table behind the same API if measurements ask for it, or start from the piece table, given fcod's 1 GiB numbers. Blocks M1. **Must be decided and done before 0.1.0** (see "Before 0.1.0: the real text storage"): done, the `Buffer` is a `ChunkTreeText` (2026-11-24), with the flat `Text` kept as the reference; the large-file and undo limits are left.
6. **Keymap and the leader (decided 2026-11-15: the hosts own them).** Key chords, the leader, the chord state machine and the which-key menu belong to each host (the desktop and the terminal interfaces), not to the core. The core exposes commands as data and a catalog of them (id, label, description, whether it takes a parameter) plus queries for which actions are available at the caret (text tools now, LSP code actions later); the host decides which chord runs which command. A chord can equally run a shell action the core knows nothing about (show the file tree, open a picker), so a host's actions are the core's commands plus its own. Resolving chords in the host also means no round trip when the core is a separate process. Done: the default chord tree and its state machine are a small module both hosts import (`src/keymap/`, extracted under rule 3 when the second host needed it; it is not the core), so the hosts' defaults cannot drift. Open: which leader and which fallback in the end (Alt+K with Ctrl+K for now); a plain-text settings file or `.zon` for user bindings. Vim modes stay out of scope; the selection mode is the only mode.
7. **`zcod` and `fcod` (decided 2026-11-16: ported, not depended on).** `zcod`'s remote repository is empty and a sibling path breaks anyone without that checkout, so the parts that were wanted are copied in with attribution: tree-sitter's predicate matcher, the highlight vocabulary and the parser wrapper from `zcod`, and the Content-Length framing, the process transport and the LSP wire helpers from `fcod`. They are adapted to this core's seams (text read in chunks, edits and spans as byte ranges, no editor types in the modules). Nothing else of either is a dependency.
8. **What comes next (all three built: the render snapshot, the command catalog in the core, and the host-side chord engine with a which-key menu in both hosts).** The selection model came first: the snapshot exposes selections and carets, and the chords, wherever they are resolved, trigger commands that act on them.

## What is deliberately not here

Plugins and scripting, vim modes, remote editing, a minimap, snippets, project-wide indexing.
Each is a "later, if ever" that must justify itself against rule 1.
