//! An agent for the tests, small and predictable: it speaks the Agent Client Protocol (one JSON message per line on its standard input
//! and output) and does one scenario, named by its first argument. It answers `initialize` with protocol version 1 and
//! `agentCapabilities {loadSession: true, promptCapabilities: {embeddedContext: true}}`, and `session/new` with `{sessionId: "fake-1"}`;
//! what it does for `session/prompt` depends on the scenario. Any message it does not know is ignored. A request id it sends is a
//! number; its answer is waited for (the fake reads lines until it comes) before the scenario goes on.
//!
//! Scenarios:
//! - `chat`: sends `agent_thought_chunk` "thinking", `agent_message_chunk` "Hello " and "world", then answers the prompt `end_turn`.
//! - `edit`: sends `tool_call` c1 (kind edit, status pending, one diff: path /work/a.txt, oldText "a", newText "b"), then the request
//!   100 `session/request_permission` for c1 with options `yes` (allow_once) and `no` (reject_once), and waits for its answer.
//!   Selected `yes`: sends request 101 `fs/write_text_file` (path /work/a.txt, content "b"), waits for its answer, then sends
//!   `tool_call_update` c1 `completed` if that answer was a result and `failed` if it was an error. Anything else (`no`, cancelled):
//!   `tool_call_update` c1 `failed`. Then answers the prompt `end_turn`.
//! - `models`: like `chat`, and `session/new` offers models `fake/a` (current) and `fake/b` as a config option.
//! - `slow`: sends `agent_message_chunk` "waiting", then waits; on the `session/cancel` notification it answers the prompt `cancelled`.
//! - `read`: sends request 200 `fs/read_text_file` (path /work/in.txt), waits for its answer, sends `agent_message_chunk` "read: " and
//!   the content (or "none" when the answer was an error), then answers the prompt `end_turn`.
//! - `echo`: sends ONE `agent_message_chunk` whose text is the `text` of every block of the prompt whose `type` is "text", joined
//!   with "|" (so blocks "context" and "question" give "context|question"), then answers the prompt `end_turn`.
//! - `load`: `session/load` is answered after sending `user_message_chunk` "old question" and `agent_message_chunk` "old answer",
//!   with `{}`.
//! - `noise`: before it answers `initialize` it writes a line that is not JSON, an empty line, and a `$/progress` notification.
//! - `die`: exits (status 3) as soon as it gets a `session/prompt`.
//! Every `session/update` carries `sessionId` "fake-1" (or the loaded one).
const std = @import("std");

/// The session `session/new` opens, and the one every update names unless a `session/load` named another.
const default_session = "fake-1";

const Empty = struct {};

/// One item of a tool call's `content`: the change the fake proposes.
const Diff = struct {
    type: []const u8,
    path: []const u8,
    oldText: ?[]const u8,
    newText: []const u8,
};

const Option = struct {
    optionId: []const u8,
    name: []const u8,
    kind: []const u8,
};

/// One message, one line, escaped by std.json, flushed at once.
fn emit(gpa: std.mem.Allocator, out: *std.Io.Writer, value: anytype) !void {
    const body = try std.json.Stringify.valueAlloc(gpa, value, .{});
    defer gpa.free(body);
    try out.writeAll(body);
    try out.writeAll("\n");
    try out.flush();
}

fn get(value: std.json.Value, key: []const u8) ?std.json.Value {
    if (value != .object) return null;
    return value.object.get(key);
}

fn getString(value: std.json.Value, key: []const u8) ?[]const u8 {
    const found = get(value, key) orelse return null;
    return if (found == .string) found.string else null;
}

/// The id of a request, when it has one (a notification has none).
fn getId(value: std.json.Value) ?i64 {
    const found = get(value, "id") orelse return null;
    return if (found == .integer) found.integer else null;
}

/// Standard input, line by line: a line may come in several reads, and one read may hold several lines.
const Input = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    file: std.Io.File,
    pending: std.ArrayList(u8) = .empty,

    fn deinit(self: *Input) void {
        self.pending.deinit(self.gpa);
    }

    /// The next line without its new line, owned by the caller; null at the end of the input.
    fn next(self: *Input) !?[]u8 {
        while (true) {
            if (std.mem.indexOfScalar(u8, self.pending.items, '\n')) |at| {
                const line = try self.gpa.dupe(u8, self.pending.items[0..at]);
                const left = self.pending.items.len - at - 1;
                std.mem.copyForwards(u8, self.pending.items[0..left], self.pending.items[at + 1 ..]);
                self.pending.shrinkRetainingCapacity(left);
                return line;
            }
            var chunk: [4096]u8 = undefined;
            const got = self.file.readStreaming(self.io, &.{&chunk}) catch return null;
            if (got == 0) {
                if (self.pending.items.len == 0) return null;
                const line = try self.gpa.dupe(u8, self.pending.items);
                self.pending.clearRetainingCapacity();
                return line;
            }
            try self.pending.appendSlice(self.gpa, chunk[0..got]);
        }
    }
};

/// The next line that is a JSON object, parsed; a line that is not JSON, or not an object, is ignored.
/// null at the end of the input.
fn nextObject(gpa: std.mem.Allocator, input: *Input) !?std.json.Parsed(std.json.Value) {
    while (try input.next()) |line| {
        defer gpa.free(line);
        const text = std.mem.trim(u8, line, " \t\r");
        if (text.len == 0) continue;
        var parsed = std.json.parseFromSlice(std.json.Value, gpa, text, .{}) catch continue;
        if (parsed.value != .object) {
            parsed.deinit();
            continue;
        }
        return parsed;
    }
    return null;
}

/// The answer to a request the fake sent. `outcome` is `result.outcome.outcome`, `option` its `optionId`, `content` the
/// text of `result.content`; all owned.
const Answer = struct {
    result: bool,
    outcome: ?[]u8 = null,
    option: ?[]u8 = null,
    content: ?[]u8 = null,

    fn deinit(a: *Answer, gpa: std.mem.Allocator) void {
        if (a.outcome) |s| gpa.free(s);
        if (a.option) |s| gpa.free(s);
        if (a.content) |s| gpa.free(s);
    }
};

/// Reads lines until the answer to the request `want` comes; other lines are ignored. null at the end of the input.
fn waitAnswer(gpa: std.mem.Allocator, input: *Input, want: i64) !?Answer {
    while (try nextObject(gpa, input)) |parsed| {
        var msg = parsed;
        defer msg.deinit();
        if ((getId(msg.value) orelse continue) != want) continue;
        var answer: Answer = .{ .result = get(msg.value, "result") != null };
        errdefer answer.deinit(gpa);
        if (get(msg.value, "result")) |result| {
            if (get(result, "outcome")) |outcome| {
                if (getString(outcome, "outcome")) |s| answer.outcome = try gpa.dupe(u8, s);
                if (getString(outcome, "optionId")) |s| answer.option = try gpa.dupe(u8, s);
            }
            if (getString(result, "content")) |s| answer.content = try gpa.dupe(u8, s);
        }
        return answer;
    }
    return null;
}

fn sendUpdate(gpa: std.mem.Allocator, out: *std.Io.Writer, session_id: []const u8, update: anytype) !void {
    try emit(gpa, out, .{
        .jsonrpc = "2.0",
        .method = "session/update",
        .params = .{ .sessionId = session_id, .update = update },
    });
}

fn sendText(gpa: std.mem.Allocator, out: *std.Io.Writer, session_id: []const u8, kind: []const u8, text: []const u8) !void {
    try sendUpdate(gpa, out, session_id, .{ .sessionUpdate = kind, .content = .{ .type = "text", .text = text } });
}

fn sendToolStatus(gpa: std.mem.Allocator, out: *std.Io.Writer, session_id: []const u8, status: []const u8) !void {
    try sendUpdate(gpa, out, session_id, .{ .sessionUpdate = "tool_call_update", .toolCallId = "c1", .status = status });
}

fn answerPrompt(gpa: std.mem.Allocator, out: *std.Io.Writer, id: i64, reason: []const u8) !void {
    try emit(gpa, out, .{ .jsonrpc = "2.0", .id = id, .result = .{ .stopReason = reason } });
}

/// The `edit` scenario's tool call: c1, one diff on /work/a.txt.
fn sendEditCall(gpa: std.mem.Allocator, out: *std.Io.Writer, session_id: []const u8) !void {
    const diffs = [_]Diff{.{ .type = "diff", .path = "/work/a.txt", .oldText = "a", .newText = "b" }};
    try sendUpdate(gpa, out, session_id, .{
        .sessionUpdate = "tool_call",
        .toolCallId = "c1",
        .title = "Edit a.txt",
        .kind = "edit",
        .status = "pending",
        .content = &diffs,
    });
}

/// Request 100: may the fake write? `yes` allows once, `no` rejects once.
fn askPermission(gpa: std.mem.Allocator, out: *std.Io.Writer, session_id: []const u8) !void {
    const diffs = [_]Diff{.{ .type = "diff", .path = "/work/a.txt", .oldText = "a", .newText = "b" }};
    const options = [_]Option{
        .{ .optionId = "yes", .name = "Allow", .kind = "allow_once" },
        .{ .optionId = "no", .name = "Reject", .kind = "reject_once" },
    };
    try emit(gpa, out, .{
        .jsonrpc = "2.0",
        .id = 100,
        .method = "session/request_permission",
        .params = .{
            .sessionId = session_id,
            .toolCall = .{ .toolCallId = "c1", .title = "Edit a.txt", .kind = "edit", .content = &diffs },
            .options = &options,
        },
    });
}

fn chatScenario(gpa: std.mem.Allocator, out: *std.Io.Writer, session_id: []const u8, prompt_id: i64) !void {
    try sendText(gpa, out, session_id, "agent_thought_chunk", "thinking");
    try sendText(gpa, out, session_id, "agent_message_chunk", "Hello ");
    try sendText(gpa, out, session_id, "agent_message_chunk", "world");
    try answerPrompt(gpa, out, prompt_id, "end_turn");
}

/// True while the input lasts; false when it ended before the scenario was done.
fn editScenario(gpa: std.mem.Allocator, out: *std.Io.Writer, input: *Input, session_id: []const u8, prompt_id: i64) !bool {
    try sendEditCall(gpa, out, session_id);
    try askPermission(gpa, out, session_id);
    var permission = (try waitAnswer(gpa, input, 100)) orelse return false;
    defer permission.deinit(gpa);
    const allowed = permission.result and
        std.mem.eql(u8, permission.outcome orelse "", "selected") and
        std.mem.eql(u8, permission.option orelse "", "yes");
    if (!allowed) {
        try sendToolStatus(gpa, out, session_id, "failed");
        try answerPrompt(gpa, out, prompt_id, "end_turn");
        return true;
    }
    try emit(gpa, out, .{
        .jsonrpc = "2.0",
        .id = 101,
        .method = "fs/write_text_file",
        .params = .{ .sessionId = session_id, .path = "/work/a.txt", .content = "b" },
    });
    var written = (try waitAnswer(gpa, input, 101)) orelse return false;
    defer written.deinit(gpa);
    try sendToolStatus(gpa, out, session_id, if (written.result) "completed" else "failed");
    try answerPrompt(gpa, out, prompt_id, "end_turn");
    return true;
}

/// True while the input lasts; false when it ended before the scenario was done.
fn readScenario(gpa: std.mem.Allocator, out: *std.Io.Writer, input: *Input, session_id: []const u8, prompt_id: i64) !bool {
    try emit(gpa, out, .{
        .jsonrpc = "2.0",
        .id = 200,
        .method = "fs/read_text_file",
        .params = .{ .sessionId = session_id, .path = "/work/in.txt" },
    });
    var answer = (try waitAnswer(gpa, input, 200)) orelse return false;
    defer answer.deinit(gpa);
    try sendText(gpa, out, session_id, "agent_message_chunk", "read: ");
    try sendText(gpa, out, session_id, "agent_message_chunk", if (answer.result) (answer.content orelse "") else "none");
    try answerPrompt(gpa, out, prompt_id, "end_turn");
    return true;
}

/// The `echo` scenario: one message with the `text` of every `text` block of the prompt, joined with "|".
fn echoScenario(gpa: std.mem.Allocator, out: *std.Io.Writer, session_id: []const u8, prompt_id: i64, params: std.json.Value) !void {
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(gpa);
    var first = true;
    if (get(params, "prompt")) |prompt| {
        if (prompt == .array) {
            for (prompt.array.items) |block| {
                const kind = getString(block, "type") orelse continue;
                if (!std.mem.eql(u8, kind, "text")) continue;
                const text = getString(block, "text") orelse continue;
                if (!first) try joined.append(gpa, '|');
                first = false;
                try joined.appendSlice(gpa, text);
            }
        }
    }
    try sendText(gpa, out, session_id, "agent_message_chunk", joined.items);
    try answerPrompt(gpa, out, prompt_id, "end_turn");
}

/// True while the input lasts; false when it ended before the scenario was done.
fn slowScenario(gpa: std.mem.Allocator, out: *std.Io.Writer, input: *Input, session_id: []const u8, prompt_id: i64) !bool {
    try sendText(gpa, out, session_id, "agent_message_chunk", "waiting");
    while (try nextObject(gpa, input)) |parsed| {
        var msg = parsed;
        defer msg.deinit();
        const method = getString(msg.value, "method") orelse continue;
        if (std.mem.eql(u8, method, "session/cancel")) {
            try answerPrompt(gpa, out, prompt_id, "cancelled");
            return true;
        }
    }
    return false;
}

/// Replays a made-up history under the session `session/load` named, then opens it with `{}`.
fn loadScenario(gpa: std.mem.Allocator, out: *std.Io.Writer, session_id: *[]u8, request_id: i64, params: std.json.Value) !void {
    const loaded = getString(params, "sessionId") orelse default_session;
    const copy = try gpa.dupe(u8, loaded);
    gpa.free(session_id.*);
    session_id.* = copy;
    try sendText(gpa, out, session_id.*, "user_message_chunk", "old question");
    try sendText(gpa, out, session_id.*, "agent_message_chunk", "old answer");
    try emit(gpa, out, .{ .jsonrpc = "2.0", .id = request_id, .result = Empty{} });
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const scenario = if (args.len > 1) args[1] else "";

    var input: Input = .{ .gpa = gpa, .io = io, .file = std.Io.File.stdin() };
    defer input.deinit();
    var stdout_buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &stdout_buf);
    const out = &stdout.interface;

    var session_id: []u8 = try gpa.dupe(u8, default_session);
    defer gpa.free(session_id);

    while (true) {
        var parsed = (try nextObject(gpa, &input)) orelse return;
        defer parsed.deinit();
        const msg = parsed.value;
        const method = getString(msg, "method") orelse continue;
        const request_id = getId(msg);
        const params = get(msg, "params") orelse std.json.Value{ .null = {} };

        if (std.mem.eql(u8, method, "initialize")) {
            const id = request_id orelse continue;
            if (std.mem.eql(u8, scenario, "noise")) {
                try out.writeAll("this line is not a message\n");
                try out.writeAll("\n");
                try emit(gpa, out, .{ .jsonrpc = "2.0", .method = "$/progress", .params = .{ .progressToken = "fake", .value = 0 } });
            }
            try emit(gpa, out, .{
                .jsonrpc = "2.0",
                .id = id,
                .result = .{
                    .protocolVersion = 1,
                    .agentCapabilities = .{ .loadSession = true, .promptCapabilities = .{ .embeddedContext = true } },
                },
            });
        } else if (std.mem.eql(u8, method, "session/new")) {
            const id = request_id orelse continue;
            if (!std.mem.eql(u8, session_id, default_session)) {
                const copy = try gpa.dupe(u8, default_session);
                gpa.free(session_id);
                session_id = copy;
            }
            if (std.mem.eql(u8, scenario, "models")) {
                // an agent that offers its model as a config option, like opencode
                try emit(gpa, out, .{ .jsonrpc = "2.0", .id = id, .result = .{ .sessionId = default_session, .configOptions = .{.{
                    .id = "model",
                    .category = "model",
                    .currentValue = "fake/a",
                    .options = .{ .{ .value = "fake/a", .name = "A" }, .{ .value = "fake/b", .name = "B" } },
                }} } });
            } else {
                try emit(gpa, out, .{ .jsonrpc = "2.0", .id = id, .result = .{ .sessionId = default_session } });
            }
        } else if (std.mem.eql(u8, method, "session/load")) {
            const id = request_id orelse continue;
            try loadScenario(gpa, out, &session_id, id, params);
        } else if (std.mem.eql(u8, method, "session/prompt")) {
            const id = request_id orelse continue;
            if (std.mem.eql(u8, scenario, "die")) std.process.exit(3);
            if (std.mem.eql(u8, scenario, "chat")) {
                try chatScenario(gpa, out, session_id, id);
            } else if (std.mem.eql(u8, scenario, "edit")) {
                if (!try editScenario(gpa, out, &input, session_id, id)) return;
            } else if (std.mem.eql(u8, scenario, "read")) {
                if (!try readScenario(gpa, out, &input, session_id, id)) return;
            } else if (std.mem.eql(u8, scenario, "echo")) {
                try echoScenario(gpa, out, session_id, id, params);
            } else if (std.mem.eql(u8, scenario, "slow")) {
                if (!try slowScenario(gpa, out, &input, session_id, id)) return;
            }
        }
    }
}
