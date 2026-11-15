# Fugon roadmap

**Goal:** a proper code editor, usable every day for real work, in a terminal and in a desktop window, from one editor
core. The terminal comes first because it gets usable earlier and iterates faster; the desktop follows at each milestone
gate.

This is a draft for discussion. Everything marked **Decision** needs an answer before the milestone it blocks.

## Separation of concerns

Two sides, and a rule for what is on which.

**The editor core** manages documents and everything about editing them: buffers and their editing interface,
tree-sitter, the language server client (LSP), the debug adapter client (DAP), and the like. It exposes an API and
nothing else. It knows no user interface: no menus, popups, panes, pickers, file trees, themes, keys, fonts, cells or
pixels.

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
| LSP | the client: document sync, diagnostics, hover, completion, definition, references, rename, code actions, formatting, as data | underlines, the diagnostics list, the completion popup, the hover box, the rename prompt |
| DAP | the client: breakpoints, stepping, stack, variables, events, as data | the debug panels and gutter marks |
| Find and replace in a buffer | search over text, matches as ranges, replacement as edits | the find bar, match highlighting |
| Dirty state, load and save, changed-on-disk | the document's state and the operations | the dialogs, the unsaved-work prompt |
| Viewport, scrolling, soft wrap, display columns, folding *display* | no | yes (see Decision 1) |
| File tree, pickers, fuzzy finders, command palette, menus, prompts | no | yes |
| Splits, tabs, panes, layout and session restore | no | yes |
| Keymaps and key chords | no | yes (each interface maps its own keys to commands) |
| Themes, fonts, colors, cells, pixels | no | yes |
| Clipboard (the system one) | exposes the selected text and takes text to insert | talks to the system clipboard |
| Settings | the editing and language settings it is given (tab width, servers, formatters) | everything else |

### Boundary cases (need a ruling)

- **Project search and git.** Walking the files and running `git` are not editing, and not interface either. Likely an
  extension or a helper both interfaces use. Today they are unplaced.
- **Fuzzy matching and display-width layout.** Both interfaces need the same pure code. Rule 3 says it becomes a shared
  helper library the day the second interface needs it, not before; neither belongs in the core.
- **Vertical movement under soft wrap.** "Up" moves by visual line, which only the interface knows. The interface works
  it out and calls the core to set the selection; the core's own up and down are by logical line.
- **Running things.** LSP and DAP need processes and pipes, files need reads and writes. The core must not own an
  execution model (Decision 2).

## Where we are: the proposals stage

| Piece | State |
|---|---|
| `src/editor/` (module `editor`) | A skeleton behind the right API: a `Command` and `Editor.run`, public fields and `Buffer` queries to read. Still a flat byte buffer that scans for lines, one cursor, no selection, no undo, no files. It no longer holds anything about how the text is seen (the separation pass, M3). 6 unit tests. |
| `src/viewport.zig` | Which lines a view shows (top, visible rows, reveal the cursor, wheel scrolling, page size), for logical lines. Shared by both interfaces, neither core nor interface (rule 3: the second user appeared). 4 unit tests. |
| `src/tui_proposal.zig` | The core on libvaxis: gutter, text, status bar, keys, mouse, resize. Tested through a pseudo-terminal (`tests/tui_pty.zig`, 6 scenarios). |
| `src/proposal.zig` | The same core on gris (GUI), with its own layout and painting. |
| gris | Own repository (`fugon-gris`), pinned in `build.zig.zon`. Rework list in its `docs/gris-rework.md`. |

Prior art, by you, to consult and not to copy blindly (the rewrite is by hand):

| Repository | What it is | Use it for |
|---|---|---|
| `fcod` | A full GUI editor, about 51k lines (0.1.0 preview): multi-caret, tree-sitter (19 grammars), language servers, find/replace, project search, pickers, split panes, terminal panes, file tree, settings, packaging. 239 commits. | The scope of "proper"; `docs/ROADMAP.md`, `docs/design-large-files.md`, `docs/performance.md`. |
| `zcod` | fcod's editing half with no window: text, history, find, wrap, brackets, fuzzy, editor, syntax (tree-sitter), `session.zig`, workspace, picker, a service adapter. About 11.5k lines, 27 commits. | Closest to the core described here. Its `Session` also does layout and a picture, which this separation puts on the interface side. |

## Rules

Carried over from fcod, because they held up; changed where fugon differs.

1. **One way to do each thing.** All text changes are one `replace`; all editor behavior is a `Command`. A feature that needs a second path is a design error.
2. **The core knows no interface** (the list above). If a core API needs the word "pane", "popup" or "color", it is in the wrong place.
3. **A seam, helper or abstraction exists only when a second user exists.** There are two interfaces, so the core API is justified now. Shared code between the interfaces (layout, fuzzy) is extracted when the second interface needs it, not before.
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
| 0 | **Proposals** (this stage): core skeleton, two interface skeletons, gris extracted, pty tests | `zig build test` green; both run | done |
| 1 | **Text foundation** (core). One mutation (`replace`) and cheap line queries (`lineCount`, `lineStart`, `lineOf`) behind a narrow API, so the storage can change. A flat buffer plus a line index first; measure before moving to a piece table. Change records out of every edit (history, tree-sitter and LSP all consume them). | Random edits checked against a trivial model; 100k lines and a 10 MB single line open without a panic; line queries stop scanning the whole text. | M |
| 2 | **Selections, commands, history** (core). N selections as a first-class constraint (anchor, head), kept sorted and merged; every command written once as "for each selection"; a `Command` type; undo and redo with grouping (N carets is one step). | One keypress with N carets is one undo step; every command has a unit test. | L |
| 3 | **Separation pass** (done). The viewport left the core for a shared `viewport.zig`; the named-key enum became a `Command` and `Editor.run`; the `quit` flag is gone; each interface owns its keymap and passes page size as a line count. A latent bug went with it: the old view re-centered on the cursor every frame, so a wheel scroll away from the cursor snapped straight back. | The core builds and tests without importing anything about a window or a terminal; both skeletons run; the pty tests cover the wheel and page movement. | done |
| 4 | **Documents and files** (core API, interface UX). A document registry, open and save through the host (atomic, keeps CRLF, keeps invalid bytes), dirty state, changed-on-disk events. The interfaces own the dialogs and the unsaved-work guard. | The owner edits a real file in the terminal, end to end. | M |
| 5 | **Search and replace** (core API). Search over a buffer, matches as ranges, replace one and all (one undo step). The find bar, match highlighting, go-to-line and the pickers are each interface's own; fuzzy matching is a shared helper once the second interface needs it. | Replace-all of 10k matches is one undo step and fast. | M |
| 6 | **Tree-sitter** (core). **Decision 3.** Spans as classes, folds, indent hints, text objects; incremental re-parse driven by M1's change records; a size cap checked before parsing. The themes are the interfaces'. | A real source file is highlighted in both interfaces; editing stays responsive. | L |
| 7 | **Terminal interface to daily-driver** (TUI). Menus, pickers, file tree, tabs and splits, prompts, a layout helper if both interfaces want one (**Decision 1**); real-terminal hardening: keyboard protocols with fallbacks, bracketed paste, true color, mouse, OSC 52 clipboard, Unicode width, tmux and ssh. | The owner uses the terminal editor for a week of real edits and what broke is fixed or written down. | L |
| 8 | **LSP** (core). **Decision 2.** The client: document sync, diagnostics, hover, completion, definition, references, rename, code actions, formatting, as data and events. Each interface shows them. | zls works for editing Zig in the terminal. | L |
| 9 | **Desktop interface to parity** (GUI, plus the gris track below). The same UX built on the desktop: pickers, file tree, menus, splits, custom window decorations. | The same scenario suite passes against both interfaces. | L |
| 10 | **DAP** (core). Breakpoints, stepping, stack, variables, as data and events; the panels are each interface's. | Debug a Zig program in the terminal. | L |
| 11 | **Extensions.** Whether the "services as extensions" idea survives, and what is left for it once LSP and DAP are in the core and the file tree, menus and pickers are interface code. **Decision 4.** | Decided and written down. | S |
| 12 | **Release.** Builds and installers for Linux and Windows (macOS needs a backend and hardware or a CI runner), settings, docs, CI. | Someone else can download it and edit with it. | M |

The core milestones (1, 2, 3, 4, 5, 6, 8, 10) are frontend-neutral and mostly happen first for the terminal. Milestone 9 is
not "later": the desktop gets a parity check at the end of each earlier milestone, and M9 is where the larger work lands.

## Testing

- **Core:** unit tests, property tests against a model for text and selections, no window and no terminal.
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

1. **Layout between the two interfaces.** Wrapping, display columns (wide and combining characters, tabs) and viewport math are interface concerns, and today's `Editor.column` bug (codepoints instead of cells) shows they are easy to get wrong twice. Options: each interface does its own; or a small shared pure helper (neither core nor interface) extracted when the second one needs it. I lean to the shared helper. Blocks M7.
2. **How the core runs I/O.** LSP and DAP need processes and pipes, documents need files. Options: (a) the core is sans-IO: it hands out bytes to send and takes bytes in, and each interface (or a small shared runner) does the spawning and pipes; (b) the core takes `std.Io` from its host and does the I/O itself, still owning no loop; (c) a separate host-runtime library both interfaces use. Blocks M4 and M8. I lean to (a) with a shared runner, since the earlier `fcod` and `zcod` already worked that way.
3. **Syntax.** Tree-sitter again? `zcod` already ports the runtime and 18 grammars for Zig 0.17, with parsing sliced by a step budget so the core needs no clock (its README still says syntax is not ported; the code and commits say it is). Blocks M6.
4. **Extensions.** With LSP and DAP in the core and the UI pieces in the interfaces, do out-of-process services still have a role (git, project search, AI chat, custom tools), who hosts them, and how does each interface show their output? Blocks M11.
5. **Text storage.** A flat buffer plus a line index first, with a piece table behind the same API if measurements ask for it, or start from the piece table, given fcod's 1 GiB numbers. Blocks M1.
6. **Keymap and configuration.** Each interface owns its keymap (the terminal cannot send many Ctrl+Shift and Alt chords); is there one default keymap table the two share? A plain-text settings file or `.zon`? Vim modes are out of scope unless you say otherwise.
7. **`zcod` and `fcod`.** Reference only, or does any part of `zcod` become a dependency (as gris did)? `zcod`'s remote repository is empty today: its 27 local commits are not pushed anywhere.

## What is deliberately not here

Plugins and scripting, vim modes, remote editing, a minimap, snippets, an integrated terminal pane, project-wide indexing.
Each is a "later, if ever" that must justify itself against rule 1.
