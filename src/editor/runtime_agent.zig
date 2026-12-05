//! The agent thread: the runtime owns an Agent Client Protocol client (`src/acp`) for the program `LCOD_ACP` names, and keeps what is said
//! as rows a host paints (`agent_panel.zig`). This slice is read-only (docs/design-agents.md, order of work 1): a person sends text, the
//! agent's text, thoughts and tool calls stream into the thread, a turn can be cancelled. Nothing the agent asks changes a file:
//!
//! - a permission request is refused (`Session.refusePermission`) and a note row says so;
//! - `fs/write_text_file` is answered not written (`answerWrite(key, false)`);
//! - `fs/read_text_file` is answered with the text of the open buffer of that path (unsaved edits included), else the file on disk, and
//!   only for a path inside the workspace root (`readText`); anything else is answered with no content.
//!
//! No agent is started until the first `agent_send`, and with `LCOD_ACP` unset nothing here does anything: no process, no error.
//! Everything is polled from `Runtime.poll` (`service`), never blocks, and uses no thread.
const std = @import("std");
const acp = @import("acp");
const core = @import("root.zig");
const Runtime = @import("runtime.zig").Runtime;
const panel_mod = @import("agent_panel.zig");
const atomic_write = @import("atomic_write.zig");

pub const Row = panel_mod.Row;
pub const RowKind = panel_mod.RowKind;

/// The most bytes `readText` reads from a file the agent asks about. An agent reads a source file or a document, not a disk image: a
/// larger file is answered with no content rather than held in memory.
pub const max_read_bytes: usize = 8 * 1024 * 1024;

/// The state `Runtime.agent` holds.
pub const State = struct {
    /// The program and its arguments (`LCOD_ACP`, words split on spaces, tabs and line breaks). Empty: no agent. Borrowed from the arena
    /// `configure` was given (the tests set it directly).
    command: []const []const u8 = &.{},
    /// The program of the stdio MCP server (`lcod-mcp`) the agent is given to read the editor with: `LCOD_MCP`, else what the host set (the one next to
    /// its own executable). Empty: the agent gets none. Borrowed from the arena.
    tools_command: []const u8 = "",
    /// `LCOD_ACP_PERMISSIONS=ask`: the agent's permission requests are put to the person (`agent_answer`) instead of being refused.
    ask: bool = false,
    /// The keys of the requests waiting for the person, oldest first (the session holds the requests).
    asking: std.ArrayList(u64) = .empty,
    /// `LCOD_ACP_MODEL`: the model to ask the agent for (`session/set_model`), as the agent names it. Empty: the agent's own choice. Borrowed from the arena.
    model: []const u8 = "",
    /// The environment set the command or the model (`LCOD_ACP`, `LCOD_ACP_MODEL`): what was saved from an earlier run does not replace it.
    command_from_env: bool = false,
    model_from_env: bool = false,
    /// Where the choice is kept between runs: `agent.txt` in the folder of the settings file (`loadSettings` sets it). Owned; null: not kept.
    choice_path: ?[]u8 = null,
    /// What `agent_set_command` and `agent_set_model` made (owned): the text `command` points into, its words, and the model.
    command_text: ?[]u8 = null,
    command_words: ?[][]const u8 = null,
    model_text: ?[]u8 = null,
    /// The models the agent offered (`Event.models`: lines of `id`, a tab, the name) and the one in use; owned. Empty until a session opens.
    models: ?[]u8 = null,
    current_model: ?[]u8 = null,
    /// The running agent; null before the first send, after `agent_new_thread` and after the process ended.
    client: ?*acp.Client = null,
    /// The thread, oldest first. Every text is owned (allocated with the runtime's allocator).
    rows: std.ArrayList(Row) = .empty,
    /// The tool call id of each row, when the row is a tool row; parallel to `rows` (null for every other kind). Owned.
    row_ids: std.ArrayList(?[]u8) = .empty,
    /// A turn is on (see `agent_panel.Panel.running`).
    running: bool = false,
    /// The text of an `agent_send` made before the session was ready; sent as the prompt when `session_ready` comes. Owned.
    waiting: ?[]u8 = null,
    /// Moves whenever the panel would be different (a row added or extended, `running` changed, the thread dropped). Never goes back.
    changes: u64 = 0,

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        if (s.client) |c| c.deinit();
        for (s.rows.items) |r| gpa.free(r.text);
        s.rows.deinit(gpa);
        for (s.row_ids.items) |id| if (id) |i| gpa.free(i);
        s.row_ids.deinit(gpa);
        if (s.waiting) |w| gpa.free(w);
        s.asking.deinit(gpa);
        if (s.choice_path) |t| gpa.free(t);
        if (s.command_text) |t| gpa.free(t);
        if (s.command_words) |w| gpa.free(w);
        if (s.model_text) |t| gpa.free(t);
        if (s.models) |t| gpa.free(t);
        if (s.current_model) |t| gpa.free(t);
        s.* = .{};
    }
};

/// `LCOD_ACP`: the command line of the agent (`opencode acp`, or the fake in the tests). A value with no words means no agent.
pub fn configure(s: *State, arena: std.mem.Allocator, env: *const std.process.Environ.Map) !void {
    s.command = &.{};
    s.ask = if (env.get("LCOD_ACP_PERMISSIONS")) |v| std.mem.eql(u8, std.mem.trim(u8, v, " \t\r\n"), "ask") else false;
    s.command_from_env = false;
    s.model_from_env = false;
    if (env.get("LCOD_MCP")) |m| s.tools_command = try arena.dupe(u8, m);
    s.model = if (env.get("LCOD_ACP_MODEL")) |m| try arena.dupe(u8, std.mem.trim(u8, m, " \t\r\n")) else "";
    s.model_from_env = s.model.len > 0;
    const line = env.get("LCOD_ACP") orelse return;
    var argv: std.ArrayList([]const u8) = .empty;
    var words = std.mem.tokenizeAny(u8, line, " \t\r\n");
    while (words.next()) |w| try argv.append(arena, w);
    s.command = argv.items;
    s.command_from_env = argv.items.len > 0;
}

/// What the runtime does for `agent_send`, `agent_cancel` and `agent_new_thread`.
pub fn run(rt: *Runtime, cmd: core.Command) Runtime.Error!void {
    switch (cmd) {
        .agent_send => |text| {
            if (rt.agent.command.len == 0) return rt.setNote("no agent: set LCOD_ACP, or choose one with Alt+K i a", .{});
            const client = (try startClient(rt)) orelse return;
            try addRow(rt, .you, text);
            setRunning(rt, true);
            if (client.session.session_id != null) {
                sendPrompt(rt, client, text) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {
                        try addNote(rt, "the agent did not take the message: {s}", .{@errorName(err)});
                        setRunning(rt, false);
                        return;
                    },
                };
                client.push();
            } else {
                try queueWaiting(rt, text);
            }
        },
        .agent_answer => |answer| try answerOldest(rt, answer),
        .agent_set_command => |line| try setCommand(rt, line),
        .agent_set_model => |model| try setModel(rt, model),
        .agent_connect => {
            if (rt.agent.command.len == 0) return rt.setNote("no agent: set LCOD_ACP, or choose one with Alt+K i a", .{});
            _ = try startClient(rt);
        },
        .agent_cancel => {
            const client = rt.agent.client orelse return;
            rt.agent.asking.clearRetainingCapacity(); // the session cancels what it holds
            rt.agent.changes +|= 1;
            if (rt.agent.waiting) |w| {
                // The session is still opening: the prompt was not sent, so there is no turn to stop on the agent's side; drop it.
                rt.gpa.free(w);
                rt.agent.waiting = null;
                try addRow(rt, .note, "stopped: cancelled");
                setRunning(rt, false);
                return;
            }
            client.session.cancel();
            client.push();
        },
        .agent_new_thread => {
            if (rt.agent.command.len == 0) return;
            rt.agent.asking.clearRetainingCapacity();
            clearRows(rt);
            if (rt.agent.waiting) |w| {
                rt.gpa.free(w);
                rt.agent.waiting = null;
            }
            if (rt.agent.client) |client| {
                client.deinit();
                rt.agent.client = null;
            }
            setRunning(rt, false);
            rt.agent.changes +|= 1;
        },
        else => unreachable,
    }
}

/// `agent_send` and `agent_new_thread` apply when an agent is configured; `agent_cancel` while a turn is on.
pub fn available(rt: *const Runtime, cmd: core.Command) bool {
    return switch (cmd) {
        .agent_send, .agent_new_thread => rt.agent.command.len > 0,
        .agent_cancel => rt.agent.running,
        .agent_answer => rt.agent.asking.items.len > 0,
        .agent_set_command, .agent_set_model, .agent_connect => true,
        else => false,
    };
}

/// One round, from `Runtime.poll`: nothing when there is no client. Otherwise `client.update()`, then every event is handled in order
/// (see the header for what is answered how): `session_ready` sends the waiting prompt, `agent_text`/`agent_thought` extend the last row
/// of that kind (or add one), `tool_call` adds or replaces the row of that call id (the tool row is "title [status]"), `stopped` adds a
/// note "stopped: <reason>" and ends the turn, `failed` adds a note with the agent's message and ends the turn. When the process is gone
/// (`client.gone`) a note "agent ended" is added once, the turn ends and the client is dropped (the next send starts a new one).
pub fn service(rt: *Runtime) Runtime.Error!void {
    const client = rt.agent.client orelse return;
    client.update();
    while (client.session.takeEvent()) |event| {
        var e = event;
        defer e.deinit(rt.gpa);
        switch (e) {
            .initialized => {
                if (rt.agent.model.len > 0) client.session.model = rt.agent.model;
                if (rt.agent.tools_command.len > 0) client.session.tool_server = rt.agent.tools_command;
                client.session.newSession(rt.root) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {
                        try addNote(rt, "the agent could not open a session: {s}", .{@errorName(err)});
                        setRunning(rt, false);
                        if (rt.agent.waiting) |w| {
                            rt.gpa.free(w);
                            rt.agent.waiting = null;
                        }
                    },
                };
                client.push();
            },
            .session_ready => try sendWaiting(rt, client),
            .session_loaded => {},
            .models => |text| {
                rt.agent.changes +|= 1;
                if (rt.agent.models) |old| rt.gpa.free(old);
                rt.agent.models = try rt.gpa.dupe(u8, text);
            },
            .model_changed => |model| {
                if (rt.agent.current_model) |old| rt.gpa.free(old);
                rt.agent.current_model = try rt.gpa.dupe(u8, model);
                try addNote(rt, "model: {s}", .{model});
            },
            .model_refused => |message| try addNote(rt, "the agent did not change its model: {s}", .{message}),
            .agent_text => |text| try extendRow(rt, .agent, text),
            .agent_thought => |text| try extendRow(rt, .thought, text),
            .user_text => |text| try addRow(rt, .you, text),
            .tool_call => |call| try upsertToolRow(rt, call),
            .plan => {},
            .permission => |key| {
                const title = if (client.session.permission(key)) |p| p.tool.title else "";
                if (rt.agent.ask) {
                    try rt.agent.asking.append(rt.gpa, key);
                    const asked = try std.fmt.allocPrint(rt.gpa, "asks: {s}", .{title});
                    defer rt.gpa.free(asked);
                    try addRow(rt, .note, asked);
                    continue;
                }
                const text = try std.fmt.allocPrint(rt.gpa, "refused: {s}", .{title});
                defer rt.gpa.free(text);
                client.session.refusePermission(key) catch |err| try ignoreAcp(err);
                try addRow(rt, .note, text);
            },
            .read_file => |key| {
                const path = if (client.session.fileRead(key)) |r| r.path else "";
                const content = readText(rt, rt.gpa, path);
                defer if (content) |text| rt.gpa.free(text);
                client.session.answerRead(key, content) catch |err| try ignoreAcp(err);
            },
            .write_file => |key| {
                const path = if (client.session.fileWrite(key)) |w| w.path else "";
                const text = try std.fmt.allocPrint(rt.gpa, "refused writing {s}", .{path});
                defer rt.gpa.free(text);
                client.session.answerWrite(key, false) catch |err| try ignoreAcp(err);
                try addRow(rt, .note, text);
            },
            .stopped => |reason| {
                try addNote(rt, "stopped: {s}", .{@tagName(reason)});
                setRunning(rt, false);
            },
            .failed => |message| {
                try addNote(rt, "{s}", .{message});
                setRunning(rt, false);
            },
        }
    }
    if (client.gone) {
        rt.agent.client = null;
        client.deinit();
        setRunning(rt, false);
        if (rt.agent.waiting) |w| {
            rt.gpa.free(w);
            rt.agent.waiting = null;
        }
        try addNote(rt, "agent ended", .{});
    }
}

/// The person's answer to the oldest question that is still held: the option of the kind asked for, else the closest one (always falls back to once; refusing
/// to the first refusal, else the session's default).
/// `agent_set_command`: the words of `line` are the agent from now on. The running agent and its thread go (a thread belongs to one agent), and so do its models and the
/// model asked for (they are that agent's names).
fn setCommand(rt: *Runtime, line: []const u8) Runtime.Error!void {
    try run(rt, .agent_new_thread); // stops the running one (a no-op with no agent set yet)
    if (!try installCommand(rt, line)) return rt.setNote("no agent command given", .{});
    try rt.setNote("agent: {s}", .{rt.agent.command_text.?});
    saveChoice(rt);
}

/// Makes the words of `line` the command (false when there are none); the model goes with the old agent.
fn installCommand(rt: *Runtime, line: []const u8) Runtime.Error!bool {
    var words: std.ArrayList([]const u8) = .empty;
    errdefer words.deinit(rt.gpa);
    const text = try rt.gpa.dupe(u8, std.mem.trim(u8, line, " \t\r\n"));
    errdefer rt.gpa.free(text);
    var it = std.mem.tokenizeAny(u8, text, " \t\r\n");
    while (it.next()) |w| try words.append(rt.gpa, w);
    if (words.items.len == 0) return false;
    forgetAgent(rt);
    rt.agent.command = words.items;
    rt.agent.command_words = try words.toOwnedSlice(rt.gpa);
    rt.agent.command = rt.agent.command_words.?;
    rt.agent.command_text = text;
    rt.agent.model = "";
    rt.agent.changes +|= 1;
    return true;
}

/// Drops what the last `agent_set_command` owned and what the agent told about itself.
fn forgetAgent(rt: *Runtime) void {
    if (rt.agent.client) |c| {
        c.deinit();
        rt.agent.client = null;
    }
    if (rt.agent.command_text) |t| rt.gpa.free(t);
    if (rt.agent.command_words) |w| rt.gpa.free(w);
    if (rt.agent.model_text) |t| rt.gpa.free(t);
    rt.agent.command_text = null;
    rt.agent.command_words = null;
    rt.agent.model_text = null;
    if (rt.agent.models) |t| rt.gpa.free(t);
    if (rt.agent.current_model) |t| rt.gpa.free(t);
    rt.agent.models = null;
    rt.agent.current_model = null;
}

/// `agent_set_model`: asks the running session for `model`, or keeps it to ask when the session opens.
fn setModel(rt: *Runtime, model: []const u8) Runtime.Error!void {
    const wanted = std.mem.trim(u8, model, " \t\r\n");
    if (wanted.len == 0) return rt.setNote("no model given", .{});
    if (rt.agent.command.len == 0) return rt.setNote("no agent: set LCOD_ACP or pick one with Alt+K i a", .{});
    const owned = try rt.gpa.dupe(u8, wanted);
    if (rt.agent.model_text) |old| rt.gpa.free(old);
    rt.agent.model_text = owned;
    rt.agent.model = owned;
    if (rt.agent.client) |client| {
        client.session.model = owned;
        const asked = client.session.changeModel(owned) catch |err| return ignoreAcp(err);
        if (asked) {
            client.push();
            return; // `model_changed` or `model_refused` says how it went
        }
    }
    try rt.setNote("model {s}: asked when the agent starts", .{owned});
    saveChoice(rt);
}

/// The name of the file the choice is kept in, in the folder of the settings file.
pub const choice_file = "agent.txt";

/// `loadSettings` found the settings file: the choice is kept next to it. Reads it when it is there; what the environment set is not replaced. A file that cannot be read
/// is no error (the agent stays as it was).
pub fn loadChoice(rt: *Runtime) Runtime.Error!void {
    if (rt.agent.choice_path) |old| rt.gpa.free(old);
    rt.agent.choice_path = null;
    const settings = rt.settings_path orelse return;
    const path = try std.fs.path.join(rt.gpa, &.{ std.fs.path.dirname(settings) orelse ".", choice_file });
    rt.agent.choice_path = path;
    const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, path, rt.gpa, .limited(16 * 1024)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    defer rt.gpa.free(bytes);
    var command: ?[]const u8 = null;
    var model: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.startsWith(u8, line, "command ")) command = std.mem.trim(u8, line["command ".len..], " \t");
        if (std.mem.startsWith(u8, line, "model ")) model = std.mem.trim(u8, line["model ".len..], " \t");
    }
    if (!rt.agent.command_from_env) {
        if (command) |c| _ = try installCommand(rt, c);
    }
    if (!rt.agent.model_from_env and rt.agent.command.len > 0) {
        if (model) |m| if (m.len > 0) {
            const owned = try rt.gpa.dupe(u8, m);
            if (rt.agent.model_text) |old| rt.gpa.free(old);
            rt.agent.model_text = owned;
            rt.agent.model = owned;
        };
    }
}

/// Writes the agent and the model chosen, one per line (`command ...`, `model ...`), atomically; a failure is not an error, the choice holds for this run.
fn saveChoice(rt: *Runtime) void {
    const path = rt.agent.choice_path orelse return;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(rt.gpa);
    if (rt.agent.command_text) |c| buf.print(rt.gpa, "command {s}\n", .{c}) catch return;
    if (rt.agent.model_text) |m| buf.print(rt.gpa, "model {s}\n", .{m}) catch return;
    if (std.fs.path.dirname(path)) |folder| std.Io.Dir.cwd().createDirPath(rt.io, folder) catch return;
    var source: Source = .{ .bytes = buf.items };
    atomic_write.write(rt.io, rt.gpa, path, &source) catch {};
}

const Source = struct {
    bytes: []const u8,
    at: usize = 0,

    pub fn next(s: *@This()) anyerror!?[]const u8 {
        if (s.at >= s.bytes.len) return null;
        const chunk = s.bytes[s.at..];
        s.at = s.bytes.len;
        return chunk;
    }
};

/// The models the agent offered, in its order, made in `arena`; empty before a session opened or when the agent lists none.
pub fn models(rt: *const Runtime, arena: std.mem.Allocator) std.mem.Allocator.Error![]core.AgentModel {
    const text = rt.agent.models orelse return &.{};
    var list: std.ArrayList(core.AgentModel) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const tab = std.mem.indexOfScalar(u8, line, '\t') orelse line.len;
        const id = line[0..tab];
        const current = if (rt.agent.current_model) |c| std.mem.eql(u8, c, id) else false;
        try list.append(arena, .{ .id = try arena.dupe(u8, id), .name = try arena.dupe(u8, if (tab < line.len) line[tab + 1 ..] else ""), .current = current });
    }
    return list.items;
}

/// Whether the agent's models are known: `listed`, `none` (a session is open and offered no list), `loading` (the agent is starting or its session opening) or `idle`.
pub fn modelState(rt: *const Runtime) core.AgentModelState {
    if (rt.agent.models != null) return .listed;
    const client = rt.agent.client orelse return .idle;
    return if (client.session.session_id != null) .none else .loading;
}

/// The agent's command line as one string (made in `arena`); empty with no agent.
pub fn commandLine(rt: *const Runtime, arena: std.mem.Allocator) std.mem.Allocator.Error![]const u8 {
    return std.mem.join(arena, " ", rt.agent.command);
}

fn answerOldest(rt: *Runtime, answer: core.AgentAnswer) Runtime.Error!void {
    const client = rt.agent.client orelse return;
    while (rt.agent.asking.items.len > 0) {
        const key = rt.agent.asking.orderedRemove(0);
        const p = client.session.permission(key) orelse continue; // gone (the turn was cancelled)
        const want: [2]acp.session.OptionKind = switch (answer) {
            .allow => .{ .allow_once, .allow_always },
            .allow_always => .{ .allow_always, .allow_once },
            .deny => .{ .reject_once, .reject_always },
        };
        var chosen: ?[]const u8 = null;
        for (want) |kind| {
            for (p.options) |o| {
                if (o.kind == kind) {
                    chosen = o.id;
                    break;
                }
            }
            if (chosen != null) break;
        }
        const title = try rt.gpa.dupe(u8, p.tool.title);
        defer rt.gpa.free(title);
        if (chosen) |id| {
            client.session.answerPermission(key, .{ .select = id }) catch |err| try ignoreAcp(err);
        } else {
            client.session.refusePermission(key) catch |err| try ignoreAcp(err);
        }
        const said = switch (answer) {
            .allow => "allowed",
            .allow_always => "allowed for the session",
            .deny => "refused",
        };
        try addNote(rt, "{s}: {s}", .{ said, title });
        client.push();
        return;
    }
}

/// The most lines of context kept round a change, and of the changed lines shown (the rest is counted).
const ask_context = 3;
const ask_max_changed = 200;

/// What a permission request is about as diff lines (`Panel.ask_diff`): each file change as its changed lines with a few lines of context (the agent may send the
/// whole file as old and new text: only what differs is shown), or, for a call with no change, its title and text (a command). Made in `arena`; empty when there is nothing.
pub fn askDiffText(arena: std.mem.Allocator, tool: acp.session.ToolCall) std.mem.Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (tool.diffs.len == 0) {
        if (tool.command.len == 0 and tool.text.len == 0) return "";
        try out.print(arena, "@ {s}\n", .{tool.title});
        var n: usize = 0;
        var cmd = std.mem.splitScalar(u8, tool.command, '\n');
        while (tool.command.len > 0) {
            const line = cmd.next() orelse break;
            if (n >= ask_max_changed) {
                try out.appendSlice(arena, "@ the rest is not shown\n");
                return out.items;
            }
            try out.print(arena, "{s} {s}\n", .{ if (n == 0) "$" else ">", line });
            n += 1;
        }
        var lines = std.mem.splitScalar(u8, tool.text, '\n');
        if (tool.text.len == 0) return out.items;
        n = 0;
        while (lines.next()) |line| : (n += 1) {
            if (n >= ask_max_changed) {
                try out.appendSlice(arena, "@ the rest is not shown\n");
                break;
            }
            try out.print(arena, " {s}\n", .{line});
        }
        return out.items;
    }
    for (tool.diffs) |d| {
        try out.print(arena, "@ {s}{s}\n", .{ d.path, if (d.old_text == null) " (new file)" else "" });
        const old = d.old_text orelse "";
        var a: std.ArrayList([]const u8) = .empty;
        var b: std.ArrayList([]const u8) = .empty;
        var ia = std.mem.splitScalar(u8, old, '\n');
        while (ia.next()) |l| try a.append(arena, l);
        var ib = std.mem.splitScalar(u8, d.new_text, '\n');
        while (ib.next()) |l| try b.append(arena, l);
        var head: usize = 0;
        while (head < a.items.len and head < b.items.len and std.mem.eql(u8, a.items[head], b.items[head])) head += 1;
        var tail: usize = 0;
        while (tail < a.items.len - head and tail < b.items.len - head and std.mem.eql(u8, a.items[a.items.len - 1 - tail], b.items[b.items.len - 1 - tail])) tail += 1;
        const first = head -| ask_context;
        try out.print(arena, "@@ line {d}\n", .{first + 1});
        for (a.items[first..head]) |l| try out.print(arena, " {s}\n", .{l});
        try askSide(&out, arena, '-', a.items[head .. a.items.len - tail]);
        try askSide(&out, arena, '+', b.items[head .. b.items.len - tail]);
        const after = @min(ask_context, tail);
        for (a.items[a.items.len - tail ..][0..after]) |l| try out.print(arena, " {s}\n", .{l});
    }
    return out.items;
}

fn askSide(out: *std.ArrayList(u8), arena: std.mem.Allocator, sign: u8, lines: []const []const u8) std.mem.Allocator.Error!void {
    for (lines, 0..) |l, i| {
        if (i >= ask_max_changed) {
            try out.print(arena, "@ {d} more lines not shown\n", .{lines.len - i});
            return;
        }
        try out.append(arena, sign);
        for (l) |c| switch (c) {
            '\r' => {},
            '\t' => try out.appendSlice(arena, "    "),
            else => try out.append(arena, c),
        };
        try out.append(arena, '\n');
    }
}

/// The thread as rows in `arena`, with the flags a host needs.
pub fn panel(rt: *const Runtime, arena: std.mem.Allocator) std.mem.Allocator.Error!panel_mod.Panel {
    const rows = try arena.alloc(Row, rt.agent.rows.items.len);
    for (rt.agent.rows.items, rows) |r, *out| out.* = .{ .kind = r.kind, .text = try arena.dupe(u8, r.text) };
    var asking: []const u8 = "";
    var ask_diff: []const u8 = "";
    if (rt.agent.client) |client| {
        for (rt.agent.asking.items) |key| {
            const p = client.session.permission(key) orelse continue;
            asking = try std.fmt.allocPrint(arena, "allow {s}{s}{s}? y yes, a always, n no", .{ if (p.tool.kind == .other) "" else @tagName(p.tool.kind), if (p.tool.kind == .other) "" else ": ", if (p.tool.title.len > 0) p.tool.title else "this" });
            ask_diff = try askDiffText(arena, p.tool);
            break;
        }
    }
    return .{ .configured = rt.agent.command.len > 0, .running = rt.agent.running, .rows = rows, .asking = asking, .ask_diff = ask_diff };
}

/// A number that moves whenever `panel` would answer differently (`State.changes`).
pub fn version(rt: *const Runtime) u64 {
    return rt.agent.changes;
}

/// Fills `out` with the descriptors of the agent's pipes, so a host sleeps until it says something. Returns how many (none with no client).
pub fn watchFds(rt: *const Runtime, out: []i32) usize {
    const c = rt.agent.client orelse return 0;
    var two: [2]i32 = undefined;
    var n: usize = 0;
    for (c.watchFds(&two)) |fd| {
        if (n == out.len) break;
        out[n] = fd;
        n += 1;
    }
    return n;
}

/// The text an agent may read at `path` (absolute, or relative to the workspace root): the open buffer's text when a buffer has that
/// path, else the file's, but only when the path is inside the root once `..` and `.` are resolved. null: outside the root, or no such file.
/// The result is allocated in `arena`.
pub fn readText(rt: *Runtime, arena: std.mem.Allocator, path: []const u8) ?[]const u8 {
    const resolved = std.fs.path.resolveAlloc(arena, &.{ rt.root, path }) catch return null;
    defer arena.free(resolved);
    if (!insideRoot(rt.root, resolved)) return null;
    if (rt.ws.findByPath(resolved)) |id| {
        const ed = rt.ws.bufferOf(id) orelse return null;
        return ed.text().toOwned(arena) catch null;
    }
    return std.Io.Dir.cwd().readFileAlloc(rt.io, resolved, arena, .limited(max_read_bytes)) catch null;
}

/// Whether `path` is the root itself or is under it, with a separator at the boundary (`/work` does not contain `/workshop`).
fn insideRoot(root: []const u8, path: []const u8) bool {
    if (!std.mem.startsWith(u8, path, root)) return false;
    if (path.len == root.len) return true;
    if (root.len > 0 and std.fs.path.isSep(root[root.len - 1])) return true;
    return std.fs.path.isSep(path[root.len]);
}

/// Starts the agent process when there is none, queues `initialize` and sends it. null, with a note row, when it cannot be started
/// (a missing program is not an error the user sees: the editor keeps working).
fn startClient(rt: *Runtime) Runtime.Error!?*acp.Client {
    if (rt.agent.client) |client| return client;
    const client = acp.Client.start(rt.gpa, rt.io, rt.agent.command, rt.root, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try addNote(rt, "the agent could not be started: {s}", .{@errorName(err)});
            return null;
        },
    };
    client.session.begin(.{ .write_files = false }) catch |err| {
        client.deinit();
        if (err == error.OutOfMemory) return error.OutOfMemory;
        try addNote(rt, "the agent could not be started: {s}", .{@errorName(err)});
        return null;
    };
    rt.agent.client = client;
    addRow(rt, .note, "agent started") catch |err| {
        client.deinit();
        rt.agent.client = null;
        return err;
    };
    client.push();
    return client;
}

/// Sends the prompt text waiting for a session, and pushes it out. A prompt the session refuses ends the turn with a note.
fn sendWaiting(rt: *Runtime, client: *acp.Client) Runtime.Error!void {
    const text = rt.agent.waiting orelse return;
    rt.agent.waiting = null;
    defer rt.gpa.free(text);
    sendPrompt(rt, client, text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try addNote(rt, "the agent did not take the message: {s}", .{@errorName(err)});
            setRunning(rt, false);
            return;
        },
    };
    client.push();
}

/// Sends the context text, then what the person typed, as two text blocks of one prompt. The context lives in an arena that is gone once
/// the prompt is queued.
fn sendPrompt(rt: *Runtime, client: *acp.Client, text: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(rt.gpa);
    defer arena.deinit();
    const context = try contextText(rt, arena.allocator());
    try client.session.prompt(&.{ .{ .text = context }, .{ .text = text } });
}

/// Keeps the text of a message sent before the session was ready; a second one is joined to it with a new line.
fn queueWaiting(rt: *Runtime, text: []const u8) Runtime.Error!void {
    if (rt.agent.waiting) |old| {
        const joined = try std.fmt.allocPrint(rt.gpa, "{s}\n{s}", .{ old, text });
        rt.gpa.free(old);
        rt.agent.waiting = joined;
        return;
    }
    rt.agent.waiting = try rt.gpa.dupe(u8, text);
}

/// Records that a turn started or ended. A no-op when the flag is already what it should be.
fn setRunning(rt: *Runtime, running: bool) void {
    if (rt.agent.running == running) return;
    rt.agent.running = running;
    rt.agent.changes +|= 1;
}

/// Adds a note row, formatted.
fn addNote(rt: *Runtime, comptime fmt: []const u8, args: anytype) Runtime.Error!void {
    const text = try std.fmt.allocPrint(rt.gpa, fmt, args);
    defer rt.gpa.free(text);
    try addRow(rt, .note, text);
}

/// Adds a row (the text is copied and cut to `agent_panel.max_row_bytes`) and drops the oldest rows past `agent_panel.max_rows`.
fn addRow(rt: *Runtime, kind: RowKind, text: []const u8) Runtime.Error!void {
    try appendRow(rt, kind, text);
    try trimRows(rt);
}

/// Adds a row without trimming: the caller has kept the limits or is about to.
fn appendRow(rt: *Runtime, kind: RowKind, text: []const u8) Runtime.Error!void {
    const copy = try limitedText(rt.gpa, text);
    errdefer rt.gpa.free(copy);
    try rt.agent.rows.append(rt.gpa, .{ .kind = kind, .text = copy });
    errdefer _ = rt.agent.rows.pop();
    try rt.agent.row_ids.append(rt.gpa, null);
    rt.agent.changes +|= 1;
}

/// Extends the last row when it is of `kind` (consecutive chunks are one row), else adds a row. The result is cut like any row.
fn extendRow(rt: *Runtime, kind: RowKind, chunk: []const u8) Runtime.Error!void {
    if (chunk.len == 0) return;
    if (rt.agent.rows.items.len > 0) {
        const last = &rt.agent.rows.items[rt.agent.rows.items.len - 1];
        if (last.kind == kind) {
            const joined = try joinedLimited(rt.gpa, last.text, chunk);
            if (std.mem.eql(u8, joined, last.text)) {
                rt.gpa.free(joined);
                return;
            }
            rt.gpa.free(last.text);
            last.text = joined;
            rt.agent.changes +|= 1;
            return;
        }
    }
    try addRow(rt, kind, chunk);
}

/// Adds or replaces the row of a tool call: one row per call id, the text "title [status]" (the call's latest state).
fn upsertToolRow(rt: *Runtime, call: acp.session.ToolCall) Runtime.Error!void {
    const text = try std.fmt.allocPrint(rt.gpa, "{s} [{s}]", .{ call.title, @tagName(call.status) });
    defer rt.gpa.free(text);
    for (rt.agent.rows.items, rt.agent.row_ids.items) |*row, id| {
        const have = id orelse continue;
        if (!std.mem.eql(u8, have, call.id)) continue;
        const copy = try limitedText(rt.gpa, text);
        if (std.mem.eql(u8, copy, row.text)) {
            rt.gpa.free(copy);
            return;
        }
        rt.gpa.free(row.text);
        row.text = copy;
        rt.agent.changes +|= 1;
        return;
    }
    const owned_id = try rt.gpa.dupe(u8, call.id);
    errdefer rt.gpa.free(owned_id);
    const copy = try limitedText(rt.gpa, text);
    errdefer rt.gpa.free(copy);
    try rt.agent.rows.append(rt.gpa, .{ .kind = .tool, .text = copy });
    errdefer _ = rt.agent.rows.pop();
    try rt.agent.row_ids.append(rt.gpa, owned_id);
    rt.agent.changes +|= 1;
    try trimRows(rt);
}

/// Drops the oldest rows past the limit, then says how many went in one note row.
fn trimRows(rt: *Runtime) Runtime.Error!void {
    const max = panel_mod.max_rows;
    if (rt.agent.rows.items.len <= max) return;
    if (max == 0) {
        dropOldest(rt, rt.agent.rows.items.len);
        return;
    }
    const dropped = rt.agent.rows.items.len - max + 1; // one place is left for the note
    dropOldest(rt, dropped);
    const note = try std.fmt.allocPrint(rt.gpa, "dropped {d} older rows", .{dropped});
    defer rt.gpa.free(note);
    try appendRow(rt, .note, note);
}

fn dropOldest(rt: *Runtime, count: usize) void {
    var n = @min(count, rt.agent.rows.items.len);
    while (n > 0) : (n -= 1) {
        const row = rt.agent.rows.orderedRemove(0);
        rt.gpa.free(row.text);
        const id = rt.agent.row_ids.orderedRemove(0);
        if (id) |owned| rt.gpa.free(owned);
    }
}

fn clearRows(rt: *Runtime) void {
    for (rt.agent.rows.items) |row| rt.gpa.free(row.text);
    rt.agent.rows.clearRetainingCapacity();
    for (rt.agent.row_ids.items) |id| if (id) |owned| rt.gpa.free(owned);
    rt.agent.row_ids.clearRetainingCapacity();
}

/// A copy of `text`, cut to `agent_panel.max_row_bytes` with "…" at the end when it is longer.
fn limitedText(gpa: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]u8 {
    const max = panel_mod.max_row_bytes;
    if (text.len <= max) return gpa.dupe(u8, text);
    const marker = "…";
    if (max <= marker.len) return gpa.dupe(u8, text[0..max]);
    const keep = max - marker.len;
    const out = try gpa.alloc(u8, max);
    @memcpy(out[0..keep], text[0..keep]);
    @memcpy(out[keep..], marker);
    return out;
}

/// `a` followed by `b`, cut to `agent_panel.max_row_bytes` with "…" at the end when it is longer.
fn joinedLimited(gpa: std.mem.Allocator, a: []const u8, b: []const u8) std.mem.Allocator.Error![]u8 {
    const total = a.len + b.len;
    const max = panel_mod.max_row_bytes;
    if (total <= max) {
        const out = try gpa.alloc(u8, total);
        @memcpy(out[0..a.len], a);
        @memcpy(out[a.len..], b);
        return out;
    }
    const marker = "…";
    if (max <= marker.len) {
        const out = try gpa.alloc(u8, max);
        const from_a = @min(max, a.len);
        @memcpy(out[0..from_a], a[0..from_a]);
        const from_b = @min(max - from_a, b.len);
        @memcpy(out[from_a .. from_a + from_b], b[0..from_b]);
        return out;
    }
    const keep = max - marker.len;
    const out = try gpa.alloc(u8, max);
    const from_a = @min(keep, a.len);
    @memcpy(out[0..from_a], a[0..from_a]);
    const from_b = @min(keep - from_a, b.len);
    @memcpy(out[from_a .. from_a + from_b], b[0..from_b]);
    @memcpy(out[keep..], marker);
    return out;
}

/// A protocol failure that is not out of memory is not an error the user sees: the session is dead or the request is gone.
fn ignoreAcp(err: anyerror) Runtime.Error!void {
    if (err == error.OutOfMemory) return error.OutOfMemory;
}

/// What the agent is told about the editor with each message, as one text made in `arena` (the thread does not show it): one line. What is open, the
/// caret and the selection are not pushed, because the agent pulls them when it needs them (`docs/design-agents.md`): with the `lcod` tool server the line says
/// the tools exist, without it the line says how to read a buffer's unsaved text.
///
///     Editor context (lcod). Workspace root: <root>. <how to see the editor>
pub fn contextText(rt: *Runtime, arena: std.mem.Allocator) std.mem.Allocator.Error![]const u8 {
    if (rt.agent.tools_command.len > 0) {
        return std.fmt.allocPrint(arena, "Editor context (lcod). Workspace root: {s}. The user's editor is reachable through the `lcod` MCP tools (list_buffers, read_buffer with unsaved text, " ++
            "get_selection, get_marks, get_diagnostics, get_changes, propose_edit, add_mark): use them to see what is open or selected instead of guessing.\n", .{rt.root});
    }
    return std.fmt.allocPrint(arena, "Editor context (lcod). Workspace root: {s}. To see a buffer's text, including unsaved changes, read its path with fs/read_text_file.\n", .{rt.root});
}
