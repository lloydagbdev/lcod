# Lcod roadmap

**Goal:** a proper code editor, usable every day for real work, in a terminal and in a desktop window, from one editor core. The terminal comes
first because it gets usable earlier and iterates faster; the desktop follows at each milestone gate.

This file says **what is next and in what order**. What is built, and how it got there, is in [STATUS.md](STATUS.md) (dated, long); how the parts fit
(the core and the interfaces, the seams, the API, testing) is in [ARCHITECTURE.md](ARCHITECTURE.md). Reorganized 2026-12-04: nothing was dropped, the
long status paragraphs and the architecture moved out unchanged. Everything marked **Decision** needs an answer before the milestone it blocks.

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

## Status at a glance (2026-12-04)

| Area | State |
|---|---|
| Core: buffer, N carets, history, tools, search, workspace and views, runtime | done; text storage is a rope (`ChunkTreeText`); large-file limits left (Storage track) |
| Syntax (tree-sitter, 36 languages) | done; CMake, diff and a few Tier 3 left; folds and text objects ahead |
| Language servers | done: diagnostics, completion, hover, definition, references, format, rename, code actions; `codeAction/resolve` left |
| Debugger | done: launch files, breakpoints with conditions and logpoints, the pane (stack, variables, watch, console, output); threads' rows, inline values and adapters beyond `lldb-dap` left |
| Version control | done: marks, branch, revert, changed files, the unified diff pane; stage and commit **undecided**; inline and side-by-side diff left |
| Terminal editor | daily-usable; panes, docks with tabs (files tree, agent, diff, debug), pickers, palette |
| Desktop editor | parity with the terminal (the files tree and the dock tabs are untried on a real display); integrated terminal pane (first version) |
| Agents | the ACP client, the runtime's thread and the terminal pane are in (read-only); see the Agents track |
| Release | not started (0.0.1ab is the current line) |

## Tracks

Each track has **Now** (in progress or next to start), **Next** (decided, in order) and **Later** (wanted, no design or no turn yet). A track's history is in
[STATUS.md](STATUS.md).

### Agents (the editor hosts an agent over ACP; `docs/design-agents.md`)

Built: `src/acp` (the protocol as a state machine, a process on pipes, one JSON message per line), the fake agent and its tests; `src/editor/runtime_agent.zig`
(`LCOD_ACP` names the agent, started on the first message; `LCOD_ACP_MODEL` asks it for a model with `session/set_config_option` or `session/set_model`; text,
thoughts and tool calls stream into a read-only thread; permission requests and writes are refused; `fs/read_text_file` answers from the open buffer, inside
the root); the shared pane model (`keymap/agent_pane.zig`) and the terminal editor's right dock, first tab (`Alt+K i o`, `i c`, `i n`; Esc stops a turn).
The editor listens when an agent is set and hands it `lcod-mcp` in `session/new`: read tools (`get_workspace`, `list_buffers`, `read_buffer`, `get_selection`,
`get_diagnostics`, `get_marks`, `get_changes`, `get_events`), `propose_edit` / `list_proposals` / `withdraw_proposal` (the person reviews with `Alt+K i v`,
accepts with `i y`, rejects with `i x`), and `add_mark` / `remove_mark` (marks carry author, kind, status and time; `marks.zon` is version 2). The message
context is one line. Tried against the real `opencode acp` (model setting and a reply). The thread is panel data with a version counter, not a real buffer
(the editor has no read-only buffer yet): a departure from decision 5 of the design.

- **Now**
  1. Interactive permissions are in (`LCOD_ACP_PERMISSIONS=ask`, answered with `y`, `a`, `n`; tried with opencode set to ask). Left: show the diff of an edit
     with the question, make asking the default once it is comfortable, a way to see and change what "always" granted. opencode's defaults edit and run commands
     without asking lcod (its own `permission` setting decides): say so in the first-run help.
  2. Review of a proposal as a diff (today one line: who, why, the first edit), in the diff pane; proposals in the agent pane's thread.
- **Next**
  4. (done, untried on a real display) The pane in the desktop editor: paint, keys, questions, the listener and `lcod-mcp` when an agent is set, the bar's `AGENTS` and
     `proposals` words, the review keys. Left: a mouse (click in the prompt, wheel on the thread), the desktop's own `--listen`. The diff review of proposals is in (`Alt+K i v` shows it in the pane); permission questions show the change as a diff, or a command's text from `rawInput`.
  5. Marks of agents drawn apart (gutter glyph, picker grouped by author and status), status changes by the agent are in (`set_mark_status`, `marks_changed` in `get_events`); left: the person setting a status from the keys, a filtered list, and a mark with a suggestion. Was: status changes, mark events in
     `get_events`, a mark with a suggestion (`design-annotations.md`, steps 2 to 4).
  6. The terminal editor wakes on the agent's pipe (today it redraws on its 250 ms tick).
  7. A choice of model from the pane (the agent lists its options in `configOptions`).
- **Later**
  Markers as annotations (an agent's session marks, replies, suggestions); resume a thread (`session/load`) and keep threads in the session; attach the selection or
  the current file on request; a real thread buffer (needs a read-only buffer and writes into an unfocused one); a second agent or several threads;
  Rex status signals (OSC 7501 for a running turn or a debug stop, OSC 7577 resume; optional and detected, not a dependency).

### Daily use: what still gets in the way

Ranked by how often it would be felt. Details of what exists are in STATUS.md ("Toward daily use").

- **Editing and navigation:** soft wrap, folds and indent guides (the design has them in the view layer); text objects; direct key bindings such as `Ctrl+S`
  (leader chords are done); editor tabs (the pickers cover opening files, so this weighs less); the layout saved in the session (splits, docks).
- **Debugger:** the thread list's rows in the pane; variable values inline at the stopped line; adapters beyond `lldb-dap` (Go, Python, C#, JavaScript);
  the `launch.json` converter; a per-language debugger line in the health report.
- **Version control:** the decision on staging and committing (the design keeps the editor from writing to the index); inline and side-by-side diff;
  discard a file's changes; file history.
- **Language servers:** `codeAction/resolve` and actions that are only a command; a problems list over unopened files (`workspace/diagnostic`).
- **Languages:** CMake and diff (Tier 2), HCL/Terraform, LaTeX, Dart, GraphQL, WGSL, Razor (Tier 3), injections beyond Markdown and HTML, line-based files.
- **Smaller:** merge-conflict helpers; per-language settings; images; reloading `settings.zon` without a restart; `theme = "system"`; actions inside the
  lists beyond the first two steps; a TODO list and a jump history.
- **The integrated terminal pane** (desktop first version is in): button and motion mouse reporting to programs (wheel reporting is done), terminals kept in the session, asking before a quit ends a
  running program.

### Storage and the 0.1.0 gate

The rope has landed; **0.1.0 does not go out until these are settled** (the decision of 2026-11-24 accepts today's numbers for the 0.x line and revisits
the buffer after 0.1.0, so this is the list to review before the tag):
a 1 GiB file and a 10 MB single line (90 ms per key today); undo memory bounded; Unicode case mapping and widths (a placeholder table today); the cost of
the syntax colour per keystroke on files over 200 KB (about 0.3 ms per KB; 59 ms at 200 KB); memory per source byte (about 85 bytes). The measurements and
the plan are in STATUS.md ("Before 0.1.0: the real text storage", "To watch").

### Desktop parity and gris

- The agent pane is in (Agents track, Next 4): the mouse in it is left.
- The gris track below; the window's memory growth and the desktop crash seen once (2026-11-22, not reproduced; ask first for the terminal output of
  `lcod-desktop` run from a shell); themes: the overrides of the other tokens, `theme = "system"`, a font family for the chrome, the swatches list;
  unify `theme.dark` with `derive(dark_theme)`.
- Platforms: macOS needs a gris backend and hardware or a CI runner; Windows builds exist.

### Release (milestone 12)

Builds and installers for Linux and Windows, settings, docs, CI: someone else can download it and edit with it. Not started.

## The gris track

The [architecture evaluation and proposed realignment](REWRITE_EVALUATION.md) covers optional host modules,
embed-based frontends, and the possible `x-gris` migration.
Documented in gris's `docs/gris-rework.md`; the items that block the desktop interface, in the order it will need them:

1. Fonts out of the atlas (a CPU-side `Font`), and scale changes: `measure` and sharp text on any screen.
2. Pointer capture (selection drags), IME preedit range, clipboard and primary selection: text input is the point of an editor.
3. Custom window decorations: regions with hit kinds, minimize, maximize, restore, the title bar's state and drawing, rounded corners. The geometry is already in `gris.chrome`.
4. A GPU device split from per-window targets, if the editor wants several windows.
5. Error paths: a lost GPU context, a failed swap.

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
