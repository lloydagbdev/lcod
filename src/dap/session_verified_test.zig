//! Whether the adapter placed each breakpoint (`verified` in the `setBreakpoints` answer, and the `breakpoint` event that changes it later): `Session.breakpointVerified`
//! and `unverifiedCount`. A breakpoint in a file the program does not contain (the case that looked like "the debugger runs and never stops") is the one the adapter
//! says is not verified. These tests are the specification; the conversation before them is `session_test.zig`.
const std = @import("std");
const session = @import("session.zig");
const Session = session.Session;

const testing = std.testing;

const app: session.Launch = .{ .program = "/p/app", .args = &.{}, .cwd = "/p" };

fn answer(s: *Session, request_seq: i64, command: []const u8, success: bool, body_json: []const u8) !void {
    const msg = try std.fmt.allocPrint(testing.allocator, "{{\"seq\":100,\"type\":\"response\",\"request_seq\":{d},\"success\":{s},\"command\":\"{s}\",\"message\":\"nope\",\"body\":{s}}}", .{ request_seq, if (success) "true" else "false", command, body_json });
    defer testing.allocator.free(msg);
    try s.receive(msg);
}

fn event(s: *Session, name: []const u8, body_json: []const u8) !void {
    const msg = try std.fmt.allocPrint(testing.allocator, "{{\"seq\":101,\"type\":\"event\",\"event\":\"{s}\",\"body\":{s}}}", .{ name, body_json });
    defer testing.allocator.free(msg);
    try s.receive(msg);
}

/// Empties the outgoing queue; the `seq` of the `setBreakpoints` requests in it, in order (at most 4).
fn takeBreakpointRequests(s: *Session, out: *[4]i64) !usize {
    var n: usize = 0;
    while (s.takeOutgoing()) |b| {
        defer testing.allocator.free(b);
        if (std.mem.indexOf(u8, b, "\"command\":\"setBreakpoints\"") == null) continue;
        var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, b, .{});
        defer parsed.deinit();
        out[n] = parsed.value.object.get("seq").?.integer;
        n += 1;
    }
    return n;
}

/// Breakpoints 3, 7 and 8 set in /p/a.zig before the session begins, the adapter initialized: the `setBreakpoints` request's seq is returned.
fn started(s: *Session) !i64 {
    try s.setBreakpoints("/p/a.zig", &.{ 3, 7, 8 });
    try s.begin(app);
    try answer(s, 1, "initialize", true, "{}");
    try event(s, "initialized", "{}");
    var seqs: [4]i64 = undefined;
    const n = try takeBreakpointRequests(s, &seqs);
    try testing.expectEqual(@as(usize, 1), n);
    return seqs[0];
}

const answer_json =
    \\{"breakpoints":[{"id":1,"verified":true,"line":3},{"id":2,"verified":false,"line":7},{"id":3,"verified":false,"line":8}]}
;

test "until the adapter answers, nothing is known to be wrong: every breakpoint counts as verified" {
    var s = Session.init(testing.allocator);
    defer s.deinit();
    _ = try started(&s);
    try testing.expect(s.breakpointVerified("/p/a.zig", 7));
    try testing.expectEqual(@as(usize, 0), s.unverifiedCount());
}

test "the answer says which breakpoints the adapter placed" {
    var s = Session.init(testing.allocator);
    defer s.deinit();
    const seq = try started(&s);
    try answer(&s, seq, "setBreakpoints", true, answer_json);
    try testing.expect(s.breakpointVerified("/p/a.zig", 3));
    try testing.expect(!s.breakpointVerified("/p/a.zig", 7));
    try testing.expect(!s.breakpointVerified("/p/a.zig", 8));
    try testing.expectEqual(@as(usize, 2), s.unverifiedCount());
    // what was never set, and another file, are not unverified
    try testing.expect(s.breakpointVerified("/p/a.zig", 5));
    try testing.expect(s.breakpointVerified("/p/b.zig", 7));
}

test "a breakpoint event with the id of one makes it verified (the adapter resolved it after the program loaded)" {
    var s = Session.init(testing.allocator);
    defer s.deinit();
    const seq = try started(&s);
    try answer(&s, seq, "setBreakpoints", true, answer_json);
    try event(&s, "breakpoint", "{\"reason\":\"changed\",\"breakpoint\":{\"id\":2,\"verified\":true,\"line\":7}}");
    try testing.expect(s.breakpointVerified("/p/a.zig", 7));
    try testing.expect(!s.breakpointVerified("/p/a.zig", 8));
    try testing.expectEqual(@as(usize, 1), s.unverifiedCount());
    // and the other way round
    try event(&s, "breakpoint", "{\"reason\":\"changed\",\"breakpoint\":{\"id\":1,\"verified\":false,\"line\":3}}");
    try testing.expect(!s.breakpointVerified("/p/a.zig", 3));
    try testing.expectEqual(@as(usize, 2), s.unverifiedCount());
    // an id nobody has, a breakpoint with no id, and a malformed event change nothing
    try event(&s, "breakpoint", "{\"reason\":\"changed\",\"breakpoint\":{\"id\":99,\"verified\":true}}");
    try event(&s, "breakpoint", "{\"reason\":\"new\",\"breakpoint\":{\"verified\":true}}");
    try event(&s, "breakpoint", "{\"reason\":\"changed\"}");
    try event(&s, "breakpoint", "{\"breakpoint\":7}");
    try testing.expectEqual(@as(usize, 2), s.unverifiedCount());
}

test "a failed answer, a shorter one and an entry of the wrong shape leave the rest unknown, never unverified" {
    var s = Session.init(testing.allocator);
    defer s.deinit();
    const seq = try started(&s);
    try answer(&s, seq, "setBreakpoints", false, "null");
    try testing.expectEqual(@as(usize, 0), s.unverifiedCount());
    try s.setBreakpoints("/p/a.zig", &.{ 3, 7, 8 }); // sent again: the adapter has said initialized
    var seqs: [4]i64 = undefined;
    try testing.expectEqual(@as(usize, 1), try takeBreakpointRequests(&s, &seqs));
    try answer(&s, seqs[0], "setBreakpoints", true, "{\"breakpoints\":[{\"id\":1,\"verified\":false}]}"); // one entry for three lines
    try testing.expect(!s.breakpointVerified("/p/a.zig", 3));
    try testing.expect(s.breakpointVerified("/p/a.zig", 7));
    try testing.expect(s.breakpointVerified("/p/a.zig", 8));
    try s.setBreakpoints("/p/a.zig", &.{3});
    try testing.expectEqual(@as(usize, 1), try takeBreakpointRequests(&s, &seqs));
    try answer(&s, seqs[0], "setBreakpoints", true, "{\"breakpoints\":[7,\"x\",null]}");
    try testing.expectEqual(@as(usize, 0), s.unverifiedCount());
    try answer(&s, 9999, "setBreakpoints", true, answer_json); // an answer to a request nobody made
    try testing.expectEqual(@as(usize, 0), s.unverifiedCount());
}

test "setting a file's breakpoints again forgets what was said about it; an answer to the old request is dropped" {
    var s = Session.init(testing.allocator);
    defer s.deinit();
    const first = try started(&s);
    try answer(&s, first, "setBreakpoints", true, answer_json);
    try testing.expectEqual(@as(usize, 2), s.unverifiedCount());
    try s.setBreakpoints("/p/a.zig", &.{ 3, 8 }); // the user moved one
    var seqs: [4]i64 = undefined;
    try testing.expectEqual(@as(usize, 1), try takeBreakpointRequests(&s, &seqs));
    try testing.expectEqual(@as(usize, 0), s.unverifiedCount()); // unknown until it answers
    try answer(&s, first, "setBreakpoints", true, answer_json); // the old answer arrives late: not applied
    try testing.expectEqual(@as(usize, 0), s.unverifiedCount());
    try answer(&s, seqs[0], "setBreakpoints", true, "{\"breakpoints\":[{\"id\":1,\"verified\":true},{\"id\":4,\"verified\":false}]}");
    try testing.expect(s.breakpointVerified("/p/a.zig", 3));
    try testing.expect(!s.breakpointVerified("/p/a.zig", 8));
    try testing.expect(s.breakpointVerified("/p/a.zig", 7)); // no longer set
    try testing.expectEqual(@as(usize, 1), s.unverifiedCount());
}

test "an empty list clears the file's record, and a new session starts knowing nothing" {
    var s = Session.init(testing.allocator);
    defer s.deinit();
    const seq = try started(&s);
    try answer(&s, seq, "setBreakpoints", true, answer_json);
    try s.setBreakpoints("/p/a.zig", &.{});
    var seqs: [4]i64 = undefined;
    _ = try takeBreakpointRequests(&s, &seqs);
    try testing.expectEqual(@as(usize, 0), s.unverifiedCount());
    try s.setBreakpoints("/p/a.zig", &.{ 3, 7, 8 });
    _ = try takeBreakpointRequests(&s, &seqs);
    try answer(&s, seqs[0], "setBreakpoints", true, answer_json);
    try testing.expectEqual(@as(usize, 2), s.unverifiedCount());
    try s.begin(app); // starting again (the earlier run is over)
    try testing.expectEqual(@as(usize, 0), s.unverifiedCount());
}
