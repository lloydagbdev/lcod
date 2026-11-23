# The debug pane: looking at a stop

**Status: the session half, the core half, the pane's model and the shared Ui side are built** (`src/dap/session.zig`, specified by `session_inspect_test.zig`;
`src/editor/runtime_dap.zig` and `src/editor/debug_panel.zig`, specified by `runtime_debug_panel_test.zig`; `src/keymap/debug_pane.zig`, specified by
`debug_pane_test.zig`; the host-side logic in `Ui.debugSync`/`debugView`/`debugKey`, specified by `ui_debug_pane_test.zig`). Drawing the pane in the two hosts is
next. This note fixes the rules the rest builds on.

## The core: rows and actions (done 2026-11-23)

The runtime keeps the stop's data as the plain rows a host paints (`src/editor/debug_panel.zig`: `DebugPanel`, with frames, threads, variables,
watches, console and output; no layout, colours or keys). `Runtime.fillDebugPanel` fills them from the session, copying every string into the
panel's arena; `Runtime.debugPanelVersion` moves whenever what that fill would give changes (a frame, a scope or a variable arrived, the user
toggled a row or added a watch, a stop began or ended), so a host refills only then.

`Command.debug_inspect` is the one action for the pane: `panel` says the pane is shown (every stop is inspected while it is true; a stop with
the pane off asks nothing beyond its top frame), `select_frame`, `select_thread`, `toggle_variable`, `watch_add`, `watch_remove` and `eval`. A
watch typed before there is a session is kept in the runtime and handed to the session when it starts, because a session does not exist before
a start.

**Expansion.** A scope the adapter did not call `expensive` starts shown, everything else (the expensive scopes and every variable) starts
hidden; `toggle_variable` flips the reference in a per-stop list, so it is `default XOR toggled`. Showing a row asks the session for its children
when they are not known; hiding it keeps them cached. The list is cleared at each new stop (an adapter's references mean nothing across stops),
not when the selected frame or thread changes. A row shows `loading` while its children were asked and have not arrived. The variable tree is
bounded by `max_variable_depth` (16): it is indented per level, so deeper is not readable, and a bound keeps a self-containing adapter answer
from recursing without end.

## What the session gives

After a `stopped` event the session learned only the top frame (`location`). It now also gives, when a host asks:

- `frames`: the stopped thread's stack, innermost first, up to `max_frames`; `frames_truncated` says the adapter has more.
- `threads`: the adapter's thread list.
- `selected_frame`, `location`: the frame the user looks at, and its place (the host shows it; `stops` counts each new place).
- `scopes` of the selected frame, and `variablesOf(reference)` for the scopes and for any variable whose `variablesReference` is not 0.
- `watches`: expressions that survive the program running on, with the value each was last worth (and `failed` when the adapter refused one).
- `console`: the lines typed for `evaluateRepl` and the adapter's answers, oldest first.
- The lazy parts of the protocol: `inspect` (once per stop), `selectFrame`, `selectThread`, `expand`, `addWatch`/`removeWatch`, `evaluateRepl`.
- `breakpointVerified(path, line)`, `unverifiedCount` and `unverifiedAt`: what the adapter said about each breakpoint that was sent (`setBreakpoints`
  answer, updated by a `breakpoint` event). The runtime uses it for the gutter's hollow mark (`Row.breakpoint_unverified`) and, when a program ends
  without stopping, the status line's list of breakpoints that had no code.

`selectThread` makes the stepping (`stepOver`, `stepIn`, `stepOut`, `resumeRun`) and the next `stackTrace` about that thread. `selectFrame`
moves `location` and re-asks the scopes, variables and watches for the new frame.

## Lazy

Nothing is sent until `inspect` is called: a host that never shows the pane pays only the one `stackTrace` (`levels: 1`) the `stopped` event
already needed. `inspect` asks `stackTrace` (`levels: max_frames`) and `threads`; the frames answer triggers `scopes`; the scopes answer
triggers `variables` for every scope that is not `expensive`. The expensive ones (Registers, Globals) and a variable's children are asked only
by `expand`. Watches are evaluated when the frames are known and again when the selected frame changes. `inspect` is a no-op for a stop it
already inspected.

## Staleness: generations

Every request remembers the stop generation (`Session.gen`) it was asked in. The generation moves on at a new stop (`stopped`), when the
program goes on (`continued`), when the client starts a step or a continue, on `terminate`/`terminated`, and when the selected frame or thread
changes. An answer whose generation is not the current one is dropped, never applied: a late `scopes` answer cannot fill the variables of the
next stop, and a watch value from before a step cannot be shown as the value now. Frames, threads, scopes, variable sets and watch values are
cleared when the generation moves; the watch expressions and the console are not.

## Limits, and why

| Limit | Value | Why |
|---|---|---|
| `max_frames` | 100 | a deep recursion shows its innermost frames; the pane shows a list, not a file |
| `max_variables` | 200 | one `variables` answer is a screenful; the rest of a huge array is reached by expanding |
| `max_watches` | 50 | a watch list is a short list the user reads, not a scripting surface |
| `max_expression` | 1024 bytes | the expression is copied into a request and into the console; a watch is typed, not pasted from a paper |
| `max_console` | 200 lines | the console is a scrollback of the current session, not a log file |
| `max_variable_sets` | 64 (private) | a user expands one node at a time; 64 sets of at most 200 variables bounds the cache. Past it `expand` returns false (the answer is freed, not kept) |
| `max_output` | 100 pieces | unchanged: the debuggee's stdout/stderr, separate from the console |
| `max_variable_depth` | 16 (the core's rows) | a variable tree is indented per level: deeper is not readable, and the bound stops a self-containing answer from recursing without end |

Strings from the adapter are copied, and anything missing or of the wrong JSON type becomes an empty string, 0, or no entry: an adapter's odd
answer leaves what cannot be given empty rather than panicking.

## The pane's model (done 2026-11-23)

`src/keymap/debug_pane.zig` is the pane's pure model, shared by both hosts: the sections in tab order (stack, variables, watch, console, output);
the rows each one lists, with their text and `Tone`; the note shown instead of lines (not debugging, not stopped, no watches, nothing yet, no
output, no frames, no variables); a row cursor and the scroll that follows it; and what a key does, as an `Effect` the host carries out (a
`Command.debug_inspect`, or a prompt for a watch or an expression). It reads an `editor.DebugPanel` and never touches a session, a file or a host's
keys and colours (rule 2); only `view` allocates, in the frame the host owns. `debug_pane_test.zig` is its specification.

## The pane in the bottom dock: the Ui side (done 2026-11-23)

The host-independent half of showing the pane is `Ui.debugSync` (`src/keymap/ui.zig`), called each frame after `syncPanes`. It refills the
`editor.DebugPanel` only when `Runtime.debugPanelVersion` moved, so a host costs nothing while nothing changes. A session beginning opens the bottom dock
(through the same `paneAction` the keys use) and gives the focus straight back to the panes, so typing keeps going to the buffer; a dock the user already
had open is left alone and is not the pane's to close. When the session ends only a dock `debugSync` opened is closed; a dock the user closed meanwhile
stays closed, and the pane is not reopened while that session goes on. The core is told `debug_inspect` `panel` only when "shown" (the dock is open and
there is a session) changes, so a hidden pane costs the adapter nothing beyond the stop's top frame. `debugView` is the model's `view` for the filled
panel, `debugOwnsKeys` is "shown and the bottom dock has the focus", and `debugKey` runs the model's `Effect`: a `Command.debug_inspect`, or the watch /
evaluate prompt whose Enter sends `watch_add` / `eval` (empty text does nothing). How the dock is drawn from those rows is each host's.

## Next

1. **The core** (done 2026-11-23): the frames, threads, scopes, variables, watches and console are the editor's rows (`Runtime.fillDebugPanel`,
   `src/editor/debug_panel.zig`) and `Command.debug_inspect` drives the session; the rows and the actions are tested by `runtime_debug_panel_test.zig`.
   Both editors read the same stop.
2. **Drawing the pane** (the shared Ui side is done 2026-11-23; the model was done 2026-11-23): `src/keymap/debug_pane.zig` gives both interfaces the same
   sections, rows, notes, cursor and key effects, and `Ui.debugSync` follows the core's `debugPanelVersion`, opens the bottom dock when a session begins (without
   taking the focus), closes only the dock it opened when the session ends, tells the core `panel` only when "shown" changes, and turns `debugKey` into a
   `Command.debug_inspect` or the watch / evaluate prompt (`ui_debug_pane_test.zig`). Next is to draw it in the bottom dock of each host (rule 6): the tabs, the
   rows and their tones, the notes, and the prompt the `Effect` asks for. The breakpoints list and the thread list (when there is more than one) still need model
   rows first.
3. **Conditional breakpoints and logpoints**, once the breakpoint list is in the pane.
