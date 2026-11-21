# Listening: a running editor that other programs can read

Status: built for the terminal editor, read-only (2026-11-20). The code is `src/editor/runtime_read.zig` (read a buffer by its id) and `src/listen/` (the ops, the sessions,
the event sequence, one connection's protocol as a value, and the socket under it); `src/tui/listening.zig` and `fugon --listen` wire it into the terminal editor. The desktop
editor does not listen yet, there is no writing, and the adapter for agents (`fugon-mcp`) is experimental. Linux only: elsewhere `--listen` says it cannot.

## Why

Both interfaces link the editor and own it. A program that is not the user (an agent such as Claude Code or OpenCode, a script, a second interface, `git` asking for a
commit message) can only look at the files on disk, which are not what the editor holds: unsaved text, what the language server says about it, what the user selected.
The editor can speak the protocol (`docs/PROTOCOL.md`, `fugon --embed`) but only to the one host that started it.

The plan is the one Neovim has (`--listen`): the interface that runs the editor also listens on a socket, and other programs attach to *that* editor. Later the same
code can live in a headless host that several interfaces attach to; nothing here depends on which.

## The shape

```
 interface (tui / desktop)  ── owns ──►  editor.Runtime
        │ polls its loop and the socket
        ▼
   src/listen:  Hub (sessions, events)  +  ops.answer(hub, peer, rt, op, payload, out)
        ▲
        │ protocol frames (`docs/PROTOCOL.md`) on a unix socket: `hello`, then `ext` requests, each op a MessagePack map
   peers: an MCP adapter for agents (not built), scripts
```

- `src/listen` is host code both interfaces share, like `src/keymap`. It depends on `editor` (through `Runtime` only: `tests/seam_check.zig` checks its files) and on
  `protocol` for the MessagePack reader and writer. It owns no socket, thread or clock.
- A host owns one `Hub` per editor and one `Peer` per connection. Once per turn of its loop it calls `hub.observe(rt)` **before** `Ui.reportEvents` clears the
  runtime's events. For each request it calls `listen.answer`, and maps the `Outcome` (`no_session`, `denied`, `unknown`, `failed`) to a protocol error.
- Everything is answered on the thread that owns the runtime, from the state as it is at that moment. No op blocks.

## Try it

```
XDG_RUNTIME_DIR=/run/user/1000 fugon --listen file.zig      # the status line says where it listens
ls $XDG_RUNTIME_DIR/fugon/                                  # <pid>.sock and <pid>.info (pid=, root=, socket=)
```

A client connects to the socket and speaks the protocol: a `hello` request first (the version is checked and the codec named; nothing else is offered), then `ext` requests
whose `op` is one below and whose payload is the op's MessagePack map; the answer is an `ext` reply with the op's answer map. Errors are the protocol's: `bad_request` (a
payload that does not read, `no_session`, or an op before `hello`), `denied`, `unsupported` (an op that is not here, or a request that is not `hello` or `ext`) and `failed`
with the word as text. The client programs are `fugon-mcp` (below) and the few lines in `tests/tui_pty.zig` ("fugon --listen: a peer reads the buffer...").

## The adapter for agents: `fugon-mcp` (`src/mcp/`)

An MCP server for Claude Code, OpenCode and the like: JSON-RPC on standard input and output (one message per line), and the editor's socket on the other side. It is a client of
the protocol and imports no editor code (`zig build mcp` builds it into `zig-out/bin`; the default install does not include it yet).

```
claude mcp add fugon -- /path/to/fugon-mcp          # Claude Code, in the project's directory
```

For OpenCode it goes in the global config (`~/.config/opencode/opencode.jsonc`, or `opencode mcp add --global fugon -- /path/to/fugon-mcp`) as a local server:
`"fugon": { "type": "local", "command": ["/path/to/fugon-mcp"], "enabled": true }`, and `opencode reload` (the background service keeps the old process otherwise). A project-local
`opencode.json` did not make the server visible to the model in OpenCode 2.3.0 (`opencode debug config` lists the file, `mcp list` and the model do not), so use the global one.
Tried with OpenCode 2.3.0 and `opencode-go/deepseek-v4.1-flash` (`opencode run`): every tool answered correctly (unsaved text, `zls` diagnostics, a `.env` that is not there), at
a cost too small to show in the run's own accounting. Any client that starts a stdio MCP server works the same way.

- **Which editor** (the first that applies): with `--socket`, that socket; with `--root DIR`, the editor of that directory (both are *fixed*: nothing below overrides them);
  the `project` argument the agent gives a tool call (an absolute directory, any tool); the roots the MCP client lists (`roots/list`, asked once at the first tool call and
  again when the client says they changed, for clients that declare the capability); the working directory the server was started in. The editor chosen is the one under
  `$XDG_RUNTIME_DIR/fugon/` whose project root is that directory or the closest root above it (several with the same root: the newest process); an editor whose pid is gone is
  not offered. **Why so many:** Claude Code starts the server in the project directory, but OpenCode starts every MCP server once, in `/tmp`, whichever project a session is in,
  and its `roots/list` answer is `file:///tmp` too (found by tracing its traffic). So an agent in such a client has to say where it is: when no editor matches, the error lists
  the roots of the editors that are running and says to call again with `project` set, and a model does (a flash model did, from the tool's schema alone). The editor is looked
  for at the first tool call, so the adapter starts whether or not one is running, finds one started later, and finds a restarted one (a lost connection is retried once).
- **Who it says it is:** the MCP client's own name (`clientInfo.name`) is the session's name, kind `agent`, so the editor's `get_workspace` shows who is attached.
- **Tools** (all read-only, all taking `project`): `get_workspace`, `list_buffers`, `read_buffer` (by `path` as `list_buffers` shows it, or `buffer` id, or with neither the buffer the user is in;
  `from_line`/`line_count` or `from_byte`/`byte_count`), `get_selection`, `get_diagnostics` (`path` or `buffer`, `min_severity`, `limit`) and `get_events` (`since`). The
  paths are the ones the editor lists, so a name the agent made up is answered with what is open. `read_buffer` answers with two texts: the facts about the read (version,
  range, `truncated`, `lossy`) as JSON, then the file's text as it is, not escaped. The other tools answer with the editor's answer as JSON.
- **Errors:** a tool that cannot do its work (no editor, a refusal such as a secret file, a lost connection, an answer that does not read, the editor not answering within ten
  seconds) answers with `isError` and a sentence the agent can act on. What is not MCP (bad JSON, an unknown method or tool, an argument of the wrong type) is a JSON-RPC error.
- **MCP versions:** it answers `2025-06-18`, `2025-03-26` or `2024-11-05` when the client asks for one of them, and `2025-06-18` otherwise. Only tools; no resources or prompts yet.

## The transport (`transport.zig`, `conn.zig`)

- **The directory** is `$XDG_RUNTIME_DIR/fugon/` and must be absolute. It is created `0700`; one that exists and is not the user's alone (another owner, any permission for
  group or others, not a directory) is refused (`UnsafeDirectory`). There is no fallback to `/tmp` or any shared place: with no usable runtime directory the editor says it is
  not listening and goes on.
- **The files** are `<pid>.sock` (`0600`) and `<pid>.info` (`0600`, three lines: `pid=`, `root=`, `socket=`). A program finds the editor of a project by reading the
  directory and checking the pid. Both are removed when the editor ends; one left by a crash is replaced by the next editor with that pid, and a reader checks the pid.
- **Who may connect:** on Linux each accepted connection is checked with `SO_PEERCRED` and closed, before anything is read, when its process is not the user's. That check is not
  tested (a test would need a second user); the directory's permissions are the first barrier and are.
- **The threads** are the host's: one accepts, and each connection has a reader and a writer. They only move bytes between the socket and two lists under a mutex, and ring
  a doorbell. The terminal editor turns the ring into one `.remote` event of its loop (at most one is waiting) and, on its own thread, takes the bytes, runs them through
  `Connection.feed` and queues the replies. It also serves on every tick, in case a doorbell was dropped. The editor's thread never waits on a socket: a peer that sends half
  a frame, or asks and does not read, only holds its own two threads (tests do both).
- **A turn's budget:** one turn of the editor's loop answers at most `max_requests_per_turn` (8) requests, one per connection in turn, and stops once their answers made
  `max_answer_bytes_per_turn` (2 MiB; a `read` is up to a megabyte). What is left waits for the next turn, which the transport asks for at once. A turn is what a keystroke waits
  behind, so no peer can make it long, and a peer that floods does not starve the others (a test floods 16 connections and checks both). The editor's thread holds at most 256 KiB
  per connection that it has not answered; past that the socket thread stops taking bytes and the peer waits.
- **Limits:** `max_connections` (16; the next is closed on arrival), a request frame of at most 64 KiB (more ends the connection), 8 MiB of replies waiting for a peer that
  does not read (more ends it), 64 KiB of received bytes not yet taken. Stopping shuts every socket and waits up to two seconds for the threads.
- **`hub.observe`** is called where the editor reports the runtime's events (`reportEvents` in `src/tui/main.zig`), before `Ui.reportEvents` clears them, and nowhere else. It
  also remembers how many of the runtime's events it has copied, so a second look before the clear does not tell them again.

## Sessions and grants

A connection says who it is with `session {name, kind?}` (`kind` is `agent`, `script` or `ui`; a script by default); until then every op is `no_session`. The server,
not the peer, says what it may do: the grants are `read`, and nothing in this module grants more. The ops that would change the text, run a command or move the user's
caret, view or current buffer (`insert`, `move`, `select`, `run`, `snapshot`) are `denied`. Writing comes later and will arrive with versions on every edit, the author
on every change, and a way for the user to accept or refuse what a peer proposes; it is not to be added as a plain op.

There are at most `max_sessions` (16) at once, a name is 1 to 64 bytes, and sessions joining and leaving are events.

## The ops

All payloads and answers are one MessagePack map; a key an op does not know is skipped; anything else wrong is `BadPayload`.

| op | payload | answer |
| --- | --- | --- |
| `session` | `{name, kind?}` | `{session, root, grants, limits}` |
| `workspace` | `{}` | `{root, you, sessions: [{id, name, kind}]}` |
| `buffers` | `{}` | `{buffers: [{id, name, path, dirty, conflict, current, version, bytes, lines}], truncated}`: only buffers that are shared (below) |
| `read` | `{buffer, from_line?, line_count?, from_byte?, byte_count?}` | `{buffer, version, from_byte, to_byte, from_line, to_line, total_bytes, total_lines, text, truncated, lossy}` |
| `selections` | `{buffer?}` | `{buffer, version, view, focused, selections: [[anchor, head]...], primary, selected_text, truncated}` |
| `diagnostics` | `{buffer?, min_severity?, limit?}` | `{diagnostics: [{buffer, path, version, start, end, severity, message}], truncated}` |
| `events` | `{since?}` | `{events: [{seq, kind, buffer?, version?, op?, reason?, name?}], next, dropped}` |

Things a peer needs to know:

- **Offsets and columns are bytes**, everywhere. A position is `{line, col, byte}`.
- **`version` is a counter** that changes whenever a buffer's text does (an edit, an undo, a redo, a load or reload) and not for carets, the view or saving. The same text
  can have a later number. A peer that read at version *n* knows by it whether it holds what the buffer holds. It is what a later write will have to name.
- **`read` asks by lines or by bytes, not both**; with neither it is the whole buffer up to `max_read_bytes` (1 MiB). A read cut at the limit says `truncated`, ends on a
  line for a read of lines, and never inside a character; the peer asks again from `to_byte`. `to_line` is one past the last line the text touches.
- **`lossy`**: a MessagePack `str` is UTF-8, the editor's text is bytes. Each byte that is not part of a valid sequence is U+FFFD in `text` and `lossy` is true; the
  offsets are still the buffer's. A peer must not write a lossy range back as if it were exact.
- **`selections`** are the carets of a pane (`docs/design-views.md`): with no `buffer`, the pane that has the focus; with one, a pane that shows it (the focused one when it does).
  The answer says which pane (`view`) and whether it has the focus, so an agent knows whether it is reading what the user is looking at. A pane that is not focused is read as a
  copy (`Runtime.selectionsOf`): the focus and the text version do not move. A buffer that is open but that no pane shows has no carets: `not_shown`.
- **`events`** is a sequence, not a queue: a peer remembers `next` and asks `since` it, so peers do not steal events from each other. `dropped` says the sequence went
  past what is kept (`max_events`, 256) since the peer's `since`, and it should read again what it cares about. A `changed` or `diagnostics_changed` that nobody has read
  is replaced by a newer one of the same buffer, so a slow peer is told once. The first `observe` only learns what is open.
- `failed` words: `no_such_buffer`, `not_shown` (`selections` of a buffer no pane shows), `no_shared_buffer` (`selections` while the user is in a buffer that is not shared), `already_attached`, `too_many_sessions`.

## What is not shared (`access.zig`)

A buffer whose file is outside the root, or one that keeps a secret by its name (`.env`, `.env.*`, `*.pem`, `*.key`, `*.p12`, `*.pfx`, `id_rsa` and its kin, `.netrc`,
`.pgpass`), **does not exist for a peer**: it is not in `buffers`, it has no events (not `opened`, `changed` or `saved`), `diagnostics` of all buffers leaves it out, and asking
for it by id answers `no_such_buffer`, exactly as for a buffer that is not open, so its id cannot be probed. If the user is in such a buffer, `selections` says `no_shared_buffer`
and `buffers` lists none as `current`. A buffer that stops or starts being shared (saved under another name) is told as `closed` or `opened`. The rule is one function used by the
ops and by the event sequence, so they cannot disagree. (It used to be "listed but not readable"; hiding was chosen because even a file's existence, size and saves are information
about a secret.) The list is a floor, not a promise; a project that keeps secrets elsewhere is not helped by it.

**What git ignores is not shared either** (`vcs/ignore.zig`, `vcs/checker.zig`, used by the terminal editor): `.env.local`, `secrets.yml`, `credentials.json` and the like live in
`.gitignore`, which is a far better floor than names. The editor reads, without starting a process, `.git/info/exclude`, git's global ignore file
(`$XDG_CONFIG_HOME/git/ignore`, else `~/.config/git/ignore`), and the `.gitignore` of the repository's root and of every directory between it and the file; the repository is the
nearest one at or above the editor's root. The matcher is a reading of `gitignore(5)` (anchoring, `**`, `!`, directory-only patterns, nothing coming back from an ignored directory),
tested on its own and compared with `git check-ignore` on 700 random and hand-made cases. It errs towards ignoring: a tracked file that a pattern names is still hidden. The files are
looked at again every second, so an edit of a `.gitignore` is noticed, and a buffer that stops or starts being ignored is told as `closed` or `opened`. Not read: `core.excludesFile` set
in a git config, and the `info/exclude` of the main repository when the editor works in a linked worktree. The name list stays on top of this.

## Limits

Each has its reason in `ops.zig` and `hub.zig`: `max_read_bytes`, `max_selection_bytes`, `max_buffers`, `max_diagnostics`, `max_sessions`, `max_name_bytes`, `max_events`,
and `payload.max_payload_fields`. Any bytes in give an error and no panic (a test sends random and damaged payloads to every op).

## Not done

- The desktop editor's side: the same doorbell into gris's loop. (`fugon-desktop --listen` is refused as an unknown option.)
- Other platforms: macOS needs `LOCAL_PEERCRED` and a way to know the user and pid without libc; Windows needs a named pipe with an access list.
- Starting to listen from inside a running editor (`Alt+K a d` and `a s` disconnect and stop; there is no start). A setting to withhold untitled buffers.
- `core.excludesFile` from a git config; the main repository's `info/exclude` from a linked worktree; hiding a file by something other than its name and git's rules (a setting
  with a list of the user's own).
- A way to find the editor of a project: the `.info` files are there, nothing reads them but a person.
- Writing: designed in `docs/design-listen-write.md` (proposals the user reviews and accepts; the editor applies them as one undo step marked as the agent's). Nothing here edits.
- ACP (the editor as the agent's client, Zed's protocol), and MCP resources (each buffer as a resource, with change notifications from `get_events`).
- `fugon-mcp` on macOS and Windows (it looks for editors by a pid and a unix socket; the transport itself is Linux only so far).
- Each peer's own view (what an agent that edits would look at); `branch` in `workspace`; the language of a buffer in `buffers`; `source` and `code` of a diagnostic.
- `src/tui/embed_core.zig` has a private copy of the payload reader that `src/listen/payload.zig` copies. When both stay, one of them goes.

## The user sees it and can cut it off

An agent reading unsaved buffers silently is the thing a user must be able to notice, so (in the terminal editor, the only host that listens so far):

- **The status bar** says `listening` when the editor listens, and `AGENTS 2: claude-code, opencode` (a badge, in the colour of the recording badge) when programs are attached, with
  the names they gave. It comes first in the bar, after the file's name and flags, so a long message or a narrow window cannot push it out of sight, and the bar is drawn again
  when someone attaches or leaves, with no key pressed. The names are shown, never trusted: a peer chooses its own name and kind. A name must be valid text with no control
  character (a name with an escape sequence is refused at `session`, so it cannot reach the terminal through the bar), at most 64 bytes, and the bar clips a long list at a whole name.
- **`Alt+K a d`** (`Shell.listen_drop`, "Disconnect agents and other peers") closes the connection of every peer, says how many, and **refuses new connections** until
  **`Alt+K a r`** (`listen_resume`, "Let agents connect again"): the bar says `listening (paused)` meanwhile. Closing alone was not a cut-off, since an adapter reconnects at its
  next call (seen in use: the badge came straight back). A connection that arrives while paused is answered `denied` with the reason (`paused: the user has disconnected agents ...`),
  which `fugon-mcp` shows to the agent as "do not try again unless the user asks"; that is a courtesy to a well-behaved agent, and the refusing is the editor's. **`Alt+K a s`** (`Shell.listen_stop`, "Stop listening for agents") closes the socket and removes it, until the editor is started again with `--listen`. Both are
  in the palette. They are shell actions of `src/keymap`, driven through `keymap.ListenControl` (plain function pointers: the keymap knows nothing of sockets), so the window
  editor has them too and says `not listening here: the terminal editor does, started with --listen`. Starting to listen from inside a running editor is not done.

## What is and is not a boundary

- `fugon-mcp` is **not a security boundary**. Any process of the same user, including a shell command an agent runs, can speak the socket directly and does not need the adapter.
  What an agent can do is what the editor lets a session do: the grants (read only) are the editor's and are enforced in the editor, and so is what is not shared.
- A session's **name and kind are labels** the peer gave itself: for display, never for a decision.
- Who may connect is the user's uid (`peerAllowed`) and the directory's permissions; there is no token. Programs running as the user are not isolated from each other, here or in
  nvim's `--listen`.
- **Untitled buffers are shared by default.** A buffer with no file is the user's own typing and often a scratch for notes that an agent is meant to see; the cost is that a secret
  pasted into one is readable like the rest. There is no setting to withhold them yet; hiding by name (`.env` and the like) does not apply to a buffer with no name.

## Security, in short

The socket is the boundary: only the user's own processes may connect, and a connection is read-only until a grant says more. There is no op that evaluates anything,
and none will be added. Anything a project can set that makes the editor run a program (a language server's command, a task) needs the user's say once, kept by a hash of
the file, before a peer can cause it. That belongs with the writing, not here.
