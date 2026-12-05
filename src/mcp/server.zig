//! The MCP side of `lcod-mcp`: JSON-RPC 2.0 messages in, one JSON line out, tools that ask a running lcod editor (`lcod --listen`, `docs/design-listen.md`) through a `Backend`.
//! It is a value with no I/O of its own: `handle` takes a line and returns the answer, so tests drive it with a fake backend and `main.zig` with a socket.
//!
//! What it speaks of MCP: `initialize` (the client's protocol version is answered when it is one this knows), the `notifications/*` (no answer), `ping`, `tools/list` and
//! `tools/call`. A tool that cannot do its work (no editor running, a refusal, an answer that does not read) answers with `isError` and a sentence an agent can act on; a
//! request that is not MCP (bad JSON, an unknown method or tool, arguments of the wrong type) is a JSON-RPC error. Every tool is read-only: the editor grants nothing more.
const std = @import("std");
const protocol = @import("protocol");
const convert = @import("convert.zig");

const mp = protocol.msgpack;

/// The protocol versions this answers to, newest first. A client that asks for another is answered with the newest, and decides whether it can live with it.
pub const protocol_versions = [_][]const u8{ "2025-06-18", "2025-03-26", "2024-11-05" };

/// What the server asks of the editor. `call` sends one op (the MessagePack map `payload`) and returns the answer's MessagePack (owned by the caller); on failure `why` says
/// in a sentence what went wrong. `client` is told the name the MCP client gave, for the editor's list of who is attached.
pub const Backend = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, gpa: std.mem.Allocator, op: []const u8, payload: []const u8) anyerror![]u8,
    why: *const fn (ctx: *anyopaque) []const u8,
    client: *const fn (ctx: *anyopaque, name: []const u8) void,
    /// The project directories the MCP client works in (`roots.zig`), when it says so: the editor to use is the one for them.
    roots: *const fn (ctx: *anyopaque, paths: []const []const u8) void,
    /// The `project` argument of the tool call about to run (null when it had none): the directory whose editor is wanted, as the agent says it. Told before every call.
    project: *const fn (ctx: *anyopaque, project: ?[]const u8) void,
};

/// How the server asks the MCP client for its roots (a request to the client, answered on the same pipes: the program that owns them does it). Returns the paths, owned by the
/// caller; an error when the client does not answer, which only means the working directory is used.
pub const RootsHook = struct {
    ctx: *anyopaque,
    ask: *const fn (ctx: *anyopaque, gpa: std.mem.Allocator) anyerror![][]u8,
};

const Kind = enum { workspace, buffers, read, selections, diagnostics, marks, changes, mark, unmark, mark_status, propose, proposals, withdraw, events };

const Tool = struct {
    name: []const u8,
    op: []const u8,
    kind: Kind,
    description: []const u8,
    /// The JSON Schema of the arguments, as JSON text.
    schema: []const u8,
};

/// Every tool takes this one: where the client cannot say which project it works in (OpenCode starts MCP servers in /tmp, whichever project the session is in), the agent can.
const project_argument = "\"project\":{\"type\":\"string\",\"description\":\"The project directory (absolute path) whose editor to use. Only needed when a tool says no editor works " ++
    "in your directory: then give your own working directory (the answer lists the editors that are running).\"}";

const no_arguments = "{\"type\":\"object\",\"properties\":{" ++ project_argument ++ "},\"additionalProperties\":false}";

const buffer_arguments =
    "\"path\":{\"type\":\"string\",\"description\":\"The buffer's file, as list_buffers shows it (relative to the project root).\"}," ++
    "\"buffer\":{\"type\":\"integer\",\"minimum\":0,\"description\":\"The buffer's id, from list_buffers. Instead of path.\"}";

pub const tools = [_]Tool{
    .{
        .name = "get_workspace",
        .op = "workspace",
        .kind = .workspace,
        .description = "The project root of the running lcod editor, and who is attached to it.",
        .schema = no_arguments,
    },
    .{
        .name = "list_buffers",
        .op = "buffers",
        .kind = .buffers,
        .description = "The buffers open in the running lcod editor: id, path (relative to the project root), whether it has unsaved changes, its text version, size, " ++
            "whether it is the one the user is in. Files outside the project root and files that keep secrets (.env, *.pem, *.key, id_rsa) are not shown at all. " ++
            "Unsaved text is what read_buffer returns, not what is on disk.",
        .schema = no_arguments,
    },
    .{
        .name = "read_buffer",
        .op = "read",
        .kind = .read,
        .description = "Reads a buffer's text exactly as the editor holds it, with unsaved changes. Name it by path or buffer id; with neither, the buffer the user is in. " ++
            "Reads the whole buffer up to a limit, or lines (from_line, line_count; 0-based) or bytes (from_byte, byte_count). The answer gives the version, " ++
            "the range read, whether it was cut at the limit (read again from to_byte), and whether text that is not UTF-8 was replaced.",
        .schema = "{\"type\":\"object\",\"properties\":{" ++ project_argument ++ "," ++ buffer_arguments ++
            ",\"from_line\":{\"type\":\"integer\",\"minimum\":0},\"line_count\":{\"type\":\"integer\",\"minimum\":0}" ++
            ",\"from_byte\":{\"type\":\"integer\",\"minimum\":0},\"byte_count\":{\"type\":\"integer\",\"minimum\":0}},\"additionalProperties\":false}",
    },
    .{
        .name = "get_selection",
        .op = "selections",
        .kind = .selections,
        .description = "What the user has selected: in the pane that has the focus, or, with a buffer (path or id), in a pane that shows it (the answer says which pane and whether it " ++
            "has the focus). The selections are byte offsets, and the selected text is the primary one's. A buffer that no pane shows has no selection.",
        .schema = "{\"type\":\"object\",\"properties\":{" ++ project_argument ++ "," ++ buffer_arguments ++ "},\"additionalProperties\":false}",
    },
    .{
        .name = "get_diagnostics",
        .op = "diagnostics",
        .kind = .diagnostics,
        .description = "What the language server says about the open buffers (all of them, or one by path or buffer id): severity, range and message, with positions as " ++
            "line, column and byte offset (columns are bytes).",
        .schema = "{\"type\":\"object\",\"properties\":{" ++ project_argument ++ "," ++ buffer_arguments ++
            ",\"min_severity\":{\"type\":\"string\",\"enum\":[\"error\",\"warning\",\"info\",\"hint\"]},\"limit\":{\"type\":\"integer\",\"minimum\":0}},\"additionalProperties\":false}",
    },
    .{
        .name = "get_marks",
        .op = "marks",
        .kind = .marks,
        .description = "The marks the user put on lines of the project (a place to come back to, with an optional note): path, 1-based line, the note and the text of the line. " ++
            "They are the user's way of pointing at code: read them when asked to look at what was marked.",
        .schema = "{\"type\":\"object\",\"properties\":{" ++ project_argument ++ "},\"additionalProperties\":false}",
    },
    .{
        .name = "get_changes",
        .op = "changes",
        .kind = .changes,
        .description = "What differs from the last commit: the branch, the changed files with their status (modified, added, deleted, renamed, untracked, conflicted), and for open " ++
            "buffers the runs of added, modified or removed lines (1-based). Read it to see what the user has been changing; read_buffer gives the text.",
        .schema = no_arguments,
    },
    .{
        .name = "add_mark",
        .op = "mark",
        .kind = .mark,
        .description = "Put a mark of yours on a line, with a note: a finding, a question, a todo or a change you suggest. The user sees it in the gutter and in their list of marks, " ++
            "labelled as yours. A line that already has a mark (yours or the user's) is refused. Notes are short: anything longer belongs in your answer.",
        .schema = "{\"type\":\"object\",\"properties\":{" ++ project_argument ++
            ",\"path\":{\"type\":\"string\",\"description\":\"The file, relative to the project root.\"}" ++
            ",\"line\":{\"type\":\"integer\",\"minimum\":1,\"description\":\"1-based.\"}" ++
            ",\"note\":{\"type\":\"string\"}" ++
            ",\"kind\":{\"type\":\"string\",\"enum\":[\"todo\",\"finding\",\"question\",\"change\",\"warning\"]}},\"required\":[\"path\",\"line\"],\"additionalProperties\":false}",
    },
    .{
        .name = "remove_mark",
        .op = "unmark",
        .kind = .unmark,
        .description = "Take off a mark of yours. The user's marks, and other agents', are not yours to remove.",
        .schema = "{\"type\":\"object\",\"properties\":{" ++ project_argument ++
            ",\"path\":{\"type\":\"string\"},\"line\":{\"type\":\"integer\",\"minimum\":1}},\"required\":[\"path\",\"line\"],\"additionalProperties\":false}",
    },
    .{
        .name = "set_mark_status",
        .op = "mark_status",
        .kind = .mark_status,
        .description = "Change the status of a mark of yours: open (still to look at), resolved when done, dismissed when it no longer applies. The user's marks, and " ++
            "other agents', are not yours to change.",
        .schema = "{\"type\":\"object\",\"properties\":{" ++ project_argument ++
            ",\"path\":{\"type\":\"string\"},\"line\":{\"type\":\"integer\",\"minimum\":1}" ++
            ",\"status\":{\"type\":\"string\",\"enum\":[\"open\",\"resolved\",\"dismissed\"]}},\"required\":[\"path\",\"line\",\"status\"],\"additionalProperties\":false}",
    },
    .{
        .name = "propose_edit",
        .op = "propose",
        .kind = .propose,
        .description = "Propose a change to an open buffer. Nothing is changed: the user sees the proposal in the editor and accepts or rejects it. Each edit replaces `old`, text that " ++
            "occurs exactly once in the buffer as it is now, with `new`; edits must not overlap. A text that is missing or ambiguous is refused: read the buffer again and give more " ++
            "context. Use list_proposals to see what became of it.",
        .schema = "{\"type\":\"object\",\"properties\":{" ++ project_argument ++ "," ++ buffer_arguments ++
            ",\"summary\":{\"type\":\"string\",\"description\":\"Why, in a sentence: shown with the proposal.\"}" ++
            ",\"edits\":{\"type\":\"array\",\"minItems\":1,\"items\":{\"type\":\"object\",\"properties\":{\"old\":{\"type\":\"string\"},\"new\":{\"type\":\"string\"}}," ++
            "\"required\":[\"old\",\"new\"],\"additionalProperties\":false}}},\"required\":[\"edits\"],\"additionalProperties\":false}",
    },
    .{
        .name = "list_proposals",
        .op = "proposals",
        .kind = .proposals,
        .description = "Your proposals and what became of each: pending, accepted, rejected, withdrawn or stale (the text moved under it).",
        .schema = "{\"type\":\"object\",\"properties\":{" ++ project_argument ++ ",\"state\":{\"type\":\"string\",\"enum\":[\"pending\",\"accepted\",\"rejected\",\"withdrawn\",\"stale\"]}}," ++
            "\"additionalProperties\":false}",
    },
    .{
        .name = "withdraw_proposal",
        .op = "withdraw",
        .kind = .withdraw,
        .description = "Take back one of your proposals that is still pending.",
        .schema = "{\"type\":\"object\",\"properties\":{" ++ project_argument ++ ",\"proposal\":{\"type\":\"integer\",\"minimum\":0}},\"required\":[\"proposal\"],\"additionalProperties\":false}",
    },
    .{
        .name = "get_events",
        .op = "events",
        .kind = .events,
        .description = "What happened in the editor since an event number: buffers opened, closed, changed or saved, new diagnostics, and `marks_changed` when a mark was added, " ++
            "changed or removed (read get_marks again). Pass the `next` of the last answer as since (0 for everything held). `dropped` true means events were lost: read again what " ++
            "you care about.",
        .schema = "{\"type\":\"object\",\"properties\":{" ++ project_argument ++ ",\"since\":{\"type\":\"integer\",\"minimum\":0}},\"additionalProperties\":false}",
    },
};

/// What a tool call may carry: every argument of every tool; a tool reads the ones it knows and the others are ignored.
const Args = struct {
    project: ?[]const u8 = null,
    path: ?[]const u8 = null,
    buffer: ?u64 = null,
    from_line: ?u64 = null,
    line_count: ?u64 = null,
    from_byte: ?u64 = null,
    byte_count: ?u64 = null,
    min_severity: ?[]const u8 = null,
    limit: ?u64 = null,
    since: ?u64 = null,
    summary: ?[]const u8 = null,
    edits: ?[]const EditArg = null,
    state: ?[]const u8 = null,
    proposal: ?u64 = null,
    line: ?u64 = null,
    note: ?[]const u8 = null,
    kind: ?[]const u8 = null,
    status: ?[]const u8 = null,
};

const EditArg = struct { old: []const u8, new: []const u8 };

const Envelope = struct {
    jsonrpc: ?[]const u8 = null,
    id: ?std.json.Value = null,
    method: ?[]const u8 = null,
    params: ?std.json.Value = null,
};

const Call = struct {
    name: ?[]const u8 = null,
    arguments: ?std.json.Value = null,
};

const Init = struct {
    protocolVersion: ?[]const u8 = null,
    clientInfo: ?struct { name: ?[]const u8 = null } = null,
    capabilities: ?struct { roots: ?std.json.Value = null } = null,
};

/// JSON-RPC's error codes.
const parse_error = -32700;
const invalid_request = -32600;
const method_not_found = -32601;
const invalid_params = -32602;

pub const Server = struct {
    gpa: std.mem.Allocator,
    backend: Backend,
    version: []const u8,
    /// Set by the program that owns the pipes; without it roots are never asked for.
    roots_hook: ?RootsHook = null,
    /// The client said it can list its roots.
    client_roots: bool = false,
    /// They have been asked for, and the answer (or its absence) stands until the client says they changed.
    roots_asked: bool = false,

    pub const Error = std.mem.Allocator.Error || mp.WriteError;

    /// One line of input (no newline) and what to write back (one line, no newline), or null when nothing is owed: a notification. The caller frees it.
    pub fn handle(s: *Server, line: []const u8) Error!?[]u8 {
        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        if (trimmed.len == 0) return null;
        if (trimmed[0] == '[') return try s.failure(null, invalid_request, "batches are not part of the protocol version this speaks");
        var parsed = std.json.parseFromSlice(Envelope, s.gpa, trimmed, .{ .ignore_unknown_fields = true }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return try s.failure(null, parse_error, "that is not JSON-RPC"),
        };
        defer parsed.deinit();
        const env = parsed.value;
        const method = env.method orelse return if (env.id != null) try s.failure(env.id, invalid_request, "no method") else null;

        if (std.mem.eql(u8, method, "initialize")) return try s.initialize(env);
        if (std.mem.eql(u8, method, "notifications/roots/list_changed")) {
            s.roots_asked = false; // asked again at the next tool call
            return null;
        }
        if (std.mem.startsWith(u8, method, "notifications/")) return null;
        if (std.mem.eql(u8, method, "ping")) return if (env.id) |id| try s.success(id, "{}") else null;
        if (std.mem.eql(u8, method, "tools/list")) return if (env.id) |id| try s.toolList(id) else null;
        if (std.mem.eql(u8, method, "tools/call")) return if (env.id) |id| try s.toolCall(id, env.params) else null;
        // an unknown notification is ignored; an unknown request is answered
        return if (env.id) |id| try s.failure(id, method_not_found, "no such method") else null;
    }

    // ---- answers ----

    fn success(s: *Server, id: std.json.Value, result_json: []const u8) Error![]u8 {
        const id_json = try std.json.Stringify.valueAlloc(s.gpa, id, .{});
        defer s.gpa.free(id_json);
        return std.fmt.allocPrint(s.gpa, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{s}}}", .{ id_json, result_json });
    }

    fn failure(s: *Server, id: ?std.json.Value, code: i32, message: []const u8) Error![]u8 {
        const id_json = if (id) |v| try std.json.Stringify.valueAlloc(s.gpa, v, .{}) else try s.gpa.dupe(u8, "null");
        defer s.gpa.free(id_json);
        const message_json = try std.json.Stringify.valueAlloc(s.gpa, message, .{});
        defer s.gpa.free(message_json);
        return std.fmt.allocPrint(s.gpa, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":{d},\"message\":{s}}}}}", .{ id_json, code, message_json });
    }

    fn initialize(s: *Server, env: Envelope) Error![]u8 {
        const id = env.id orelse return try s.failure(null, invalid_request, "initialize is a request");
        var asked: []const u8 = protocol_versions[0];
        var name: []const u8 = "mcp";
        var keep: ?std.json.Parsed(Init) = null;
        defer if (keep) |*k| k.deinit();
        if (env.params) |p| {
            if (std.json.parseFromValue(Init, s.gpa, p, .{ .ignore_unknown_fields = true })) |init| {
                keep = init;
                if (init.value.protocolVersion) |v| {
                    for (protocol_versions) |known| {
                        if (std.mem.eql(u8, known, v)) asked = known;
                    }
                }
                if (init.value.clientInfo) |info| if (info.name) |n| {
                    if (n.len > 0) name = n;
                };
                s.client_roots = if (init.value.capabilities) |c| c.roots != null else false;
                s.roots_asked = false;
            } else |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            }
        }
        s.backend.client(s.backend.ctx, name);
        const version_json = try std.json.Stringify.valueAlloc(s.gpa, s.version, .{});
        defer s.gpa.free(version_json);
        const result = try std.fmt.allocPrint(
            s.gpa,
            "{{\"protocolVersion\":\"{s}\",\"capabilities\":{{\"tools\":{{\"listChanged\":false}}}}," ++
                "\"serverInfo\":{{\"name\":\"lcod\",\"version\":{s}}}," ++
                "\"instructions\":\"Access to a running lcod editor (started with lcod --listen): its open buffers with unsaved text, the user's selection, the user's marks and the language server's diagnostics, all read-only. Nothing here edits a buffer: propose_edit makes a proposal that the user accepts or rejects in the editor. If a tool says no editor works in your directory, call it again with project set to your project directory.\"}}",
            .{ asked, version_json },
        );
        defer s.gpa.free(result);
        return s.success(id, result);
    }

    fn toolList(s: *Server, id: std.json.Value) Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(s.gpa);
        try out.appendSlice(s.gpa, "{\"tools\":[");
        for (tools, 0..) |t, i| {
            if (i > 0) try out.append(s.gpa, ',');
            const name = try std.json.Stringify.valueAlloc(s.gpa, t.name, .{});
            defer s.gpa.free(name);
            const description = try std.json.Stringify.valueAlloc(s.gpa, t.description, .{});
            defer s.gpa.free(description);
            const entry = try std.fmt.allocPrint(s.gpa, "{{\"name\":{s},\"description\":{s},\"inputSchema\":{s}}}", .{ name, description, t.schema });
            defer s.gpa.free(entry);
            try out.appendSlice(s.gpa, entry);
        }
        try out.appendSlice(s.gpa, "]}");
        return s.success(id, out.items);
    }

    // ---- tools ----

    fn toolCall(s: *Server, id: std.json.Value, params: ?std.json.Value) Error![]u8 {
        const p = params orelse return try s.failure(id, invalid_params, "tools/call needs params");
        var call = std.json.parseFromValue(Call, s.gpa, p, .{ .ignore_unknown_fields = true }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return try s.failure(id, invalid_params, "params must be {name, arguments}"),
        };
        defer call.deinit();
        const name = call.value.name orelse return try s.failure(id, invalid_params, "no tool name");
        var tool: ?Tool = null;
        for (tools) |t| {
            if (std.mem.eql(u8, t.name, name)) tool = t;
        }
        const chosen = tool orelse return try s.failure(id, invalid_params, "no such tool");
        var args_parsed: ?std.json.Parsed(Args) = null;
        defer if (args_parsed) |*a| a.deinit();
        if (call.value.arguments) |a| {
            args_parsed = std.json.parseFromValue(Args, s.gpa, a, .{ .ignore_unknown_fields = true }) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return try s.failure(id, invalid_params, "an argument has the wrong type"),
            };
        }
        const args: Args = if (args_parsed) |a| a.value else .{};

        var texts: std.ArrayList([]u8) = .empty;
        defer {
            for (texts.items) |t| s.gpa.free(t);
            texts.deinit(s.gpa);
        }
        try s.learnRoots();
        s.backend.project(s.backend.ctx, args.project);
        const ok = try s.run(chosen, args, &texts);
        return s.toolResult(id, texts.items, !ok);
    }

    /// Asks the client for its roots the first time a tool is used (and again after it said they changed), and tells the backend. The client is asked here and not at
    /// `initialize`: it answers requests only once it has sent `notifications/initialized`.
    fn learnRoots(s: *Server) Error!void {
        if (!s.client_roots or s.roots_asked) return;
        s.roots_asked = true;
        const hook = s.roots_hook orelse return;
        const paths = hook.ask(hook.ctx, s.gpa) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return, // the working directory is what there is
        };
        defer {
            for (paths) |p| s.gpa.free(p);
            s.gpa.free(paths);
        }
        s.backend.roots(s.backend.ctx, paths);
    }

    /// Does the tool's work; its output (one or two texts) or the sentence that says why it could not is in `texts`. False when it could not.
    fn run(s: *Server, tool: Tool, args: Args, texts: *std.ArrayList([]u8)) Error!bool {
        var payload: mp.Writer = .{ .gpa = s.gpa };
        defer payload.deinit();
        switch (try s.payloadFor(tool.kind, args, &payload)) {
            .ready => {},
            .problem => |message| {
                try texts.append(s.gpa, message);
                return false;
            },
        }
        const answer = s.backend.call(s.backend.ctx, s.gpa, tool.op, payload.bytes()) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                try texts.append(s.gpa, try s.gpa.dupe(u8, s.backend.why(s.backend.ctx)));
                return false;
            },
        };
        defer s.gpa.free(answer);
        const converted = convert.convert(s.gpa, answer, if (tool.kind == .read) "text" else null) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                try texts.append(s.gpa, try s.gpa.dupe(u8, "the editor's answer could not be read"));
                return false;
            },
        };
        try texts.append(s.gpa, converted.json);
        if (converted.text) |t| try texts.append(s.gpa, t);
        return true;
    }

    const Payload = union(enum) {
        ready,
        /// A sentence for the agent; owned by the caller.
        problem: []u8,
    };

    fn payloadFor(s: *Server, kind: Kind, args: Args, w: *mp.Writer) Error!Payload {
        switch (kind) {
            .workspace, .buffers, .marks, .changes => {
                try w.map(0);
                return .ready;
            },
            .selections => {
                const target = switch (try s.resolve(args, false)) {
                    .id => |v| v,
                    .all => null,
                    .problem => |m| return .{ .problem = m },
                };
                try w.map(@intFromBool(target != null));
                if (target) |id| {
                    try w.str("buffer");
                    try w.uint(id);
                }
                return .ready;
            },
            .read => {
                const id = switch (try s.resolve(args, true)) {
                    .id => |v| v,
                    .all => unreachable,
                    .problem => |m| return .{ .problem = m },
                };
                const n = 1 + count(.{ args.from_line, args.line_count, args.from_byte, args.byte_count });
                try w.map(n);
                try w.str("buffer");
                try w.uint(id);
                try putUint(w, "from_line", args.from_line);
                try putUint(w, "line_count", args.line_count);
                try putUint(w, "from_byte", args.from_byte);
                try putUint(w, "byte_count", args.byte_count);
                return .ready;
            },
            .diagnostics => {
                const target = switch (try s.resolve(args, false)) {
                    .id => |v| v,
                    .all => null,
                    .problem => |m| return .{ .problem = m },
                };
                if (args.min_severity) |sev| {
                    const known = [_][]const u8{ "error", "warning", "info", "hint" };
                    var fine = false;
                    for (known) |k| fine = fine or std.mem.eql(u8, k, sev);
                    if (!fine) return .{ .problem = try s.gpa.dupe(u8, "min_severity is one of error, warning, info, hint") };
                }
                try w.map(@as(usize, @intFromBool(target != null)) + @intFromBool(args.min_severity != null) + @intFromBool(args.limit != null));
                if (target) |id| {
                    try w.str("buffer");
                    try w.uint(id);
                }
                if (args.min_severity) |sev| {
                    try w.str("min_severity");
                    try w.str(sev);
                }
                try putUint(w, "limit", args.limit);
                return .ready;
            },
            .mark, .unmark => {
                const path = args.path orelse return .{ .problem = try s.gpa.dupe(u8, "path is needed: the file, relative to the project root") };
                const line = args.line orelse return .{ .problem = try s.gpa.dupe(u8, "line is needed: 1-based") };
                if (args.kind) |wanted| {
                    const known = [_][]const u8{ "todo", "finding", "question", "change", "warning" };
                    var fine = false;
                    for (known) |k| fine = fine or std.mem.eql(u8, k, wanted);
                    if (!fine) return .{ .problem = try s.gpa.dupe(u8, "kind is one of todo, finding, question, change, warning") };
                }
                const with = kind == .mark;
                try w.map(2 + @as(usize, @intFromBool(with and args.note != null)) + @as(usize, @intFromBool(with and args.kind != null)));
                try w.str("path");
                try w.str(path);
                try w.str("line");
                try w.uint(line);
                if (with) {
                    if (args.note) |text| {
                        try w.str("note");
                        try w.str(text);
                    }
                    if (args.kind) |k| {
                        try w.str("kind");
                        try w.str(k);
                    }
                }
                return .ready;
            },
            .mark_status => {
                const path = args.path orelse return .{ .problem = try s.gpa.dupe(u8, "path is needed: the file, relative to the project root") };
                const line = args.line orelse return .{ .problem = try s.gpa.dupe(u8, "line is needed: 1-based") };
                const status = args.status orelse return .{ .problem = try s.gpa.dupe(u8, "status is needed: open, resolved or dismissed") };
                const known = [_][]const u8{ "open", "resolved", "dismissed" };
                var fine = false;
                for (known) |k| fine = fine or std.mem.eql(u8, k, status);
                if (!fine) return .{ .problem = try s.gpa.dupe(u8, "status is one of open, resolved, dismissed") };
                try w.map(3);
                try w.str("path");
                try w.str(path);
                try w.str("line");
                try w.uint(line);
                try w.str("status");
                try w.str(status);
                return .ready;
            },
            .propose => {
                const id = switch (try s.resolve(args, true)) {
                    .id => |v| v,
                    .all => unreachable,
                    .problem => |m| return .{ .problem = m },
                };
                const edits = args.edits orelse return .{ .problem = try s.gpa.dupe(u8, "edits is needed: a list of {old, new}") };
                try w.map(2 + @as(usize, @intFromBool(args.summary != null)));
                try w.str("buffer");
                try w.uint(id);
                try w.str("edits");
                try w.array(edits.len);
                for (edits) |e| {
                    try w.map(2);
                    try w.str("old");
                    try w.str(e.old);
                    try w.str("new");
                    try w.str(e.new);
                }
                if (args.summary) |text| {
                    try w.str("summary");
                    try w.str(text);
                }
                return .ready;
            },
            .proposals => {
                try w.map(@intFromBool(args.state != null));
                if (args.state) |st| {
                    try w.str("state");
                    try w.str(st);
                }
                return .ready;
            },
            .withdraw => {
                const id = args.proposal orelse return .{ .problem = try s.gpa.dupe(u8, "proposal is needed: the number propose_edit answered") };
                try w.map(1);
                try w.str("proposal");
                try w.uint(id);
                return .ready;
            },
            .events => {
                try w.map(count(.{args.since}));
                try putUint(w, "since", args.since);
                return .ready;
            },
        }
    }

    const Resolved = union(enum) {
        id: u64,
        all,
        problem: []u8,
    };

    /// Which buffer the arguments name. With `must`, no argument means the buffer the user is in; without, it means all of them.
    fn resolve(s: *Server, args: Args, must: bool) Error!Resolved {
        if (args.buffer) |b| return .{ .id = b };
        if (args.path == null and !must) return .all;
        const listed = s.backend.call(s.backend.ctx, s.gpa, "buffers", "\x80") catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .problem = try s.gpa.dupe(u8, s.backend.why(s.backend.ctx)) },
        };
        defer s.gpa.free(listed);
        var listing: std.ArrayList(u8) = .empty;
        defer listing.deinit(s.gpa);
        const found = convert.findBuffer(s.gpa, listed, args.path, &listing) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .problem = try s.gpa.dupe(u8, "the editor's list of buffers could not be read") },
        };
        if (found) |f| return .{ .id = f.id };
        if (args.path) |p| return .{ .problem = try std.fmt.allocPrint(s.gpa, "no open buffer has the path \"{s}\". Open: {s}", .{ p, listing.items }) };
        return .{ .problem = try s.gpa.dupe(u8, "the user is in no buffer an agent can see; name one by path or id") };
    }

    fn toolResult(s: *Server, id: std.json.Value, texts: []const []u8, is_error: bool) Error![]u8 {
        var aw: std.Io.Writer.Allocating = .init(s.gpa);
        defer aw.deinit();
        var j: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };
        (blk: {
            j.beginObject() catch |e| break :blk e;
            j.objectField("content") catch |e| break :blk e;
            j.beginArray() catch |e| break :blk e;
            for (texts) |t| {
                j.beginObject() catch |e| break :blk e;
                j.objectField("type") catch |e| break :blk e;
                j.write("text") catch |e| break :blk e;
                j.objectField("text") catch |e| break :blk e;
                j.write(t) catch |e| break :blk e;
                j.endObject() catch |e| break :blk e;
            }
            j.endArray() catch |e| break :blk e;
            j.objectField("isError") catch |e| break :blk e;
            j.write(is_error) catch |e| break :blk e;
            j.endObject() catch |e| break :blk e;
        }) catch return error.OutOfMemory; // a writer into memory fails only when memory does
        return s.success(id, aw.written());
    }
};

fn count(values: anytype) usize {
    var n: usize = 0;
    inline for (values) |v| {
        if (v != null) n += 1;
    }
    return n;
}

fn putUint(w: *mp.Writer, key: []const u8, value: ?u64) mp.WriteError!void {
    const v = value orelse return;
    try w.str(key);
    try w.uint(v);
}
