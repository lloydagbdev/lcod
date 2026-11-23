# Agents and the editor (two directions)

**Status: a decision, not a feature.** Nothing of this is a milestone; the point of this file is that the
two directions below were worked out in experiments (`--listen` with an MCP server, `--embed` per
[EMBED.md](EMBED.md)) and that the conclusions survive into fugon as decisions, not code. The
Agent Client Protocol (ACP) half is written against ACP v1 as published at `agentclientprotocol.com`
and as shipped by Zed, JetBrains, Neovim (CodeCompanion, avante.nvim, agentic.nvim), Emacs
(agent-shell) and Eclipse (prototype) in 2025–2026.

## The two directions

Agents touch an editor from two sides, and they are not the same feature. One seam for each;
neither is a substitute for the other.

| | **A: tools read and drive the editor** (`--listen`) | **B: the editor hosts agents** (ACP) |
| --- | --- | --- |
| Who is the client | the tool or agent (MCP client, script, editor) | the editor |
| Who owns the session | the editor's running session | a child process (Claude Code, Gemini CLI, …) |
| What it is for | read live state, drive actions from outside | give an agent a UI, context and a safe way to edit |
| Standard | fugon's own (`docs/PROTOCOL.md`) | ACP, the settled one |
| Built so far | `--listen` (experimental, worktree) + fugon-mcp, read-only | nothing; this file is the decision |

Direction A answers *"what is the editor doing, and make it do X"*. Direction B answers *"run this
agent with my editor's context and my editor's rules"*. A system that only has A bolted an agent to
the side; a system that only has B is sealed to outside tools. fugon wants both, B first because it
is the one with a proven standard and the one daily use asks for.

## Direction B: hosting agents over ACP

ACP is JSON-RPC 2.0 on the agent's stdio: the editor is the client, the agent a child process it
spawns — the same shape as an LSP server. The turn flow:

```
initialize (protocolVersion, clientCapabilities: fs, terminal) → auth if the agent wants it
session/new (cwd, mcp servers, mode) → session id
session/prompt (user text) → session/update notifications stream back:
    message chunks (agent text, thought), tool_call and tool_call_update, plan, modes, notices
the agent asks the *client*: session/request_permission, fs/read_text_file, fs/write_text_file,
    terminal/create|output|wait_for_exit|kill, elicitation/create
session/cancel; the turn ends with a stop reason
```

The load-bearing fact is that ACP deliberately leaves the file seam open: the agent never touches
the disk, it asks the client to. That is where fugon's architecture earns its keep.

### How it fits

```
src/editor   runtime_agent.zig   the ACP client: the child process and pipes like runtime_lsp.zig's,
                                 polled from Runtime.poll, no threads (ROADMAP decision 2).
                                 Owns the thread as data: sessions, chunks, tool calls, plan, modes,
                                 stop reasons. No UI words in it.
   snapshot  the thread is shown as rows and marks like everything else
   actions   agent.new_thread, agent.cancel, agent.set_mode, agent.slash_... in the catalog, so the
             leader and the palette reach them like any action
hosts         the thread pane (the right dock: its first tenant), the prompt machinery for
              permission requests and elicitation, the palette for slash commands
```

- **The agent table** (`agent.<name> = <command line>` in the settings, env overrides
  `FUGON_ACP_<NAME>` like the language servers'): spawned when first used, a missing agent leaves
  the editor plain (the same graceful absence as `zls`). Non-native agents ride other people's
  bridges (`claude-code-acp`, the Codex adapters); fugon speaks ACP once and inherits their work.
- **The right dock is the thread pane's home**, as the bottom dock is the debug pane's
  (`design-debug-pane.md`): a dock, not a pane kind, so it never rearranges the split tree.
- **The thread is text and marks**, not a widget tree: message text as rows, tool calls and the plan
  as marks and collapsible sections, in both interfaces, from the snapshot. No new visual vocabulary
  (the house rule).

### The fs seam (decision 4; the one that matters most)

An agent's `fs/write_text_file` is **not a disk write**. The runtime answers it by applying the
change through the buffer: the same path a user edit takes, so the edit is one undo step per file,
tree-sitter reparses, language-server diagnostics reflow, git marks move, and the
changed-on-disk/conflict rules of `Runtime` apply to the agent exactly as to a person — a buffer
with unsaved changes is never silently overwritten. `fs/read_text_file` answers from the *buffer*
when the file is open (what the language server sees, unsaved text included), from the disk
otherwise. This is the difference between an agent that edits files near an editor and an agent
that edits through the editor; it is only available to a core that owns the text path.

### Permissions

`session/request_permission` and `elicitation/create` are requests to the *host*: the core stores
the request, the host shows a prompt (the one-line prompt and the lists), the answer goes back as
one reply. The default is to refuse. Nothing an agent does runs outside `Runtime`'s rules; when
agents can drive catalog actions (direction A from inside), `Runtime.available` gates them as it
gates the user's own chords.

## Direction A: `--listen`, and its seam rule

`--listen` is fugon's own seam for the other direction, and the experiment taught its own lesson:
**a seam with one consumer proves nothing** (the charter's rule, applied to ourselves). fugon-mcp
was the first consumer, and the read surface it shaped is the candidate contract —
`get_workspace`, `get_diagnostics`, `get_selection`, `get_events(since)` — polled, read-only, in
the editor's own protocol. What was learned:

- The *core side* is validated: the `Runtime` read surface answered a real consumer with real
  needs. The *protocol side* (framing, session, reconnect) is still fused with "what MCP needed".
- Writes, when they come, go through the catalog (`Command` + `Runtime.available`), never as raw
  text edits: that buys permissioning, one-undo-step semantics and recordability for free.
- Before this seam stabilizes in fugon it needs a **second consumer, dumber and different in
  kind**: a small stdio client (`fugonctl selection`, `fugonctl wait-event`) that is shell-scriptable,
  and a coarse one (a statusline: "dirty, buffer name, project" at 1 Hz). If one surface serves the
  demanding tenant (an agent) and the different one, it is right; a second endpoint for the second
  consumer means the first tenant shaped it.

## What the Neovim implementations teach

CodeCompanion.nvim (the reference; its `lua/codecompanion/acp/init.lua` is written to be lifted),
avante.nvim and agentic.nvim each implement the ACP client in Lua inside the editor: an adapter
table (command line, auth method and env, capabilities), the handshake, `session/*` calls,
`session/update` rendered into a chat buffer, permissions surfaced, fs requests executed via the
vim API. Three lessons:

1. **The client is small** — about the size of `src/lsp`. fugon does not need adapters of its own;
   the bridges (`claude-code-acp` and friends) are other people's and work for any client.
2. **Their fs writes bypass the buffer model** (write to disk, let the editor notice). That is the
   gap fugon's `Runtime` closes, and the reason fugon's version is worth having.
3. **Every one rebuilds thread UI against its host's widgets**, which is where they get fiddly;
   fugon's text-and-marks thread is one implementation for two interfaces.

## Decisions

1. **Two directions, both kept.** They answer different questions; neither subsumes the other.
2. **ACP is the way to host agents.** No private agent protocol; when fugon grows an agent pane it
   speaks ACP and joins the existing ecosystem (Zed, JetBrains, Neovim, Emacs) rather than
   competing with it. ACP's own registry is the distribution story if fugon ever wants one.
3. **`--listen` stays fugon's own seam** for tools reading and driving the editor, MCP being its
   first consumer and codec, not the seam itself. It is not a fugon feature until it has its second
   consumer (decision in "Direction A").
4. **Agent edits go through the buffer.** `fs/write_text_file` is applied by `Runtime` as a buffer
   edit (one undo step per file, reparse, diagnostics reflow, git marks, the conflict rules);
   `fs/read_text_file` answers from the open buffer when there is one. Never a raw disk write.
5. **The thread is data in the core, text and marks in the hosts, in the right dock.** No new
   visual vocabulary; the same snapshot machinery as everything else.
6. **Agents are configured like language servers**: a small table, env overrides, spawned on
   demand, graceful absence, polled, no threads.
7. **The default answer to a permission request is no.** Permissions are host prompts; the core
   asks and waits. Anything an agent drives through the catalog is gated by `Runtime.available`
   like the user's own keys.
8. **The editor is the product (Xi's lesson).** Xi-editor died of a beautiful protocol with no
   daily driver on top. Protocol work in fugon always balances against the editor itself; ACP and
   `--listen` are load-bearing decisions, not milestones to race through.

## Order of work (if and when fugon takes it)

1. `runtime_agent.zig`: the client, with a **fake agent** in `tests/` (as there is a fake language
   server and debug adapter), one test per op through it.
2. Thread state in the snapshot; the right-dock pane in both interfaces; the catalog actions.
3. Prompts for permissions and elicitation; the fs seam routed through `Runtime`.
4. Direction A's second consumer (the dumb stdio client) before `--listen`'s contract is called
   stable.

## Open questions for the user

- **Which agent first**: Gemini CLI (native ACP, the reference implementation) or Claude Code
  (through `claude-code-acp`)? The table makes it a settings line either way.
- **Are agent threads pseudo-buffers** (stable ids in the buffer registry, so switching to a thread
  is switching buffers) **or a separate registry** shown only in the dock? Pseudo-buffers reuse
  everything (pickers, ids, snapshots) and cost a special case in every buffer listing.
- **Permission granularity**: one prompt per request, remembered per tool class for the session, or
  always asked? ACP allows any of the three.
- Whether `--listen` grows its write surface in fugon at all, or stays read-only and lets direction
  B be the only way software acts on the editor's behalf.
