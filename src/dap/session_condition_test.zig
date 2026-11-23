//! Conditional breakpoints and logpoints in the session: `Session.setBreakpointSpecs` and what `setBreakpoints` carries (`condition`, `logMessage`). These tests are the
//! specification; the conversation before them is `session_test.zig`.
const std = @import("std");
const session = @import("session.zig");
const Session = session.Session;

const testing = std.testing;

const app: session.Launch = .{ .program = "/p/app", .args = &.{}, .cwd = "/p" };

fn answer(s: *Session, request_seq: i64, command: []const u8, body_json: []const u8) !void {
    const msg = try std.fmt.allocPrint(testing.allocator, "{{\"seq\":100,\"type\":\"response\",\"request_seq\":{d},\"success\":true,\"command\":\"{s}\",\"body\":{s}}}", .{ request_seq, command, body_json });
    defer testing.allocator.free(msg);
    try s.receive(msg);
}

fn event(s: *Session, name: []const u8) !void {
    const msg = try std.fmt.allocPrint(testing.allocator, "{{\"seq\":101,\"type\":\"event\",\"event\":\"{s}\",\"body\":{{}}}}", .{name});
    defer testing.allocator.free(msg);
    try s.receive(msg);
}

/// The next `setBreakpoints` request sent (the others are dropped): its text, to be freed.
fn takeSetBreakpoints(s: *Session) !?[]u8 {
    var found: ?[]u8 = null;
    while (s.takeOutgoing()) |b| {
        if (std.mem.indexOf(u8, b, "\"command\":\"setBreakpoints\"") != null) {
            if (found) |f| testing.allocator.free(f);
            found = b;
        } else testing.allocator.free(b);
    }
    return found;
}

fn expectBreakpointsSent(s: *Session, want: []const u8) !void {
    const body = (try takeSetBreakpoints(s)) orelse return error.NothingSent;
    defer testing.allocator.free(body);
    if (std.mem.indexOf(u8, body, want) == null) {
        std.debug.print("message: {s}\nshould contain: {s}\n", .{ body, want });
        return error.WrongMessage;
    }
}

/// The adapter is initialized, so a breakpoint set now goes out at once.
fn configured(s: *Session) !void {
    try s.begin(app);
    try answer(s, 1, "initialize", "{}");
    try event(s, "initialized");
    while (s.takeOutgoing()) |b| testing.allocator.free(b);
}

test "a condition and a log message go out with their breakpoint, and an empty one is left out" {
    var s = Session.init(testing.allocator);
    defer s.deinit();
    try configured(&s);
    try s.setBreakpointSpecs("/p/a.zig", &.{
        .{ .line = 4, .condition = "x > 3" },
        .{ .line = 9, .log_message = "hit {x}" },
        .{ .line = 12 },
        .{ .line = 15, .condition = "y", .log_message = "both" },
    });
    try expectBreakpointsSent(&s, "\"breakpoints\":[{\"line\":4,\"condition\":\"x > 3\"},{\"line\":9,\"logMessage\":\"hit {x}\"},{\"line\":12},{\"line\":15,\"condition\":\"y\",\"logMessage\":\"both\"}]");
}

test "quotes, backslashes and line breaks in a condition are escaped" {
    var s = Session.init(testing.allocator);
    defer s.deinit();
    try configured(&s);
    try s.setBreakpointSpecs("/p/a.zig", &.{.{ .line = 4, .condition = "name == \"a\\b\"\n" }});
    try expectBreakpointsSent(&s, "\"condition\":\"name == \\\"a\\\\b\\\"\\n\"");
}

test "set before the session begins: kept, and sent at `initialized` with the rest" {
    var s = Session.init(testing.allocator);
    defer s.deinit();
    try s.setBreakpointSpecs("/p/a.zig", &.{ .{ .line = 4, .condition = "x > 3" }, .{ .line = 5 } });
    try s.begin(app);
    try answer(&s, 1, "initialize", "{}");
    try event(&s, "initialized");
    try expectBreakpointsSent(&s, "\"breakpoints\":[{\"line\":4,\"condition\":\"x > 3\"},{\"line\":5}]");
}

test "setBreakpoints, with lines only, replaces the list and drops the details" {
    var s = Session.init(testing.allocator);
    defer s.deinit();
    try configured(&s);
    try s.setBreakpointSpecs("/p/a.zig", &.{.{ .line = 4, .condition = "x" }});
    try expectBreakpointsSent(&s, "\"condition\":\"x\"");
    try s.setBreakpoints("/p/a.zig", &.{ 4, 6 });
    const body = (try takeSetBreakpoints(&s)).?;
    defer testing.allocator.free(body);
    try testing.expect(std.mem.indexOf(u8, body, "\"breakpoints\":[{\"line\":4},{\"line\":6}]") != null);
    try testing.expect(std.mem.indexOf(u8, body, "condition") == null);
}

test "a detail longer than max_expression is refused and nothing changes" {
    var s = Session.init(testing.allocator);
    defer s.deinit();
    try configured(&s);
    try s.setBreakpointSpecs("/p/a.zig", &.{.{ .line = 4, .condition = "x" }});
    if (try takeSetBreakpoints(&s)) |sent| testing.allocator.free(sent);
    const long = try testing.allocator.alloc(u8, Session.max_expression + 1);
    defer testing.allocator.free(long);
    @memset(long, 'a');
    try testing.expectError(error.ExpressionTooLong, s.setBreakpointSpecs("/p/a.zig", &.{.{ .line = 4, .condition = long }}));
    try testing.expectError(error.ExpressionTooLong, s.setBreakpointSpecs("/p/a.zig", &.{.{ .line = 4, .log_message = long }}));
    try testing.expect((try takeSetBreakpoints(&s)) == null); // nothing was sent
    try testing.expectEqual(@as(usize, 0), s.unverifiedCount()); // and the list is as it was: the one breakpoint is still there
    try s.setBreakpointSpecs("/p/a.zig", &.{.{ .line = 4, .condition = "x" }}); // still fine to set
}
