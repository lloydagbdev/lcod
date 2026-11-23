# The debug pane: looking at a stop

**Status: the session half is built** (`src/dap/session.zig`, specified by `session_inspect_test.zig`). The pane itself, and the core data and
actions that carry it to an interface, are still ahead. This note fixes the rules the rest builds on.

## What the session gives

After a `stopped` event the session learned only the top frame (`location`). It now also gives, when a host asks:

- `frames`: the stopped thread's stack, innermost first, up to `max_frames`; `frames_truncated` says the adapter has more.
- `threads`: the adapter's thread list.
- `selected_frame`, `location`: the frame the user looks at, and its place (the host shows it; `stops` counts each new place).
- `scopes` of the selected frame, and `variablesOf(reference)` for the scopes and for any variable whose `variablesReference` is not 0.
- `watches`: expressions that survive the program running on, with the value each was last worth (and `failed` when the adapter refused one).
- `console`: the lines typed for `evaluateRepl` and the adapter's answers, oldest first.
- The lazy parts of the protocol: `inspect` (once per stop), `selectFrame`, `selectThread`, `expand`, `addWatch`/`removeWatch`, `evaluateRepl`.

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

Strings from the adapter are copied, and anything missing or of the wrong JSON type becomes an empty string, 0, or no entry: an adapter's odd
answer leaves what cannot be given empty rather than panicking.

## Next

1. **The core**: put the frames, threads, scopes, variables, watches and console into the editor's data (through `Runtime`, as `Snapshot`
   data; rule 2: no layout in the core) and add the actions that call the session (`inspect`, `selectFrame`, `selectThread`, `expand`,
   `addWatch`, `evaluateRepl`, stepping). Both editors then see the same stop.
2. **The pane**: the shared debug pane in `src/keymap` for the bottom dock, in both interfaces (rule 6): call stack, variables, watch,
   breakpoints, console, and the thread list when there is more than one.
3. **Conditional breakpoints and logpoints**, once the breakpoint list is in the pane.
