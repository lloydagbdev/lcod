//! The ACP client against a real process: `tests/fake_acp.zig`, which does the scenario its first argument names (see its header). These
//! tests are the specification of that fake as well as of the join of `rpc.Client` and `Session`: the process is started, driven by `update`
//! and ended by `deinit`, and the conversation goes through real pipes, one JSON message per line.
const std = @import("std");
const rpc = @import("rpc");
const test_options = @import("test_options");
const session = @import("session.zig");
const client = @import("client.zig");

const testing = std.testing;

const Client = client.Client;

fn sleepMs(ms: u64) void {
    const d: std.Io.Clock.Duration = .{ .raw = .{ .nanoseconds = @intCast(ms * std.time.ns_per_ms) }, .clock = .awake };
    d.sleep(testing.io) catch {};
}

/// Starts the fake agent on `scenario`, or skips the test when the fake cannot be started (no such program on this machine).
fn start(scenario: []const u8) !*Client {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = std.Io.Dir.cwd().realPathFile(testing.io, test_options.fake_acp, &path_buf) catch @panic("the fake agent is not built");
    return Client.start(testing.allocator, testing.io, &.{ path_buf[0..n], scenario }, ".", null) catch return error.SkipZigTest;
}

/// Drives the client until an event comes (and returns it), for at most about two seconds.
fn next(c: *Client) !session.Event {
    var tries: usize = 0;
    while (tries < 400) : (tries += 1) {
        c.update();
        if (c.session.takeEvent()) |e| return e;
        if (c.gone) return error.AgentGone;
        sleepMs(5);
    }
    return error.TimedOut;
}

/// The next event must be of this tag; returns it (the caller `deinit`s it).
fn expect(c: *Client, comptime tag: std.meta.Tag(session.Event)) !session.Event {
    var e = try next(c);
    errdefer e.deinit(testing.allocator);
    if (e != tag) {
        std.debug.print("expected {s}, got {s}\n", .{ @tagName(tag), @tagName(e) });
        return error.WrongEvent;
    }
    return e;
}

/// Starts the scenario, says hello and opens a session at /work: everything up to a session that can take a prompt.
fn opened(scenario: []const u8) !*Client {
    const c = try start(scenario);
    errdefer c.deinit();
    try c.session.begin(.{});
    c.push();
    var a = try expect(c, .initialized);
    a.deinit(testing.allocator);
    try testing.expectEqual(session.State.ready, c.session.state);
    try c.session.newSession("/work");
    c.push();
    var b = try expect(c, .session_ready);
    defer b.deinit(testing.allocator);
    try testing.expectEqualStrings("fake-1", b.session_ready);
    return c;
}

test "chat: a prompt is answered with thought, text in pieces and an end of turn" {
    const c = try opened("chat");
    defer c.deinit();
    try c.session.prompt(&.{.{ .text = "hi" }});
    c.push();
    var t = try expect(c, .agent_thought);
    defer t.deinit(testing.allocator);
    try testing.expectEqualStrings("thinking", t.agent_thought);
    var a = try expect(c, .agent_text);
    defer a.deinit(testing.allocator);
    var b = try expect(c, .agent_text);
    defer b.deinit(testing.allocator);
    const said = try std.mem.concat(testing.allocator, u8, &.{ a.agent_text, b.agent_text });
    defer testing.allocator.free(said);
    try testing.expectEqualStrings("Hello world", said);
    var end = try expect(c, .stopped);
    defer end.deinit(testing.allocator);
    try testing.expectEqual(session.StopReason.end_turn, end.stopped);
}

test "echo: the text blocks of a prompt come back in one message, joined with a bar" {
    const c = try opened("echo");
    defer c.deinit();
    try c.session.prompt(&.{ .{ .text = "context" }, .{ .text = "question" } });
    c.push();
    var a = try expect(c, .agent_text);
    defer a.deinit(testing.allocator);
    try testing.expectEqualStrings("context|question", a.agent_text);
    var end = try expect(c, .stopped);
    defer end.deinit(testing.allocator);
    try testing.expectEqual(session.StopReason.end_turn, end.stopped);
}

test "edit, allowed: the diff is shown, the permission is answered, the write is held and answered, the call completes" {
    const c = try opened("edit");
    defer c.deinit();
    try c.session.prompt(&.{.{ .text = "change a" }});
    c.push();
    var call = try expect(c, .tool_call);
    defer call.deinit(testing.allocator);
    try testing.expectEqual(session.ToolKind.edit, call.tool_call.kind);
    try testing.expectEqualStrings("/work/a.txt", call.tool_call.diffs[0].path);

    var ask = try expect(c, .permission);
    defer ask.deinit(testing.allocator);
    const p = c.session.permission(ask.permission).?;
    try testing.expectEqual(@as(usize, 2), p.options.len);
    try c.session.answerPermission(ask.permission, .{ .select = "yes" });
    c.push();

    var write = try expect(c, .write_file);
    defer write.deinit(testing.allocator);
    const w = c.session.fileWrite(write.write_file).?;
    try testing.expectEqualStrings("/work/a.txt", w.path);
    try testing.expectEqualStrings("b", w.content);
    try c.session.answerWrite(write.write_file, true);
    c.push();

    var done = try expect(c, .tool_call);
    defer done.deinit(testing.allocator);
    try testing.expectEqual(session.ToolStatus.completed, done.tool_call.status);
    try testing.expectEqualStrings("c1", done.tool_call.id);
    var end = try expect(c, .stopped);
    defer end.deinit(testing.allocator);
    try testing.expectEqual(session.StopReason.end_turn, end.stopped);
}

test "edit, refused: the default answer is no, nothing is written, the call fails" {
    const c = try opened("edit");
    defer c.deinit();
    try c.session.prompt(&.{.{ .text = "change a" }});
    c.push();
    var call = try expect(c, .tool_call);
    call.deinit(testing.allocator);
    var ask = try expect(c, .permission);
    defer ask.deinit(testing.allocator);
    try c.session.refusePermission(ask.permission);
    c.push();
    var failed = try expect(c, .tool_call);
    defer failed.deinit(testing.allocator);
    try testing.expectEqual(session.ToolStatus.failed, failed.tool_call.status);
    var end = try expect(c, .stopped); // no write request came in between
    defer end.deinit(testing.allocator);
    try testing.expectEqual(session.StopReason.end_turn, end.stopped);
}

test "edit, the write is refused by the editor: the agent hears an error and the call fails" {
    const c = try opened("edit");
    defer c.deinit();
    try c.session.prompt(&.{.{ .text = "change a" }});
    c.push();
    var call = try expect(c, .tool_call);
    call.deinit(testing.allocator);
    var ask = try expect(c, .permission);
    defer ask.deinit(testing.allocator);
    try c.session.answerPermission(ask.permission, .{ .select = "yes" });
    c.push();
    var write = try expect(c, .write_file);
    defer write.deinit(testing.allocator);
    try c.session.answerWrite(write.write_file, false);
    c.push();
    var failed = try expect(c, .tool_call);
    defer failed.deinit(testing.allocator);
    try testing.expectEqual(session.ToolStatus.failed, failed.tool_call.status);
}

test "slow: cancel stops the turn, and the prompt ends cancelled" {
    const c = try opened("slow");
    defer c.deinit();
    try c.session.prompt(&.{.{ .text = "think" }});
    c.push();
    var a = try expect(c, .agent_text);
    defer a.deinit(testing.allocator);
    try testing.expectEqualStrings("waiting", a.agent_text);
    c.session.cancel();
    c.push();
    var end = try expect(c, .stopped);
    defer end.deinit(testing.allocator);
    try testing.expectEqual(session.StopReason.cancelled, end.stopped);
    try testing.expect(!c.session.turn_running);
}

test "read: the agent's read request is answered from what the editor holds" {
    const c = try opened("read");
    defer c.deinit();
    try c.session.prompt(&.{.{ .text = "read it" }});
    c.push();
    var ask = try expect(c, .read_file);
    defer ask.deinit(testing.allocator);
    try testing.expectEqualStrings("/work/in.txt", c.session.fileRead(ask.read_file).?.path);
    try c.session.answerRead(ask.read_file, "unsaved text");
    c.push();
    var a = try expect(c, .agent_text);
    defer a.deinit(testing.allocator);
    try testing.expectEqualStrings("read: ", a.agent_text);
    var b = try expect(c, .agent_text);
    defer b.deinit(testing.allocator);
    try testing.expectEqualStrings("unsaved text", b.agent_text);
}

test "read: a file that is not there is an error the agent can read" {
    const c = try opened("read");
    defer c.deinit();
    try c.session.prompt(&.{.{ .text = "read it" }});
    c.push();
    var ask = try expect(c, .read_file);
    defer ask.deinit(testing.allocator);
    try c.session.answerRead(ask.read_file, null);
    c.push();
    var a = try expect(c, .agent_text);
    defer a.deinit(testing.allocator);
    var b = try expect(c, .agent_text);
    defer b.deinit(testing.allocator);
    try testing.expectEqualStrings("none", b.agent_text);
}

test "load: the history is replayed, then the session is open" {
    const c = try start("load");
    defer c.deinit();
    try c.session.begin(.{});
    c.push();
    var init_done = try expect(c, .initialized);
    init_done.deinit(testing.allocator);
    try testing.expect(c.session.can_load);
    try c.session.loadSession("old-1", "/work");
    c.push();
    var a = try expect(c, .user_text);
    defer a.deinit(testing.allocator);
    try testing.expectEqualStrings("old question", a.user_text);
    var b = try expect(c, .agent_text);
    defer b.deinit(testing.allocator);
    try testing.expectEqualStrings("old answer", b.agent_text);
    var loaded = try expect(c, .session_loaded);
    loaded.deinit(testing.allocator);
    try testing.expectEqualStrings("old-1", c.session.session_id.?);
}

test "noise: lines that are not messages before the handshake do not stop it" {
    const c = try start("noise");
    defer c.deinit();
    try c.session.begin(.{});
    c.push();
    var e = try expect(c, .initialized);
    e.deinit(testing.allocator);
    try testing.expectEqual(session.State.ready, c.session.state);
    try testing.expect(!c.gone);
}

test "die: an agent that exits in the middle of a turn leaves a dead session, not a hang" {
    const c = try opened("die");
    defer c.deinit();
    try c.session.prompt(&.{.{ .text = "go" }});
    c.push();
    var tries: usize = 0;
    while (!c.gone and tries < 400) : (tries += 1) {
        c.update();
        sleepMs(5);
    }
    try testing.expect(c.gone);
    try testing.expectEqual(session.State.dead, c.session.state);
}

test "a program that is not there is not started" {
    try testing.expectError(error.FileNotFound, Client.start(testing.allocator, testing.io, &.{"/nonexistent/agent-that-is-not-there"}, ".", null));
}
