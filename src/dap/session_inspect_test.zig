//! Looking at a stop: the frames, threads, scopes, variables, watches and the debug console of `Session` (`inspect` and what follows). These tests are the
//! specification (`docs/ROADMAP.md`, "Toward daily use": the debug pane). The conversation before a stop is `session_test.zig`.
const std = @import("std");
const session = @import("session.zig");
const Session = session.Session;

const testing = std.testing;

const app: session.Launch = .{ .program = "/p/app", .args = &.{"--x"}, .cwd = "/p" };

const frames_json =
    \\{"stackFrames":[{"id":1000,"name":"app.add","line":4,"source":{"path":"/p/a.zig"}},{"id":1001,"name":"app.main","line":20,"source":{"path":"/p/a.zig"}},{"id":1002,"name":"start","line":0}],"totalFrames":3}
;
const scopes_json =
    \\{"scopes":[{"name":"Locals","variablesReference":11,"expensive":false},{"name":"Registers","variablesReference":12,"expensive":true}]}
;

/// The next message sent, which must be a request for `command` containing `contains`: its `seq`.
fn sentSeq(s: *Session, command: []const u8, contains: []const u8) !i64 {
    const body = s.takeOutgoing() orelse {
        std.debug.print("nothing was sent; expected {s} with {s}\n", .{ command, contains });
        return error.NothingSent;
    };
    defer testing.allocator.free(body);
    var want: [64]u8 = undefined;
    const needle = try std.fmt.bufPrint(&want, "\"command\":\"{s}\"", .{command});
    if (std.mem.indexOf(u8, body, needle) == null or std.mem.indexOf(u8, body, contains) == null) {
        std.debug.print("message: {s}\nshould be {s} with {s}\n", .{ body, command, contains });
        return error.WrongMessage;
    }
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, body, .{});
    defer parsed.deinit();
    return parsed.value.object.get("seq").?.integer;
}

fn expectNothingSent(s: *Session) !void {
    if (s.takeOutgoing()) |b| {
        defer testing.allocator.free(b);
        std.debug.print("unexpected message: {s}\n", .{b});
        return error.Unexpected;
    }
}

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

fn drain(s: *Session) void {
    while (s.takeOutgoing()) |b| testing.allocator.free(b);
}

/// Stopped at a breakpoint in thread 777, located (the existing conversation: requests 1 to 3, the stop's `stackTrace` is 4).
fn stopped() !Session {
    var s = Session.init(testing.allocator);
    errdefer s.deinit();
    try s.begin(app);
    try answer(&s, 1, "initialize", true, "{}");
    try event(&s, "initialized", "{}");
    try answer(&s, 3, "configurationDone", true, "null");
    try answer(&s, 2, "launch", true, "null");
    try event(&s, "stopped", "{\"reason\":\"breakpoint\",\"threadId\":777}");
    try answer(&s, 4, "stackTrace", true, "{\"stackFrames\":[{\"id\":1000,\"name\":\"app.add\",\"line\":4,\"source\":{\"path\":\"/p/a.zig\"}}]}");
    drain(&s);
    return s;
}

/// Stopped, inspected, the frames and threads answered: the scopes of frame 1000 are the next request, returned.
fn withFrames() !struct { s: Session, scopes_seq: i64 } {
    var s = try stopped();
    errdefer s.deinit();
    try testing.expect(try s.inspect());
    const frames_seq = try sentSeq(&s, "stackTrace", "\"levels\":100");
    const threads_seq = try sentSeq(&s, "threads", "");
    try answer(&s, threads_seq, "threads", true, "{\"threads\":[{\"id\":777,\"name\":\"main\"},{\"id\":778,\"name\":\"worker\"}]}");
    try answer(&s, frames_seq, "stackTrace", true, frames_json);
    const scopes_seq = try sentSeq(&s, "scopes", "\"frameId\":1000");
    return .{ .s = s, .scopes_seq = scopes_seq };
}

test "nothing is asked until inspect, and inspect does nothing when the program is not stopped" {
    var s = Session.init(testing.allocator);
    defer s.deinit();
    try testing.expect(!try s.inspect());
    try s.begin(app);
    drain(&s);
    try testing.expect(!try s.inspect());
    var t = try stopped();
    defer t.deinit();
    try expectNothingSent(&t); // the stop itself asked only for the top frame
    try testing.expectEqual(@as(usize, 0), t.frames.len);
}

test "inspect asks for the frames and the threads once per stop, and again for the next one" {
    var s = try stopped();
    defer s.deinit();
    try testing.expect(try s.inspect());
    _ = try sentSeq(&s, "stackTrace", "\"threadId\":777,\"levels\":100");
    _ = try sentSeq(&s, "threads", "");
    try expectNothingSent(&s);
    try testing.expect(try s.inspect()); // the same stop: nothing more
    try expectNothingSent(&s);
    try testing.expect(try s.resumeRun());
    drain(&s);
    try event(&s, "stopped", "{\"reason\":\"step\",\"threadId\":777}");
    drain(&s);
    try testing.expect(try s.inspect());
    _ = try sentSeq(&s, "stackTrace", "\"levels\":100");
}

test "the frames are kept innermost first, the first is selected, and the scopes of it are asked" {
    var w = try withFrames();
    defer w.s.deinit();
    const s = &w.s;
    try testing.expectEqual(@as(usize, 3), s.frames.len);
    try testing.expectEqual(@as(i64, 1000), s.frames[0].id);
    try testing.expectEqualStrings("app.add", s.frames[0].name);
    try testing.expectEqualStrings("/p/a.zig", s.frames[0].path);
    try testing.expectEqual(@as(usize, 4), s.frames[0].line);
    try testing.expectEqualStrings("app.main", s.frames[1].name);
    try testing.expectEqualStrings("", s.frames[2].path); // no source
    try testing.expectEqual(@as(usize, 0), s.selected_frame);
    try testing.expect(!s.frames_truncated);
    try testing.expectEqual(@as(usize, 2), s.threads.len);
    try testing.expectEqualStrings("worker", s.threads[1].name);
}

test "a stack the adapter has more of than was asked for is marked truncated" {
    var s = try stopped();
    defer s.deinit();
    try testing.expect(try s.inspect());
    const seq = try sentSeq(&s, "stackTrace", "");
    try answer(&s, seq, "stackTrace", true, "{\"stackFrames\":[{\"id\":1,\"name\":\"f\",\"line\":1}],\"totalFrames\":5000}");
    try testing.expect(s.frames_truncated);
    try testing.expectEqual(@as(usize, 1), s.frames.len);
}

test "the scopes arrive, and the variables of every scope that is not expensive are asked" {
    var w = try withFrames();
    defer w.s.deinit();
    const s = &w.s;
    try answer(s, w.scopes_seq, "scopes", true, scopes_json);
    try testing.expectEqual(@as(usize, 2), s.scopes.len);
    try testing.expectEqualStrings("Locals", s.scopes[0].name);
    try testing.expect(s.scopes[1].expensive);
    const vars_seq = try sentSeq(s, "variables", "\"variablesReference\":11");
    try expectNothingSent(s); // Registers is expensive: only when expanded
    try testing.expect(s.variablesOf(11) == null); // not yet
    try answer(s, vars_seq, "variables", true,
        \\{"variables":[{"name":"x","value":"5","type":"i32","variablesReference":0},{"name":"p","value":"{...}","type":"Point","variablesReference":21}]}
    );
    const vars = s.variablesOf(11).?;
    try testing.expectEqual(@as(usize, 2), vars.len);
    try testing.expectEqualStrings("x", vars[0].name);
    try testing.expectEqualStrings("5", vars[0].value);
    try testing.expectEqualStrings("i32", vars[0].type_name);
    try testing.expectEqual(@as(i64, 0), vars[0].reference);
    try testing.expectEqual(@as(i64, 21), vars[1].reference);
}

test "expand asks once for a variable's children, and keeps at most max_variables of them" {
    var w = try withFrames();
    defer w.s.deinit();
    const s = &w.s;
    try answer(s, w.scopes_seq, "scopes", true, scopes_json);
    drain(s);
    try testing.expect(try s.expand(21));
    const seq = try sentSeq(s, "variables", "\"variablesReference\":21");
    try testing.expect(try s.expand(21)); // asked already: nothing more
    try expectNothingSent(s);
    var json: std.ArrayList(u8) = .empty;
    defer json.deinit(testing.allocator);
    try json.appendSlice(testing.allocator, "{\"variables\":[");
    for (0..Session.max_variables + 50) |i| {
        if (i > 0) try json.append(testing.allocator, ',');
        try json.print(testing.allocator, "{{\"name\":\"f{d}\",\"value\":\"{d}\",\"variablesReference\":0}}", .{ i, i });
    }
    try json.appendSlice(testing.allocator, "]}");
    try answer(s, seq, "variables", true, json.items);
    try testing.expectEqual(@as(usize, Session.max_variables), s.variablesOf(21).?.len);
    try testing.expect(try s.expand(21)); // known: nothing more
    try expectNothingSent(s);
    try testing.expect(try s.expand(12)); // an expensive scope, asked for now
    _ = try sentSeq(s, "variables", "\"variablesReference\":12");
}

test "selecting another frame moves the location and asks its scopes; a frame that is not there changes nothing" {
    var w = try withFrames();
    defer w.s.deinit();
    const s = &w.s;
    try answer(s, w.scopes_seq, "scopes", true, scopes_json);
    drain(s);
    const stops = s.stops;
    try testing.expect(!try s.selectFrame(3));
    try testing.expectEqual(@as(usize, 0), s.selected_frame);
    try testing.expect(try s.selectFrame(1));
    try testing.expectEqual(@as(usize, 1), s.selected_frame);
    try testing.expectEqualStrings("app.main", s.location.?.name);
    try testing.expectEqual(@as(usize, 20), s.location.?.line);
    try testing.expectEqual(stops + 1, s.stops); // a host shows the new place
    try testing.expectEqual(@as(usize, 0), s.scopes.len); // the old frame's scopes are gone
    try testing.expect(s.variablesOf(11) == null);
    _ = try sentSeq(s, "scopes", "\"frameId\":1001");
}

test "going on clears what a stop had, keeps the watches, and a late answer is not taken for the new state" {
    var w = try withFrames();
    defer w.s.deinit();
    const s = &w.s;
    try s.addWatch("x + 1");
    drain(s);
    try testing.expect(try s.resumeRun());
    drain(s);
    try testing.expectEqual(@as(usize, 0), s.frames.len);
    try testing.expectEqual(@as(usize, 0), s.threads.len);
    try testing.expectEqual(@as(usize, 1), s.watches.items.len);
    try testing.expect(s.watches.items[0].value == null);
    try event(s, "continued", "{}");
    try answer(s, w.scopes_seq, "scopes", true, scopes_json); // answered after the program went on
    try testing.expectEqual(@as(usize, 0), s.scopes.len);
    try expectNothingSent(s);
}

test "watches: kept when added before a stop, evaluated in the selected frame at the stop, and a refusal is shown as such" {
    var s = try stopped();
    defer s.deinit();
    try s.addWatch("a");
    try s.addWatch("  b * 2  ");
    try s.addWatch("a"); // the same expression is one watch
    try testing.expectEqual(@as(usize, 2), s.watches.items.len);
    try testing.expectEqualStrings("b * 2", s.watches.items[1].expression);
    try expectNothingSent(&s); // not inspected: not asked
    try testing.expect(try s.inspect());
    const frames_seq = try sentSeq(&s, "stackTrace", "");
    _ = try sentSeq(&s, "threads", "");
    try answer(&s, frames_seq, "stackTrace", true, frames_json);
    _ = try sentSeq(&s, "scopes", "");
    const a_seq = try sentSeq(&s, "evaluate", "\"expression\":\"a\",\"frameId\":1000,\"context\":\"watch\"");
    const b_seq = try sentSeq(&s, "evaluate", "\"expression\":\"b * 2\"");
    try answer(&s, a_seq, "evaluate", true, "{\"result\":\"7\",\"type\":\"i32\",\"variablesReference\":0}");
    try answer(&s, b_seq, "evaluate", false, "{}");
    try testing.expectEqualStrings("7", s.watches.items[0].value.?);
    try testing.expectEqualStrings("i32", s.watches.items[0].type_name);
    try testing.expect(!s.watches.items[0].failed);
    try testing.expect(s.watches.items[1].failed);
    try testing.expectEqualStrings("nope", s.watches.items[1].value.?); // the adapter's message
    // a watch added now is evaluated at once; removing one works, and a bad index is false
    try s.addWatch("c");
    _ = try sentSeq(&s, "evaluate", "\"expression\":\"c\"");
    try testing.expect(s.removeWatch(0));
    try testing.expect(!s.removeWatch(9));
    try testing.expectEqual(@as(usize, 2), s.watches.items.len);
}

test "the limits of a watch: blank, too long, too many" {
    var s = Session.init(testing.allocator);
    defer s.deinit();
    try testing.expectError(error.EmptyExpression, s.addWatch("   "));
    var long: [Session.max_expression + 1]u8 = undefined;
    @memset(&long, 'a');
    try testing.expectError(error.ExpressionTooLong, s.addWatch(&long));
    var buf: [16]u8 = undefined;
    for (0..Session.max_watches) |i| try s.addWatch(try std.fmt.bufPrint(&buf, "w{d}", .{i}));
    try testing.expectError(error.TooManyWatches, s.addWatch("one more"));
    try testing.expectEqual(@as(usize, Session.max_watches), s.watches.items.len);
}

test "the debug console: the line typed, then the answer or the adapter's message; not when the program is not stopped" {
    var s = try stopped();
    defer s.deinit();
    try testing.expect(!try s.evaluateRepl("x")); // no frames yet
    var w = try withFrames();
    defer w.s.deinit();
    try testing.expect(try w.s.evaluateRepl("p.x + 1"));
    const seq = try sentSeq(&w.s, "evaluate", "\"expression\":\"p.x + 1\",\"frameId\":1000,\"context\":\"repl\"");
    try answer(&w.s, seq, "evaluate", true, "{\"result\":\"43\",\"variablesReference\":0}");
    try testing.expectEqual(@as(usize, 2), w.s.console.items.len);
    try testing.expect(w.s.console.items[0].input);
    try testing.expectEqualStrings("p.x + 1", w.s.console.items[0].text);
    try testing.expect(!w.s.console.items[1].input);
    try testing.expectEqualStrings("43", w.s.console.items[1].text);
    try testing.expect(try w.s.evaluateRepl("nonsense"));
    const bad = try sentSeq(&w.s, "evaluate", "nonsense");
    try answer(&w.s, bad, "evaluate", false, "{}");
    try testing.expectEqualStrings("nope", w.s.console.items[3].text);
    for (0..Session.max_console + 20) |_| {
        try testing.expect(try w.s.evaluateRepl("1"));
        drain(&w.s);
    }
    try testing.expect(w.s.console.items.len <= Session.max_console);
}

test "selecting a thread asks its stack, and only a thread the adapter listed" {
    var w = try withFrames();
    defer w.s.deinit();
    const s = &w.s;
    drain(s);
    try testing.expect(!try s.selectThread(999));
    try testing.expect(try s.selectThread(778));
    try testing.expectEqual(@as(usize, 0), s.frames.len);
    _ = try sentSeq(s, "stackTrace", "\"threadId\":778,\"levels\":100");
    try testing.expect(try s.stepOver()); // stepping goes to the selected thread
    _ = try sentSeq(s, "next", "\"threadId\":778");
}

test "answers with missing or odd fields never panic and leave what they cannot give empty" {
    var s = try stopped();
    defer s.deinit();
    try testing.expect(try s.inspect());
    const frames_seq = try sentSeq(&s, "stackTrace", "");
    const threads_seq = try sentSeq(&s, "threads", "");
    try answer(&s, threads_seq, "threads", true, "{\"threads\":[{\"id\":\"x\"},{\"name\":\"y\"},5,{\"id\":1}]}");
    try answer(&s, frames_seq, "stackTrace", true, "{\"stackFrames\":[null,{\"id\":1},{\"id\":2,\"source\":5,\"line\":\"x\",\"name\":7}]}");
    try testing.expect(s.frames.len <= 3);
    const seq = try sentSeq(&s, "scopes", "");
    try answer(&s, seq, "scopes", true, "{\"scopes\":[{\"name\":\"L\"},{\"variablesReference\":3},7]}");
    try answer(&s, 9999, "variables", true, "{}"); // nobody asked
    try s.receive("{\"type\":\"response\"}");
    try s.receive("not json");
}
