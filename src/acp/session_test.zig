//! The ACP session, one behaviour per test. These tests are the specification; the implementation is in `session.zig`.
const std = @import("std");
const session = @import("session.zig");
const Session = session.Session;

const testing = std.testing;

// ---------------------------------------------------------------- helpers

/// The next message the session wants to send, parsed. The caller `deinit`s it.
fn sent(s: *Session) !std.json.Parsed(std.json.Value) {
    const body = s.takeOutgoing() orelse return error.NothingSent;
    defer testing.allocator.free(body);
    try testing.expect(std.mem.indexOfScalar(u8, body, '\n') == null); // one line, always
    return std.json.parseFromSlice(std.json.Value, testing.allocator, body, .{ .allocate = .alloc_always });
}

fn expectNothingSent(s: *Session) !void {
    if (s.takeOutgoing()) |b| {
        std.debug.print("unexpected message: {s}\n", .{b});
        testing.allocator.free(b);
        return error.SomethingSent;
    }
}

fn field(v: std.json.Value, comptime path: []const u8) ?std.json.Value {
    var cur = v;
    var parts = std.mem.splitScalar(u8, path, '.');
    while (parts.next()) |p| {
        if (cur != .object) return null;
        cur = cur.object.get(p) orelse return null;
    }
    return cur;
}

fn str(v: std.json.Value, comptime path: []const u8) ![]const u8 {
    const x = field(v, path) orelse {
        std.debug.print("no field {s}\n", .{path});
        return error.NoField;
    };
    try testing.expect(x == .string);
    return x.string;
}

fn num(v: std.json.Value, comptime path: []const u8) !i64 {
    const x = field(v, path) orelse return error.NoField;
    try testing.expect(x == .integer);
    return x.integer;
}

fn feed(s: *Session, comptime fmt: []const u8, args: anytype) !void {
    const body = try std.fmt.allocPrint(testing.allocator, fmt, args);
    defer testing.allocator.free(body);
    try s.receive(body);
}

/// The next event, or a failure that says there was none.
fn event(s: *Session) !session.Event {
    return s.takeEvent() orelse error.NoEvent;
}

fn expectNoEvent(s: *Session) !void {
    if (s.takeEvent()) |e| {
        var ev = e;
        ev.deinit(testing.allocator);
        return error.UnexpectedEvent;
    }
}

/// A session whose `initialize` was answered. `caps` is the JSON of `agentCapabilities`.
fn ready(options: session.Options, caps: []const u8) !Session {
    var s = Session.init(testing.allocator);
    errdefer s.deinit();
    try s.begin(options);
    var init_msg = try sent(&s);
    defer init_msg.deinit();
    const id = try num(init_msg.value, "id");
    try feed(&s, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"protocolVersion\":1,\"agentCapabilities\":{s}}}}}", .{ id, caps });
    var e = try event(&s);
    e.deinit(testing.allocator);
    return s;
}

/// A session with a session open (`sess-1`), with everything it queued and said thrown away.
fn open(options: session.Options, caps: []const u8) !Session {
    var s = try ready(options, caps);
    errdefer s.deinit();
    try s.newSession("/work/proj");
    var req = try sent(&s);
    defer req.deinit();
    try feed(&s, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"sessionId\":\"sess-1\"}}}}", .{try num(req.value, "id")});
    var e = try event(&s);
    e.deinit(testing.allocator);
    return s;
}

/// A session with a turn running, and its prompt request id.
fn running(options: session.Options, caps: []const u8) !struct { s: Session, prompt_id: i64 } {
    var s = try open(options, caps);
    errdefer s.deinit();
    try s.prompt(&.{.{ .text = "go" }});
    var req = try sent(&s);
    defer req.deinit();
    return .{ .s = s, .prompt_id = try num(req.value, "id") };
}

const update_head = "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-1\",\"update\":";

// ---------------------------------------------------------------- the handshake

test "begin queues initialize: version 1, the files we offer, who we are" {
    var s = Session.init(testing.allocator);
    defer s.deinit();
    try testing.expectEqual(session.State.idle, s.state);
    try s.begin(.{ .client_name = "lcod", .client_version = "0.0.4", .read_files = true, .write_files = false });
    try testing.expectEqual(session.State.starting, s.state);
    var m = try sent(&s);
    defer m.deinit();
    try testing.expectEqualStrings("2.0", try str(m.value, "jsonrpc"));
    try testing.expectEqualStrings("initialize", try str(m.value, "method"));
    try testing.expectEqual(@as(i64, 1), try num(m.value, "params.protocolVersion"));
    try testing.expectEqual(true, field(m.value, "params.clientCapabilities.fs.readTextFile").?.bool);
    try testing.expectEqual(false, field(m.value, "params.clientCapabilities.fs.writeTextFile").?.bool);
    try testing.expectEqualStrings("lcod", try str(m.value, "params.clientInfo.name"));
    try testing.expectEqualStrings("0.0.4", try str(m.value, "params.clientInfo.version"));
    try testing.expectError(error.AlreadyStarted, s.begin(.{}));
}

test "the answer to initialize makes the session ready and records what the agent can do" {
    var s = try ready(.{}, "{\"loadSession\":true,\"promptCapabilities\":{\"embeddedContext\":true}}");
    defer s.deinit();
    try testing.expectEqual(session.State.ready, s.state);
    try testing.expect(s.can_load);
    try testing.expect(s.takes_resources);
    var plain = try ready(.{}, "{}");
    defer plain.deinit();
    try testing.expect(!plain.can_load);
    try testing.expect(!plain.takes_resources);
}

test "an agent that answers with a version we cannot speak, or with an error, is dead and says why" {
    var s = Session.init(testing.allocator);
    defer s.deinit();
    try s.begin(.{});
    var m = try sent(&s);
    defer m.deinit();
    try feed(&s, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"protocolVersion\":2,\"agentCapabilities\":{{}}}}}}", .{try num(m.value, "id")});
    var e = try event(&s);
    defer e.deinit(testing.allocator);
    try testing.expect(e == .failed);
    try testing.expect(std.mem.indexOf(u8, e.failed, "2") != null);
    try testing.expectEqual(session.State.dead, s.state);

    var t = Session.init(testing.allocator);
    defer t.deinit();
    try t.begin(.{});
    var n = try sent(&t);
    defer n.deinit();
    try feed(&t, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32603,\"message\":\"no thanks\"}}}}", .{try num(n.value, "id")});
    var f = try event(&t);
    defer f.deinit(testing.allocator);
    try testing.expectEqualStrings("no thanks", f.failed);
    try testing.expectEqual(session.State.dead, t.state);
}

test "a session cannot be made before the agent answered initialize" {
    var s = Session.init(testing.allocator);
    defer s.deinit();
    try testing.expectError(error.NotReady, s.newSession("/work"));
    try s.begin(.{});
    try testing.expectError(error.NotReady, s.newSession("/work"));
    try testing.expectError(error.NoSession, s.prompt(&.{.{ .text = "hi" }}));
}

// ---------------------------------------------------------------- sessions

test "session/new carries the workspace and no MCP servers, and the answer opens the session" {
    var s = try ready(.{}, "{}");
    defer s.deinit();
    try s.newSession("/work/proj");
    var m = try sent(&s);
    defer m.deinit();
    try testing.expectEqualStrings("session/new", try str(m.value, "method"));
    try testing.expectEqualStrings("/work/proj", try str(m.value, "params.cwd"));
    const servers = field(m.value, "params.mcpServers").?;
    try testing.expect(servers == .array and servers.array.items.len == 0);
    try testing.expect(s.session_id == null);
    try feed(&s, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"sessionId\":\"abc-123\"}}}}", .{try num(m.value, "id")});
    var e = try event(&s);
    defer e.deinit(testing.allocator);
    try testing.expectEqualStrings("abc-123", e.session_ready);
    try testing.expectEqualStrings("abc-123", s.session_id.?);
    try testing.expectError(error.SessionOpen, s.newSession("/work/proj"));
}

test "session/load is refused unless the agent can, and replays the history as events before it is answered" {
    var plain = try ready(.{}, "{}");
    defer plain.deinit();
    try testing.expectError(error.CannotLoad, plain.loadSession("old", "/work"));
    try expectNothingSent(&plain);

    var s = try ready(.{}, "{\"loadSession\":true}");
    defer s.deinit();
    try s.loadSession("old-7", "/work/proj");
    var m = try sent(&s);
    defer m.deinit();
    try testing.expectEqualStrings("session/load", try str(m.value, "method"));
    try testing.expectEqualStrings("old-7", try str(m.value, "params.sessionId"));
    try testing.expectEqualStrings("/work/proj", try str(m.value, "params.cwd"));
    // the history comes first, as notifications
    try s.receive("{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"old-7\",\"update\":{\"sessionUpdate\":\"user_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"fix it\"}}}}");
    try s.receive("{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"old-7\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"done\"}}}}");
    try feed(&s, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{}}}}", .{try num(m.value, "id")});
    var a = try event(&s);
    defer a.deinit(testing.allocator);
    try testing.expectEqualStrings("fix it", a.user_text);
    var b = try event(&s);
    defer b.deinit(testing.allocator);
    try testing.expectEqualStrings("done", b.agent_text);
    var c = try event(&s);
    defer c.deinit(testing.allocator);
    try testing.expect(c == .session_loaded);
    try testing.expectEqualStrings("old-7", s.session_id.?);
}

// ---------------------------------------------------------------- a turn

test "a prompt is text blocks; chunks of the answer arrive as events; the answer to the prompt ends the turn" {
    var s = try open(.{}, "{}");
    defer s.deinit();
    try s.prompt(&.{ .{ .text = "what does this do?" }, .{ .text = "be brief" } });
    try testing.expect(s.turn_running);
    var m = try sent(&s);
    defer m.deinit();
    try testing.expectEqualStrings("session/prompt", try str(m.value, "method"));
    try testing.expectEqualStrings("sess-1", try str(m.value, "params.sessionId"));
    const blocks = field(m.value, "params.prompt").?.array.items;
    try testing.expectEqual(@as(usize, 2), blocks.len);
    try testing.expectEqualStrings("text", try str(blocks[0], "type"));
    try testing.expectEqualStrings("what does this do?", try str(blocks[0], "text"));
    try testing.expectError(error.TurnRunning, s.prompt(&.{.{ .text = "again" }}));

    try s.receive(update_head ++ "{\"sessionUpdate\":\"agent_thought_chunk\",\"content\":{\"type\":\"text\",\"text\":\"hm\"}}}}");
    try s.receive(update_head ++ "{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"It \"}}}}");
    try s.receive(update_head ++ "{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"adds.\"}}}}");
    try feed(&s, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"stopReason\":\"end_turn\"}}}}", .{try num(m.value, "id")});

    var t = try event(&s);
    defer t.deinit(testing.allocator);
    try testing.expectEqualStrings("hm", t.agent_thought);
    var a = try event(&s);
    defer a.deinit(testing.allocator);
    try testing.expectEqualStrings("It ", a.agent_text);
    var b = try event(&s);
    defer b.deinit(testing.allocator);
    try testing.expectEqualStrings("adds.", b.agent_text);
    var end = try event(&s);
    defer end.deinit(testing.allocator);
    try testing.expectEqual(session.StopReason.end_turn, end.stopped);
    try expectNoEvent(&s);
    try testing.expect(!s.turn_running);
    try s.prompt(&.{.{ .text = "next" }}); // a new turn can start
}

test "every stop reason is understood, and an unknown one is not an error" {
    const reasons = [_]struct { []const u8, session.StopReason }{
        .{ "end_turn", .end_turn }, .{ "max_tokens", .max_tokens }, .{ "max_turn_requests", .max_turn_requests },
        .{ "refusal", .refusal },   .{ "cancelled", .cancelled },   .{ "something_new", .unknown },
    };
    for (reasons) |r| {
        var run = try running(.{}, "{}");
        defer run.s.deinit();
        try feed(&run.s, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"stopReason\":\"{s}\"}}}}", .{ run.prompt_id, r[0] });
        var e = try event(&run.s);
        defer e.deinit(testing.allocator);
        try testing.expectEqual(r[1], e.stopped);
    }
}

test "an error answer to a prompt ends the turn with the agent's message" {
    var run = try running(.{}, "{}");
    defer run.s.deinit();
    try feed(&run.s, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32000,\"message\":\"sign in first\"}}}}", .{run.prompt_id});
    var e = try event(&run.s);
    defer e.deinit(testing.allocator);
    try testing.expectEqualStrings("sign in first", e.failed);
    try testing.expect(!run.s.turn_running);
}

test "a resource is embedded when the agent takes embedded context, and is a link when it does not" {
    const block: session.Block = .{ .resource = .{ .uri = "file:///work/a.zig", .name = "a.zig", .text = "const x = 1;\n" } };

    var rich = try open(.{}, "{\"promptCapabilities\":{\"embeddedContext\":true}}");
    defer rich.deinit();
    try rich.prompt(&.{ .{ .text = "look" }, block });
    var m = try sent(&rich);
    defer m.deinit();
    const embedded = field(m.value, "params.prompt").?.array.items[1];
    try testing.expectEqualStrings("resource", try str(embedded, "type"));
    try testing.expectEqualStrings("file:///work/a.zig", try str(embedded, "resource.uri"));
    try testing.expectEqualStrings("const x = 1;\n", try str(embedded, "resource.text"));

    var plain = try open(.{}, "{}");
    defer plain.deinit();
    try plain.prompt(&.{block});
    var n = try sent(&plain);
    defer n.deinit();
    const link = field(n.value, "params.prompt").?.array.items[0];
    try testing.expectEqualStrings("resource_link", try str(link, "type"));
    try testing.expectEqualStrings("file:///work/a.zig", try str(link, "uri"));
    try testing.expectEqualStrings("a.zig", try str(link, "name"));
    try testing.expect(field(link, "text") == null);
}

// ---------------------------------------------------------------- tool calls and the plan

test "a tool call, and its updates, arrive as the call as it is now" {
    var run = try running(.{}, "{}");
    defer run.s.deinit();
    const s = &run.s;
    try s.receive(update_head ++ "{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"c1\",\"title\":\"Edit a.zig\",\"kind\":\"edit\",\"status\":\"pending\"," ++
        "\"content\":[{\"type\":\"diff\",\"path\":\"/work/a.zig\",\"oldText\":\"a\\n\",\"newText\":\"b\\n\"},{\"type\":\"diff\",\"path\":\"/work/new.zig\",\"oldText\":null,\"newText\":\"x\"}]}}}");
    var first = try event(s);
    defer first.deinit(testing.allocator);
    try testing.expectEqualStrings("c1", first.tool_call.id);
    try testing.expectEqualStrings("Edit a.zig", first.tool_call.title);
    try testing.expectEqual(session.ToolKind.edit, first.tool_call.kind);
    try testing.expectEqual(session.ToolStatus.pending, first.tool_call.status);
    try testing.expectEqual(@as(usize, 2), first.tool_call.diffs.len);
    try testing.expectEqualStrings("/work/a.zig", first.tool_call.diffs[0].path);
    try testing.expectEqualStrings("a\n", first.tool_call.diffs[0].old_text.?);
    try testing.expectEqualStrings("b\n", first.tool_call.diffs[0].new_text);
    try testing.expect(first.tool_call.diffs[1].old_text == null);

    // an update that leaves a field out leaves it as it was; the new text content is kept
    try s.receive(update_head ++ "{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":\"c1\",\"status\":\"completed\"," ++
        "\"content\":[{\"type\":\"content\",\"content\":{\"type\":\"text\",\"text\":\"wrote 2 files\"}}]}}}");
    var second = try event(s);
    defer second.deinit(testing.allocator);
    try testing.expectEqualStrings("Edit a.zig", second.tool_call.title);
    try testing.expectEqual(session.ToolKind.edit, second.tool_call.kind);
    try testing.expectEqual(session.ToolStatus.completed, second.tool_call.status);
    try testing.expectEqualStrings("wrote 2 files", second.tool_call.text);
    try testing.expectEqual(@as(usize, 0), second.tool_call.diffs.len); // content replaces the whole list

    // an update for a call we never heard of is a call of its own, with what it says
    try s.receive(update_head ++ "{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":\"zz\",\"title\":\"Late\",\"status\":\"in_progress\"}}}");
    var late = try event(s);
    defer late.deinit(testing.allocator);
    try testing.expectEqualStrings("zz", late.tool_call.id);
    try testing.expectEqualStrings("Late", late.tool_call.title);
    try testing.expectEqual(session.ToolKind.other, late.tool_call.kind);
}

test "a plan replaces the plan before it" {
    var run = try running(.{}, "{}");
    defer run.s.deinit();
    try run.s.receive(update_head ++ "{\"sessionUpdate\":\"plan\",\"entries\":[{\"content\":\"read\",\"priority\":\"high\",\"status\":\"completed\"},{\"content\":\"edit\",\"priority\":\"low\",\"status\":\"in_progress\"}]}}}");
    var e = try event(&run.s);
    defer e.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), e.plan.len);
    try testing.expectEqualStrings("read", e.plan[0].content);
    try testing.expectEqual(session.PlanStatus.completed, e.plan[0].status);
    try testing.expectEqual(session.PlanPriority.low, e.plan[1].priority);
    try run.s.receive(update_head ++ "{\"sessionUpdate\":\"plan\",\"entries\":[]}}}");
    var empty = try event(&run.s);
    defer empty.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), empty.plan.len);
}

// ---------------------------------------------------------------- the agent asks

/// A `session/request_permission` with the id `id_json` (a number or a quoted string). With `with_reject` there are three options
/// (`yes` allow_once, `always` allow_always, `no` reject_once); without, only `yes`. Returns the key of the held request.
fn askPermission(s: *Session, id_json: []const u8, with_reject: bool) !u64 {
    const options = if (with_reject)
        "[{\"optionId\":\"yes\",\"name\":\"Allow\",\"kind\":\"allow_once\"},{\"optionId\":\"always\",\"name\":\"Always\",\"kind\":\"allow_always\"},{\"optionId\":\"no\",\"name\":\"Reject\",\"kind\":\"reject_once\"}]"
    else
        "[{\"optionId\":\"yes\",\"name\":\"Allow\",\"kind\":\"allow_once\"}]";
    const text = try std.fmt.allocPrint(testing.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"method\":\"session/request_permission\",\"params\":{{\"sessionId\":\"sess-1\"," ++
        "\"toolCall\":{{\"toolCallId\":\"c9\",\"title\":\"Edit b.zig\",\"kind\":\"edit\",\"content\":[{{\"type\":\"diff\",\"path\":\"/work/b.zig\",\"oldText\":\"1\",\"newText\":\"2\"}}]}}," ++
        "\"options\":{s}}}}}", .{ id_json, options });
    defer testing.allocator.free(text);
    try s.receive(text);
    var e = try event(s);
    defer e.deinit(testing.allocator);
    return e.permission;
}

test "a permission request is held with its diff and options, and nothing is sent until it is answered" {
    var run = try running(.{}, "{}");
    defer run.s.deinit();
    const s = &run.s;
    const key = try askPermission(s, "41", true);
    try expectNothingSent(s);
    const p = s.permission(key).?;
    try testing.expectEqualStrings("c9", p.tool.id);
    try testing.expectEqualStrings("Edit b.zig", p.tool.title);
    try testing.expectEqual(@as(usize, 1), p.tool.diffs.len);
    try testing.expectEqualStrings("/work/b.zig", p.tool.diffs[0].path);
    try testing.expectEqual(@as(usize, 3), p.options.len);
    try testing.expectEqualStrings("always", p.options[1].id);
    try testing.expectEqual(session.OptionKind.allow_always, p.options[1].kind);

    try s.answerPermission(key, .{ .select = "yes" });
    var m = try sent(s);
    defer m.deinit();
    try testing.expectEqual(@as(i64, 41), try num(m.value, "id"));
    try testing.expect(field(m.value, "method") == null);
    try testing.expectEqualStrings("selected", try str(m.value, "result.outcome.outcome"));
    try testing.expectEqualStrings("yes", try str(m.value, "result.outcome.optionId"));
    try testing.expect(s.permission(key) == null); // answered once
    try testing.expectError(error.NoSuchRequest, s.answerPermission(key, .cancelled));
}

test "an option that was not offered is refused, and the request stays held" {
    var run = try running(.{}, "{}");
    defer run.s.deinit();
    const key = try askPermission(&run.s, "5", true);
    try testing.expectError(error.NoSuchOption, run.s.answerPermission(key, .{ .select = "forever" }));
    try expectNothingSent(&run.s);
    try testing.expect(run.s.permission(key) != null);
}

test "the agent's request id comes back as it was, a string too" {
    var run = try running(.{}, "{}");
    defer run.s.deinit();
    const key = try askPermission(&run.s, "\"req-abc\"", true);
    try run.s.answerPermission(key, .cancelled);
    var m = try sent(&run.s);
    defer m.deinit();
    try testing.expectEqualStrings("req-abc", try str(m.value, "id"));
    try testing.expectEqualStrings("cancelled", try str(m.value, "result.outcome.outcome"));
    try testing.expect(field(m.value, "result.outcome.optionId") == null);
}

test "the default answer is no: the first reject option, else cancelled" {
    var run = try running(.{}, "{}");
    defer run.s.deinit();
    const key = try askPermission(&run.s, "7", true);
    try run.s.refusePermission(key);
    var m = try sent(&run.s);
    defer m.deinit();
    try testing.expectEqualStrings("selected", try str(m.value, "result.outcome.outcome"));
    try testing.expectEqualStrings("no", try str(m.value, "result.outcome.optionId"));

    const other = try askPermission(&run.s, "8", false); // only an allow option
    try run.s.refusePermission(other);
    var n = try sent(&run.s);
    defer n.deinit();
    try testing.expectEqualStrings("cancelled", try str(n.value, "result.outcome.outcome"));
}

test "cancel sends the notification, answers every held permission cancelled, and the prompt then ends cancelled" {
    var run = try running(.{}, "{}");
    defer run.s.deinit();
    const s = &run.s;
    const k1 = try askPermission(s, "1", true);
    const k2 = try askPermission(s, "2", true);
    s.cancel();
    var a = try sent(s);
    defer a.deinit();
    var b = try sent(s);
    defer b.deinit();
    var c = try sent(s);
    defer c.deinit();
    try expectNothingSent(s);
    // the notification has no id; the other two answer requests 1 and 2
    var notes: usize = 0;
    var answered: usize = 0;
    for ([_]std.json.Value{ a.value, b.value, c.value }) |m| {
        if (field(m, "method")) |method| {
            try testing.expectEqualStrings("session/cancel", method.string);
            try testing.expect(field(m, "id") == null);
            try testing.expectEqualStrings("sess-1", try str(m, "params.sessionId"));
            notes += 1;
        } else {
            try testing.expectEqualStrings("cancelled", try str(m, "result.outcome.outcome"));
            answered += 1;
        }
    }
    try testing.expectEqual(@as(usize, 1), notes);
    try testing.expectEqual(@as(usize, 2), answered);
    try testing.expect(s.permission(k1) == null and s.permission(k2) == null);

    // updates may still come; then the prompt is answered with cancelled
    try s.receive(update_head ++ "{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"stopping\"}}}}");
    try feed(s, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"stopReason\":\"cancelled\"}}}}", .{run.prompt_id});
    var t = try event(s);
    defer t.deinit(testing.allocator);
    try testing.expectEqualStrings("stopping", t.agent_text);
    var e = try event(s);
    defer e.deinit(testing.allocator);
    try testing.expectEqual(session.StopReason.cancelled, e.stopped);
    try testing.expect(!s.turn_running);
}

test "cancel with no turn sends nothing" {
    var s = try open(.{}, "{}");
    defer s.deinit();
    s.cancel();
    try expectNothingSent(&s);
}

test "fs/read_text_file is held and answered with the content, or with not found" {
    var run = try running(.{}, "{}");
    defer run.s.deinit();
    const s = &run.s;
    try s.receive("{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"fs/read_text_file\",\"params\":{\"sessionId\":\"sess-1\",\"path\":\"/work/a.zig\",\"line\":3,\"limit\":10}}");
    var e = try event(s);
    defer e.deinit(testing.allocator);
    const r = s.fileRead(e.read_file).?;
    try testing.expectEqualStrings("/work/a.zig", r.path);
    try testing.expectEqual(@as(?usize, 3), r.line);
    try testing.expectEqual(@as(?usize, 10), r.limit);
    try expectNothingSent(s);
    try s.answerRead(e.read_file, "const a = 1;\n");
    var m = try sent(s);
    defer m.deinit();
    try testing.expectEqual(@as(i64, 11), try num(m.value, "id"));
    try testing.expectEqualStrings("const a = 1;\n", try str(m.value, "result.content"));

    try s.receive("{\"jsonrpc\":\"2.0\",\"id\":12,\"method\":\"fs/read_text_file\",\"params\":{\"sessionId\":\"sess-1\",\"path\":\"/work/none.zig\"}}");
    var e2 = try event(s);
    defer e2.deinit(testing.allocator);
    try testing.expect(s.fileRead(e2.read_file).?.line == null);
    try s.answerRead(e2.read_file, null);
    var n = try sent(s);
    defer n.deinit();
    try testing.expectEqual(@as(i64, -32002), try num(n.value, "error.code"));
}

test "fs/write_text_file is held, and is answered with {} when written and with an error when it is refused" {
    var run = try running(.{}, "{}");
    defer run.s.deinit();
    const s = &run.s;
    try s.receive("{\"jsonrpc\":\"2.0\",\"id\":21,\"method\":\"fs/write_text_file\",\"params\":{\"sessionId\":\"sess-1\",\"path\":\"/work/a.zig\",\"content\":\"x\\ny\"}}");
    var e = try event(s);
    defer e.deinit(testing.allocator);
    const w = s.fileWrite(e.write_file).?;
    try testing.expectEqualStrings("/work/a.zig", w.path);
    try testing.expectEqualStrings("x\ny", w.content);
    try s.answerWrite(e.write_file, true);
    var m = try sent(s);
    defer m.deinit();
    try testing.expectEqual(@as(i64, 21), try num(m.value, "id"));
    try testing.expect(field(m.value, "result").? == .object);
    try testing.expect(field(m.value, "error") == null);

    try s.receive("{\"jsonrpc\":\"2.0\",\"id\":22,\"method\":\"fs/write_text_file\",\"params\":{\"sessionId\":\"sess-1\",\"path\":\"/work/b.zig\",\"content\":\"z\"}}");
    var e2 = try event(s);
    defer e2.deinit(testing.allocator);
    try s.answerWrite(e2.write_file, false);
    var n = try sent(s);
    defer n.deinit();
    try testing.expectEqual(@as(i64, -32603), try num(n.value, "error.code"));
}

test "a file request for a capability we did not offer is answered with an error and is not an event" {
    var run = try running(.{ .read_files = false, .write_files = false }, "{}");
    defer run.s.deinit();
    try run.s.receive("{\"jsonrpc\":\"2.0\",\"id\":31,\"method\":\"fs/read_text_file\",\"params\":{\"sessionId\":\"sess-1\",\"path\":\"/work/a.zig\"}}");
    try run.s.receive("{\"jsonrpc\":\"2.0\",\"id\":32,\"method\":\"fs/write_text_file\",\"params\":{\"sessionId\":\"sess-1\",\"path\":\"/work/a.zig\",\"content\":\"\"}}");
    try expectNoEvent(&run.s);
    var a = try sent(&run.s);
    defer a.deinit();
    try testing.expectEqual(@as(i64, 31), try num(a.value, "id"));
    try testing.expectEqual(@as(i64, -32601), try num(a.value, "error.code"));
    var b = try sent(&run.s);
    defer b.deinit();
    try testing.expectEqual(@as(i64, 32), try num(b.value, "id"));
}

// ---------------------------------------------------------------- bad input and a broken stream

test "what the session does not know it ignores, and a request for an unknown method gets error -32601" {
    var run = try running(.{}, "{}");
    defer run.s.deinit();
    const s = &run.s;
    try s.receive("not json at all");
    try s.receive("[1,2,3]");
    try s.receive("{}");
    try s.receive("{\"jsonrpc\":\"2.0\",\"method\":\"$/progress\",\"params\":{}}");
    try s.receive(update_head ++ "{\"sessionUpdate\":\"some_future_update\",\"x\":1}}}");
    try s.receive(update_head ++ "{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"image\",\"data\":\"AAAA\",\"mimeType\":\"image/png\"}}}}");
    try s.receive("{\"jsonrpc\":\"2.0\",\"id\":99,\"result\":{}}"); // an answer to nothing we asked
    try expectNoEvent(s);
    try expectNothingSent(s);

    try s.receive("{\"jsonrpc\":\"2.0\",\"id\":50,\"method\":\"terminal/create\",\"params\":{}}");
    var m = try sent(s);
    defer m.deinit();
    try testing.expectEqual(@as(i64, 50), try num(m.value, "id"));
    try testing.expectEqual(@as(i64, -32601), try num(m.value, "error.code"));
    try testing.expectEqual(session.State.ready, s.state); // still alive
    try testing.expect(s.turn_running);
}

test "when the stream breaks the session is dead and held requests are dropped" {
    var run = try running(.{}, "{}");
    defer run.s.deinit();
    const key = try askPermission(&run.s, "3", true);
    run.s.broke();
    try testing.expectEqual(session.State.dead, run.s.state);
    try testing.expect(run.s.permission(key) == null);
    try testing.expectError(error.NotReady, run.s.newSession("/x"));
}

test "events that were never taken are freed with the session" {
    // the testing allocator reports a leak
    var run = try running(.{}, "{}");
    defer run.s.deinit();
    try run.s.receive(update_head ++ "{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"unread\"}}}}");
    try run.s.receive(update_head ++ "{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"c\",\"title\":\"t\"}}}");
    _ = try askPermission(&run.s, "4", true);
}

test "session/new lists the tool server when there is one: a stdio server named lcod with the command and no arguments" {
    var s = try ready(.{}, "{}");
    defer s.deinit();
    s.tool_server = "/opt/lcod/lcod-mcp";
    try s.newSession("/work/proj");
    var m = try sent(&s);
    defer m.deinit();
    const servers = field(m.value, "params.mcpServers").?;
    try testing.expectEqual(@as(usize, 1), servers.array.items.len);
    try testing.expectEqualStrings("lcod", try str(servers.array.items[0], "name"));
    try testing.expectEqualStrings("/opt/lcod/lcod-mcp", try str(servers.array.items[0], "command"));
    try testing.expectEqual(@as(usize, 0), field(servers.array.items[0], "args").?.array.items.len);
    try testing.expectEqual(@as(usize, 0), field(servers.array.items[0], "env").?.array.items.len);
}

test "a model asked for is set with session/set_model once the session is open; the answer or the refusal is an event; with none asked the agent's own is reported" {
    var s = try ready(.{}, "{}");
    defer s.deinit();
    s.model = "provider/cheap";
    try s.newSession("/work");
    var m = try sent(&s);
    defer m.deinit();
    try feed(&s, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"sessionId\":\"abc\"}}}}", .{try num(m.value, "id")});
    var set = try sent(&s);
    defer set.deinit();
    try testing.expectEqualStrings("session/set_model", try str(set.value, "method"));
    try testing.expectEqualStrings("abc", try str(set.value, "params.sessionId"));
    try testing.expectEqualStrings("provider/cheap", try str(set.value, "params.modelId"));
    var ready_event = try event(&s);
    ready_event.deinit(testing.allocator);
    try feed(&s, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{}}}}", .{try num(set.value, "id")});
    var changed = try event(&s);
    defer changed.deinit(testing.allocator);
    try testing.expectEqualStrings("provider/cheap", changed.model_changed);

    // refused
    var r = try ready(.{}, "{}");
    defer r.deinit();
    r.model = "nope";
    try r.newSession("/work");
    var rm = try sent(&r);
    defer rm.deinit();
    try feed(&r, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"sessionId\":\"x\"}}}}", .{try num(rm.value, "id")});
    var rset = try sent(&r);
    defer rset.deinit();
    var re = try event(&r);
    re.deinit(testing.allocator);
    try feed(&r, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32602,\"message\":\"unknown model\"}}}}", .{try num(rset.value, "id")});
    var refused = try event(&r);
    defer refused.deinit(testing.allocator);
    try testing.expectEqualStrings("unknown model", refused.model_refused);

    // none asked: the agent's current model is told when it says it
    var n = try ready(.{}, "{}");
    defer n.deinit();
    try n.newSession("/work");
    var nm = try sent(&n);
    defer nm.deinit();
    try feed(&n, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"sessionId\":\"y\",\"models\":{{\"currentModelId\":\"big/model\"}}}}}}", .{try num(nm.value, "id")});
    var told = try event(&n);
    defer told.deinit(testing.allocator);
    try testing.expectEqualStrings("big/model", told.model_changed);
}

test "an agent that offers its model as a config option (opencode) is asked with session/set_config_option, and the answer says which model is in force" {
    var s = try ready(.{}, "{}");
    defer s.deinit();
    s.model = "opencode-go/deepseek-v4.1-flash";
    try s.newSession("/work");
    var m = try sent(&s);
    defer m.deinit();
    try feed(&s, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"sessionId\":\"abc\",\"configOptions\":[{{\"id\":\"mode\",\"category\":\"mode\",\"currentValue\":\"build\"}},{{\"id\":\"model\",\"category\":\"model\",\"currentValue\":\"opencode-go/glm-5.4\"}}]}}}}", .{try num(m.value, "id")});
    var set = try sent(&s);
    defer set.deinit();
    try testing.expectEqualStrings("session/set_config_option", try str(set.value, "method"));
    try testing.expectEqualStrings("abc", try str(set.value, "params.sessionId"));
    try testing.expectEqualStrings("model", try str(set.value, "params.configId"));
    try testing.expectEqualStrings("opencode-go/deepseek-v4.1-flash", try str(set.value, "params.value"));
    var ready_event = try event(&s);
    ready_event.deinit(testing.allocator);
    try feed(&s, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"configOptions\":[{{\"id\":\"model\",\"currentValue\":\"opencode-go/deepseek-v4.1-flash\"}}]}}}}", .{try num(set.value, "id")});
    var changed = try event(&s);
    defer changed.deinit(testing.allocator);
    try testing.expectEqualStrings("opencode-go/deepseek-v4.1-flash", changed.model_changed);

    // none asked: the option's current value is told
    var n = try ready(.{}, "{}");
    defer n.deinit();
    try n.newSession("/work");
    var nm = try sent(&n);
    defer nm.deinit();
    try feed(&n, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"sessionId\":\"y\",\"configOptions\":[{{\"id\":\"model\",\"currentValue\":\"opencode-go/glm-5.4\"}}]}}}}", .{try num(nm.value, "id")});
    var told = try event(&n);
    defer told.deinit(testing.allocator);
    try testing.expectEqualStrings("opencode-go/glm-5.4", told.model_changed);
}

test "the models a session offers are an event (config option, grouped or flat, or `models`), and changeModel asks for another one on the open session" {
    var s = try ready(.{}, "{}");
    defer s.deinit();
    try s.newSession("/work");
    var m = try sent(&s);
    defer m.deinit();
    try feed(&s, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"sessionId\":\"abc\",\"configOptions\":[{{\"id\":\"model\",\"currentValue\":\"a/one\",\"options\":[{{\"value\":\"a/one\",\"name\":\"One\"}},{{\"group\":\"g\",\"name\":\"G\",\"options\":[{{\"value\":\"b/two\",\"name\":\"Two\"}}]}}]}}]}}}}", .{try num(m.value, "id")});
    var models = try event(&s);
    defer models.deinit(testing.allocator);
    try testing.expectEqualStrings("a/one\tOne\nb/two\tTwo\n", models.models);
    var current = try event(&s);
    current.deinit(testing.allocator);
    var ready_event = try event(&s);
    ready_event.deinit(testing.allocator);
    try testing.expect(try s.changeModel("b/two"));
    var set = try sent(&s);
    defer set.deinit();
    try testing.expectEqualStrings("session/set_config_option", try str(set.value, "method"));
    try testing.expectEqualStrings("b/two", try str(set.value, "params.value"));

    // the other shape, and no session yet
    var n = try ready(.{}, "{}");
    defer n.deinit();
    try testing.expect(!(try n.changeModel("x")));
    try n.newSession("/work");
    var nm = try sent(&n);
    defer nm.deinit();
    try feed(&n, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"sessionId\":\"y\",\"models\":{{\"currentModelId\":\"m1\",\"availableModels\":[{{\"modelId\":\"m1\",\"name\":\"M1\"}},{{\"modelId\":\"m2\"}}]}}}}}}", .{try num(nm.value, "id")});
    var listed = try event(&n);
    defer listed.deinit(testing.allocator);
    try testing.expectEqualStrings("m1\tM1\nm2\t\n", listed.models);
    var t = try event(&n);
    t.deinit(testing.allocator);
    var r = try event(&n);
    r.deinit(testing.allocator);
    try testing.expect(try n.changeModel("m2"));
    var set2 = try sent(&n);
    defer set2.deinit();
    try testing.expectEqualStrings("session/set_model", try str(set2.value, "method"));
}

test "a permission request keeps the command of its rawInput, and a later update without one leaves it" {
    var run = try running(.{}, "{}");
    defer run.s.deinit();
    const s = &run.s;
    try s.receive("{\"jsonrpc\":\"2.0\",\"id\":50,\"method\":\"session/request_permission\",\"params\":{\"sessionId\":\"sess-1\"," ++
        "\"toolCall\":{\"toolCallId\":\"c1\",\"title\":\"bash\",\"kind\":\"execute\",\"rawInput\":{\"command\":\"rm -rf build\",\"description\":\"clean\"}}," ++
        "\"options\":[{\"optionId\":\"yes\",\"name\":\"Allow\",\"kind\":\"allow_once\"}]}}");
    var e = try event(s);
    defer e.deinit(testing.allocator);
    const p = s.permission(e.permission).?;
    try testing.expectEqualStrings("rm -rf build", p.tool.command);
    // rawInput that is not an object, or has no string command, gives an empty command
    try s.receive("{\"jsonrpc\":\"2.0\",\"id\":51,\"method\":\"session/request_permission\",\"params\":{\"sessionId\":\"sess-1\"," ++
        "\"toolCall\":{\"toolCallId\":\"c2\",\"title\":\"read\",\"rawInput\":{\"command\":7}}," ++
        "\"options\":[{\"optionId\":\"yes\",\"name\":\"Allow\",\"kind\":\"allow_once\"}]}}");
    var e2 = try event(s);
    defer e2.deinit(testing.allocator);
    try testing.expectEqualStrings("", s.permission(e2.permission).?.tool.command);
    try s.receive("{\"jsonrpc\":\"2.0\",\"id\":52,\"method\":\"session/request_permission\",\"params\":{\"sessionId\":\"sess-1\"," ++
        "\"toolCall\":{\"toolCallId\":\"c3\",\"title\":\"x\",\"rawInput\":\"text\"}," ++
        "\"options\":[{\"optionId\":\"yes\",\"name\":\"Allow\",\"kind\":\"allow_once\"}]}}");
    var e3 = try event(s);
    defer e3.deinit(testing.allocator);
    try testing.expectEqualStrings("", s.permission(e3.permission).?.tool.command);
}
