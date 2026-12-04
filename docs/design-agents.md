# Agents and the editor

**Status: a decision, not a feature.** Nothing of this is a milestone; the point of this file is that the
conclusions of two experiments (`--listen` with an MCP server, `--embed` per [EMBED.md](EMBED.md)) and of a
third (a small terminal agent used next to the editor, see "What the experiments taught") survive into
lcod as decisions, not code. The Agent Client Protocol (ACP) half is written against ACP v1 as published at
`agentclientprotocol.com` and as shipped by Zed, JetBrains, Neovim (CodeCompanion, avante.nvim,
agentic.nvim), Emacs (agent-shell) and Eclipse (prototype) in 2025–2026.

## The idea in one paragraph

**lcod spawns the agent as a child process and the conversation is a buffer.** The agent has no
interface of its own in this mode: it speaks ACP on its stdio, lcod owns the process, the session and the
files, and the thread is shown as text and marks in a split, like any other buffer, in the terminal
interface and the window interface alike. Because lcod started the agent there is nothing to pair: the
session is shared from the first byte, lcod decides what the agent is told, and the agent's reads and
writes of files go through lcod's buffers. The thread is saved with the layout and comes back with it.

## Why not the alternatives

- **Pairing an agent that was started elsewhere** (`--listen`, a socket the agent must be told about).
  It works, but someone has to say "this agent belongs to that editor". It can be made automatic (below),
  but it stays a discovery problem: which editor, which project, is it still alive. A child process has
  none of those questions.
- **The agent in a terminal pane.** The window interface has terminals; the terminal interface has none,
  and a terminal emulator inside the terminal interface only to host another interface is a lot of code for
  the "GUI drawn in a TUI" look this design wants to avoid. The agent would also keep its own scrollback,
  search and copy, where a buffer gets the editor's.
- **A private protocol.** Everything an agent and an editor need to say to each other is in ACP already,
  and speaking it joins the ecosystem instead of competing with it.

## The two directions

Agents touch an editor from two sides, and they are not the same feature.

| | **B: the editor hosts agents** (ACP; the main design) | **A: tools read and drive the editor** (`--listen`) |
| --- | --- | --- |
| Who is the client | the editor | the tool or agent (MCP client, script) |
| Who owns the session | lcod; the agent is its child | the editor's running session |
| What it is for | an agent with the editor's context, rules and files | read live state and drive actions from outside |
| Standard | ACP, the settled one | lcod's own (`docs/PROTOCOL.md`) |
| Built so far | the client half only: `src/acp` (the protocol as a state machine and a process on pipes) with a fake agent and tests; nothing in the Runtime or the hosts yet (see "What is built") | `--listen` (experimental, worktree) + lcod-mcp, read-only |

B is the daily-use path and comes first. A remains for software lcod did not start (a script, an agent
the user runs by hand in another window); it is not the way lcod's own agent is reached.

## Direction B: the agent is a child process

ACP is JSON-RPC 2.0 on the agent's stdio: the editor is the client, the agent a child process it spawns —
the same shape as an LSP server. The turn flow:

```
initialize (protocolVersion, clientCapabilities: fs, terminal) → auth if the agent wants it
session/new (cwd, mcp servers, mode) → session id          (or session/load, when the agent can)
session/prompt (user text + context blocks) → session/update notifications stream back:
    message chunks (agent text, thought), tool_call and tool_call_update, plan, modes, notices
the agent asks the *client*: session/request_permission, fs/read_text_file, fs/write_text_file,
    terminal/create|output|wait_for_exit|kill, elicitation/create
session/cancel; the turn ends with a stop reason
```

The load-bearing fact is that ACP deliberately leaves the file seam open: the agent never touches the
disk, it asks the client to. That is where lcod's architecture earns its keep.

### How it fits

```
src/editor   runtime_agent.zig   the ACP client: the child process and pipes like runtime_lsp.zig's,
                                 polled from Runtime.poll, no threads (ROADMAP decision 2).
                                 Owns the thread as data: sessions, chunks, tool calls, plan, modes,
                                 stop reasons. No UI words in it.
   snapshot  the thread is shown as rows and marks like everything else
   actions   agent.new_thread, agent.send, agent.send_selection, agent.cancel, agent.set_mode,
             agent.slash_... in the catalog, so the leader and the palette reach them like any action
hosts         the thread as a buffer in a split (any split, not a fixed dock), the prompt machinery for
              permission requests and elicitation, the palette for slash commands
```

- **The agent table** (`agent.<name> = <command line>` in the settings, env overrides
  `LCOD_ACP_<NAME>` like the language servers'): spawned when first used; a missing agent leaves the editor
  plain (the same graceful absence as `zls`). Agents that do not speak ACP natively come through other
  people's bridges; lcod speaks ACP once and inherits their work.
- **The thread is a pseudo-buffer**: it has a stable id in the buffer registry, so switching to it,
  splitting it, closing it and listing it are the buffer operations that already exist, and it is searched,
  scrolled, selected and copied with the editor's own commands. It is text and marks: message text as
  rows, tool calls and the plan as marks and collapsible sections. No new visual vocabulary (the house
  rule). Its special cases are narrow: it is read-only except for its prompt line, and it has no file.
- **The prompt is a line (or lines) at the end of the thread buffer**, edited with the editor's own
  keys; the key that sends it is a catalog action.
- **No second interface in the middle.** The agent draws nothing; what it shows is what the snapshot
  holds. That is also why the terminal interface needs no terminal emulator for it.

### What lcod tells the agent (injection)

Because the editor starts and owns the session it can decide what goes into it, and the user stays in
control of it:

- **At `session/new`:** the workspace root as `cwd`. The project's own instructions are the agent's
  business; it reads them through `fs/read_text_file`, so an open, unsaved `AGENTS.md` is what it sees.
- **With a prompt, only on request:** an action sends the selection, the current buffer or the current
  diagnostics as context blocks (ACP resource blocks, with the path and the range). **Context is pulled
  by the user's action, never pushed behind their back**: no automatic "the user moved the cursor"
  traffic, no watching of buffers. Nothing by default is the unobtrusive default.
- **When the agent asks:** `fs/read_text_file` answers from the open buffer (what the language server
  sees, unsaved text included). Diagnostics, the selection and the open buffers can also be offered as
  tools the agent may call (through the MCP list in `session/new`, backed by the same `Runtime` read
  surface `--listen` uses), so the agent can look when it needs to instead of being handed everything.

An agent **proposes first** by default: its edits arrive as suggestions (marks that carry a replacement) that the person applies or
refuses, and apply-and-review with a checkpoint is a setting ([design-annotations.md](design-annotations.md)). The person's markers
are the natural way to point: a line marked with a note is an instruction, sent only by an action, and the
agent's own findings and reasons come back as `session` marks the person walks to ([design-annotations.md](design-annotations.md)).

The agent never moves the caret, changes focus or opens buffers on its own. A change it proposes is a
diff the user accepts or refuses; where the agent shows a file, lcod shows it in the thread, not in the
user's current window.

### The fs seam (decision 4; the one that matters most)

An agent's `fs/write_text_file` is **not a disk write**. The runtime answers it by applying the change
through the buffer: the same path a user edit takes, so the edit is one undo step per file, tree-sitter
reparses, language-server diagnostics reflow, git marks move, and the changed-on-disk/conflict rules of
`Runtime` apply to the agent exactly as to a person — a buffer with unsaved changes is never silently
overwritten. `fs/read_text_file` answers from the *buffer* when the file is open, from the disk otherwise.
This is the difference between an agent that edits files near an editor and an agent that edits through
the editor; it is only available to a core that owns the text path, and only to a host that spawned the
agent (an agent that was merely paired could write to the disk behind lcod's back).

**Propose-first and the fs seam.** An ACP agent expects `fs/write_text_file` to happen, so a suggestion cannot simply be a different
answer to it. Propose-first works at the permission step instead: the agent's `session/request_permission` for an edit (which carries
the diff) becomes a suggestion mark per changed range, and the request stays open until the person applies, refuses or dismisses
it; the write is then applied through the buffer, or refused with the answer ACP defines for it. An agent that writes without asking
permission first is answered under the setting: with apply-and-review the write is applied with a checkpoint; with propose-first the
write is held the same way and the thread says so. How long a request may stay open, and what an agent does while it waits, depend on
the agent and are to be tried with the fake agent first.

### Permissions

`session/request_permission` and `elicitation/create` are requests to the *host*: the core stores the
request, the host shows a prompt (the one-line prompt and the lists), the answer goes back as one reply.
A request that carries a change shows the diff first, and the diff is what the user approves. The default
is to refuse. Nothing an agent does runs outside `Runtime`'s rules; when agents can drive catalog actions,
`Runtime.available` gates them as it gates the user's own chords.

### The thread comes back

A thread is saved with the session (`design-session.md`): the session file gains an entry per thread, the
agent's name from the table, the agent's own session id, and the buffer's place in the layout. Nothing of
the conversation is stored by lcod: **the agent owns its history** (its own log on disk), and lcod asks the
agent to load it (`session/load`, when the agent advertises the capability). An agent without it starts a
fresh session and the thread buffer says so; the old rows are not invented. When the saved session cannot
be loaded the layout still returns, with an empty thread in its place.

## Direction A: `--listen`, and its seam rule

`--listen` is lcod's own seam for software that lcod did not start, and the experiment taught its own
lesson: **a seam with one consumer proves nothing** (the charter's rule, applied to ourselves). lcod-mcp
was the first consumer, and the read surface it shaped is the candidate contract — `get_workspace`,
`get_diagnostics`, `get_selection`, `get_events(since)` — polled, read-only, in the editor's own protocol.
What was learned:

- The *core side* is validated: the `Runtime` read surface answered a real consumer with real needs. The
  *protocol side* (framing, session, reconnect) is still fused with "what MCP needed".
- Writes, when they come, go through the catalog (`Command` + `Runtime.available`), never as raw text
  edits: that buys permissioning, one-undo-step semantics and recordability for free.
- The marks' event stream (`design-annotations.md`) is a candidate for that second consumer: a read-only watcher with no relation to agents.
- Before this seam stabilizes in lcod it needs a **second consumer, dumber and different in kind**: a
  small stdio client (`lcodctl selection`, `lcodctl wait-event`) that is shell-scriptable, and a coarse one
  (a statusline: "dirty, buffer name, project" at 1 Hz).
- **Finding the editor, for an agent that was started by hand.** The first design needed the user to
  pair the two. It does not have to: the editor publishes `$XDG_RUNTIME_DIR/lcod/<pid>.json` (mode 0600:
  the socket, the workspace root, a last-active time) and removes it on exit; a client takes the files
  whose root contains its working directory, ignores the dead ones, and picks the most recently active.
  This works for the terminal interface, the window interface and any terminal outside them, and is the
  only way into an editor lcod did not start. The window interface's terminals can also carry the socket in
  an environment variable; that is a convenience, not the mechanism (the terminal interface has no
  terminal). It is a fallback for direction A, not the way lcod's own agent is reached.

## What the experiments taught

- **CodeCompanion.nvim, avante.nvim, agentic.nvim** each implement the ACP client in Lua inside the editor:
  an adapter table, the handshake, `session/*` calls, `session/update` rendered into a chat buffer,
  permissions surfaced, fs requests executed through the editor's API. Three lessons: the client is small
  (about the size of `src/lsp`); **their fs writes bypass the buffer model** (write to disk, let the
  editor notice), which is the gap lcod's `Runtime` closes; and every one rebuilds thread UI against its
  host's widgets, which is where they get fiddly. lcod's text-and-marks thread, one implementation for two
  interfaces, avoids that.
- **A small terminal agent used next to the editor** (a reference implementation in Zig, outside this
  repository, kept for learning) showed what an agent's loop needs from a host and that all of it maps
  onto ACP's messages: streamed text and thought as chunks, tool calls with a result, a plan the model
  keeps, a preview of what a call would change shown *before* the user decides, approval per call,
  cancellation that stops the request and any wait, retries inside the agent, a step limit, and sessions
  saved as a log the agent can resume. Its own interface turned out to be the least reusable part, and what
  made it feel natural (the terminal's palette, plain selectable text, a status line, keys with a menu)
  is exactly what a buffer in lcod already is. That is the reason the agent has no interface in this
  design. Two details worth keeping: show the diff before the question, and let the user cancel at any
  point, including at the question.

## Decisions

1. **Two directions, both kept.** They answer different questions; neither subsumes the other. B is the
   main path and comes first.
2. **ACP is the way to host agents, and the agent is lcod's child process.** No private agent protocol;
   no pairing step for an agent lcod started. ACP's own registry is the distribution story if lcod ever
   wants one.
3. **`--listen` stays lcod's own seam** for software lcod did not start, MCP being its first consumer and
   codec, not the seam itself. It is not an lcod feature until it has its second consumer. An agent started
   by hand finds the editor through the runtime-directory file, by working directory, never by being told.
4. **Agent edits go through the buffer.** `fs/write_text_file` is applied by `Runtime` as a buffer edit
   (one undo step per file, reparse, diagnostics reflow, git marks, the conflict rules);
   `fs/read_text_file` answers from the open buffer when there is one. Never a raw disk write.
5. **The thread is a pseudo-buffer: data in the core, text and marks in the hosts**, in any split. No
   new visual vocabulary; the same snapshot machinery as everything else. No terminal emulator and no
   agent interface in between.
6. **Context is pulled by the user's action, never pushed.** The agent never moves the caret, changes
   focus or opens buffers; a proposed change is a diff the user accepts.
7. **The agent owns its history; lcod saves the thread's place.** The session file keeps the agent name,
   its session id and the buffer's place; `session/load` brings the conversation back when the agent can.
8. **Agents are configured like language servers**: a small table, env overrides, spawned on demand,
   graceful absence, polled, no threads.
9. **The default answer to a permission request is no.** Permissions are host prompts; the core asks and
   waits. Anything an agent drives through the catalog is gated by `Runtime.available` like the user's
   own keys.
10. **The editor is the product (Xi's lesson).** Xi-editor died of a beautiful protocol with no daily
    driver on top. Protocol work in lcod always balances against the editor itself; ACP and `--listen` are
    load-bearing decisions, not milestones to race through.

## What is built (2026-12-04)

Step 1 of the order below, in its pure half. Nothing else of this file exists in code.

- **`src/acp`**, a module shaped like `src/lsp`: `session.zig` is the protocol as a state machine with no I/O and no editor types (messages in,
  messages and `Event`s out), `client.zig` joins it to a process on pipes with `rpc.Client`. It imports only `rpc` and names no agent: the
  seam to an agent is the protocol, so any program that speaks ACP on its stdio is one, and the runtime will connect the module to buffers
  later without the module changing. Nothing spawns an agent yet; the gate, when the runtime comes, is the agent table (nothing starts unless an
  agent is configured), not a build flag.
- **Newline-delimited framing.** ACP is one JSON message per line, not `Content-Length` frames, so `rpc` gained a framing mode
  (`rpc.frame.Mode`: `content_length`, the default that the language server and debug adapter keep, and `lines`). A protocol picks its mode
  with `pub const framing` on its session; `rpc.Client` reads it. A line that is not JSON is the session's to skip, so a noisy agent does not
  end the stream; only a line over 64 MB with no end does.
- **Requests of the agent's are held.** `session/request_permission`, `fs/read_text_file` and `fs/write_text_file` become events with a key; the
  details stay in the session and nothing is sent until the caller answers (`answerPermission`, `refusePermission`, `answerRead`,
  `answerWrite`). That is what lets a person take their time, and what the fs seam and propose-first below need. The default answer is
  refuse (the first `reject_once` option, else `cancelled`). `cancel` sends the `session/cancel` notification and answers every held permission
  `cancelled`, as the protocol requires. A file request for a capability that was not offered is answered with an error and is not an event.
- **`tests/fake_acp.zig`**, built and found the way `fake_lsp` is (`test_options`): scenarios `chat`, `edit` (tool call with a diff, permission,
  a write), `slow` (cancel), `read`, `load` (history replay), `noise` and `die`. `zig build test-acp` runs the 36 tests (the session alone, then
  the client against the fake through real pipes); `zig build test` includes them.
- **Wire facts** were read from the specification on 2026-12-03 (protocol version 1) and are in the header of `session.zig`. Not confirmed, so
  tolerated rather than relied on: the exact shape of `agent_thought_chunk` (taken to be that of `agent_message_chunk`), the error codes
  -32002 (resource not found) and -32603 used in the answers to file requests, and a `$/cancel_request` notification.
- **A real agent to try**: `opencode acp` starts an ACP server on stdio. Nothing has been run against it yet; the fake is the only agent the
  tests know. Whether this repository's small reference agent (outside it, kept for learning) gets an `--acp` mode is its own decision and
  not needed for any of this.

## Order of work (if and when lcod takes it)

1. **Done (the client and the fake, above):** `src/acp`, with a **fake agent** in `tests/` (as there is a fake language server
   and debug adapter), one test per op through it: initialize, new, prompt with chunks, a tool call, a
   permission request with a diff, cancel, a stop reason, load. What remains of this step is `runtime_agent.zig`, the
   part that owns the client for the Runtime (the agent table, spawning on first use, polling from `Runtime.poll`).
2. Thread state in the snapshot; the pseudo-buffer in both interfaces; the prompt line and the catalog
   actions (`agent.send`, `agent.cancel`, `agent.new_thread`).
3. Prompts for permissions and elicitation; the fs seam routed through `Runtime`.
4. Context actions (`agent.send_selection`, diagnostics) and saving the thread with the session.
5. Direction A's second consumer (the dumb stdio client) and the runtime-directory file, before
   `--listen`'s contract is called stable.

## Open questions for the user

- **Which agent first**: Gemini CLI (native ACP, the reference implementation), Claude Code (through a
  bridge), or a small agent of our own that speaks ACP on stdio (the reference implementation above
  would need a headless mode first)? The table makes it a settings line either way.
- **Is there one thread per project, or many?** Many is "new_thread" and a picker; one is simpler and
  matches how a session file is shaped today.
- **Permission granularity**: one prompt per request, remembered per tool class for the session, or
  always asked? ACP allows any of the three. An edit that carries a diff should probably always ask.
- **Does the prompt live in the thread buffer or in the editor's own command line?** In the buffer, the
  thread reads like a chat; on the command line it is one more prompt and the buffer stays read-only.
- Whether `--listen` grows its write surface in lcod at all, or stays read-only and lets direction B be
  the only way software acts on the editor's behalf.
