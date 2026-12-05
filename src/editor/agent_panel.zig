//! The agent thread as a host paints it (docs/design-agents.md): plain rows with the text already made; no layout, no colours, no keys
//! (rule 2). Filled by `Runtime.agentPanel` from the agent's session; the actions that change it are `Command.agent_send`, `agent_cancel`
//! and `agent_new_thread`. The thread is read-only: the person types on the editor's prompt line, and a host shows these rows beside the text.
const std = @import("std");

/// Most rows a thread keeps; past it the oldest go (a note row says how many were dropped).
pub const max_rows = 1000;

/// Most bytes one row keeps; a longer text is cut and ends in "…".
pub const max_row_bytes = 64 * 1024;

pub const RowKind = enum {
    /// What the person sent.
    you,
    /// What the agent said. Consecutive chunks are one row.
    agent,
    /// What the agent thought (consecutive chunks are one row).
    thought,
    /// A tool call, as one line: "title [status]" (the status is the call's latest: pending, in_progress, completed, failed).
    tool,
    /// The editor's own line: a turn ended ("stopped: end_turn"), a request was refused, the agent ended, older rows were dropped.
    note,
};

pub const Row = struct {
    kind: RowKind,
    text: []const u8,
};

pub const Panel = struct {
    /// Whether an agent is configured at all (`LCOD_ACP`); with none a host shows nothing and offers no agent actions.
    configured: bool = false,
    /// A turn is on: a prompt was sent (or waits for the agent to be ready) and no stop reason came yet.
    running: bool = false,
    /// What the agent asks the person, when it waits for an answer (`LCOD_ACP_PERMISSIONS=ask`): one line with the keys that answer it; empty when it asks nothing.
    asking: []const u8 = "",
    /// What the question is about, as a diff for the host to show (lines whose first character is `@` for a header, `-` removed, `+` added, a space for context), when the
    /// agent's request has a change or a command to show; empty otherwise.
    ask_diff: []const u8 = "",
    /// The oldest row first. Borrowed from the arena the panel was made in.
    rows: []const Row = &.{},
};
