# Listening: a running editor that other programs can read

Status: design and a first slice of code (2026-11-20). The code is `src/editor/runtime_read.zig` (read a buffer by its id) and `src/listen/` (the ops, the sessions
and the event sequence). Nothing opens a socket yet and no interface imports `listen`.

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
        │ MessagePack maps over the protocol's frames (the transport is the host's, not built yet)
   peers: an MCP adapter for agents, scripts, `fugon --remote ...`
```

- `src/listen` is host code both interfaces share, like `src/keymap`. It depends on `editor` (through `Runtime` only: `tests/seam_check.zig` checks its files) and on
  `protocol` for the MessagePack reader and writer. It owns no socket, thread or clock.
- A host owns one `Hub` per editor and one `Peer` per connection. Once per turn of its loop it calls `hub.observe(rt)` **before** `Ui.reportEvents` clears the
  runtime's events. For each request it calls `listen.answer`, and maps the `Outcome` (`no_session`, `denied`, `unknown`, `failed`) to a protocol error.
- Everything is answered on the thread that owns the runtime, from the state as it is at that moment. No op blocks.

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
| `buffers` | `{}` | `{buffers: [{id, name, path, dirty, conflict, current, readable, version, bytes, lines}], truncated}` |
| `read` | `{buffer, from_line?, line_count?, from_byte?, byte_count?}` | `{buffer, version, from_byte, to_byte, from_line, to_line, total_bytes, total_lines, text, truncated, lossy}` |
| `selections` | `{buffer?}` | `{buffer, version, selections: [[anchor, head]...], primary, selected_text, truncated}` |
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
- **`selections`** are the user's, in the buffer the user is in. Another buffer's are not told (`not_focused`): they belong to parked views (`docs/design-views.md`),
  and an accessor for them is the next thing the views work has to give.
- **`events`** is a sequence, not a queue: a peer remembers `next` and asks `since` it, so peers do not steal events from each other. `dropped` says the sequence went
  past what is kept (`max_events`, 256) since the peer's `since`, and it should read again what it cares about. A `changed` or `diagnostics_changed` that nobody has read
  is replaced by a newer one of the same buffer, so a slow peer is told once. The first `observe` only learns what is open.
- `failed` words: `no_such_buffer`, `not_focused`, `already_attached`, `too_many_sessions`.

## What a peer may not read

A buffer whose file is outside the root, or one that keeps a secret by its name (`.env`, `.env.*`, `*.pem`, `*.key`, `*.p12`, `*.pfx`, `id_rsa` and its kin, `.netrc`,
`.pgpass`), is **listed but not readable** (`readable: false`): `read`, `selections` and `diagnostics` of it are `denied`, and it is left out of a `diagnostics` for all
buffers. The list is a floor, not a promise; a project that keeps secrets elsewhere is not helped by it.

## Limits

Each has its reason in `ops.zig` and `hub.zig`: `max_read_bytes`, `max_selection_bytes`, `max_buffers`, `max_diagnostics`, `max_sessions`, `max_name_bytes`, `max_events`,
and `payload.max_payload_fields`. Any bytes in give an error and no panic (a test sends random and damaged payloads to every op).

## Not done

- A transport: the socket, where it lives (a user-only directory under `$XDG_RUNTIME_DIR`, checked for its owner), the discovery file by project root, the check of who
  connects, and the loop that polls it in each interface (the terminal's loop is vaxis's, which has a thread posting `tick` already; the desktop's is gris's).
- Writing: a replace by buffer and version, the author of each change, undo per author, proposals the user accepts. Nothing here edits.
- The adapter for agents (MCP, or ACP), as a separate small program that speaks these ops.
- Selections of every view, and each peer's own view; `branch` in `workspace`; the language of a buffer in `buffers`; `source` and `code` of a diagnostic.
- `src/tui/embed_core.zig` has a private copy of the payload reader that `src/listen/payload.zig` copies. When both stay, one of them goes.

## Security, in short

The socket is the boundary: only the user's own processes may connect, and a connection is read-only until a grant says more. There is no op that evaluates anything,
and none will be added. Anything a project can set that makes the editor run a program (a language server's command, a task) needs the user's say once, kept by a hash of
the file, before a peer can cause it. That belongs with the writing, not here.
