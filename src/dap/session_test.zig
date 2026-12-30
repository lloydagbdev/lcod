//! The debug-adapter session: the conversation as `lldb-dap` has it, message by message. These tests are the specification; the
//! implementation is in `session.zig`.
const std = @import("std");
const session = @import("session.zig");
const Session = session.Session;
const State = session.State;

const testing = std.testing;

const app: session.Launch = .{ .program = "/p/app", .args = &.{"--x"}, .cwd = "/p" };

fn expectSent(s: *Session, contains: []const u8) !void {
    const body = s.takeOutgoing() orelse {
        std.debug.print("nothing was sent; expected: {s}\n", .{contains});
        return error.NothingSent;
    };
    defer testing.allocator.free(body);
    if (std.mem.indexOf(u8, body, contains) == null) {
        std.debug.print("message: {s}\nshould contain: {s}\n", .{ body, contains });
        return error.WrongMessage;
    }
}

fn expectNothingSent(s: *Session) !void {
    if (s.takeOutgoing()) |b| {
        defer testing.allocator.free(b);
        std.debug.print("unexpected message: {s}\n", .{b});
        return error.Unexpected;
    }
}

/// The adapter's answer to its request number `request_seq`.
fn answer(s: *Session, request_seq: i64, command: []const u8, success: bool, body_json: []const u8) !void {
    const msg = try std.fmt.allocPrint(testing.allocator, "{{\"seq\":100,\"type\":\"response\",\"request_seq\":{d},\"success\":{s},\"command\":\"{s}\",\"body\":{s}}}", .{ request_seq, if (success) "true" else "false", command, body_json });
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

/// A session that has launched, been configured and is running: requests 1 (initialize), 2 (launch) and 3 (configurationDone) were sent.
fn running() !Session {
    var s = Session.init(testing.allocator);
    errdefer s.deinit();
    try s.begin(app);
    try answer(&s, 1, "initialize", true, "{}");
    try event(&s, "initialized", "{}");
    try answer(&s, 3, "configurationDone", true, "null");
    try answer(&s, 2, "launch", true, "null");
    drain(&s);
    return s;
}

/// The same, stopped at a breakpoint in thread 777 and located.
fn stopped() !Session {
    var s = try running();
    errdefer s.deinit();
    try event(&s, "stopped", "{\"reason\":\"breakpoint\",\"threadId\":777,\"allThreadsStopped\":true}");
    try answer(&s, 4, "stackTrace", true, "{\"stackFrames\":[{\"id\":1,\"name\":\"app.add\",\"line\":4,\"column\":19,\"source\":{\"name\":\"a.zig\",\"path\":\"/p/a.zig\"}}]}");
    drain(&s);
    return s;
}

test "begin sends initialize, in the shape the adapter expects, and the state is starting" {
    var s = Session.init(testing.allocator);
    defer s.deinit();
    try testing.expectEqual(State.idle, s.state);
    try s.begin(app);
    try testing.expectEqual(State.starting, s.state);
    try expectSent(&s, "\"seq\":1,\"type\":\"request\",\"command\":\"initialize\",\"arguments\":{");
    try testing.expect(s.takeOutgoing() == null);
    // (the shape: who we are, lines and columns from 1, paths as paths)
    var again = Session.init(testing.allocator);
    defer again.deinit();
    try again.begin(app);
    try expectSent(&again, "\"clientID\":\"lcod\"");
    var third = Session.init(testing.allocator);
    defer third.deinit();
    try third.begin(app);
    try expectSent(&third, "\"linesStartAt1\":true");
}

test "the initialize response makes launch go out at once, without waiting for its response" {
    var s = Session.init(testing.allocator);
    defer s.deinit();
    try s.begin(app);
    drain(&s);
    try answer(&s, 1, "initialize", true, "{\"supportsConfigurationDoneRequest\":true}");
    try expectSent(&s, "\"seq\":2,\"type\":\"request\",\"command\":\"launch\",\"arguments\":{\"program\":\"/p/app\",\"args\":[\"--x\"],\"cwd\":\"/p\",\"stopOnEntry\":false}");
    try expectNothingSent(&s); // nothing else until the adapter says `initialized`
    try testing.expectEqual(State.starting, s.state);
}

test "a launch that leaves child processes alone says so to the adapter" {
    var s = Session.init(testing.allocator);
    defer s.deinit();
    var launch = app;
    launch.child_processes = false;
    try s.begin(launch);
    drain(&s);
    try answer(&s, 1, "initialize", true, "{}");
    try expectSent(&s, "\"stopOnEntry\":false,\"subProcess\":false}");
}

test "the initialized event sends the breakpoints, one request per file, and then configurationDone" {
    var s = Session.init(testing.allocator);
    defer s.deinit();
    try s.setBreakpoints("/p/a.zig", &.{ 4, 9 }); // set before the debugging starts
    try s.setBreakpoints("/p/b.zig", &.{12});
    try s.setBreakpoints("/p/c.zig", &.{}); // nothing there, and nothing to clear yet
    try s.setBreakpoints("/p/b.zig", &.{ 12, 20 }); // replaces the earlier list for b
    try s.begin(app);
    drain(&s); // initialize
    try answer(&s, 1, "initialize", true, "{}");
    drain(&s); // launch
    try event(&s, "initialized", "{}");
    try expectSent(&s, "\"command\":\"setBreakpoints\",\"arguments\":{\"source\":{\"path\":\"/p/a.zig\"},\"breakpoints\":[{\"line\":4},{\"line\":9}]");
    try expectSent(&s, "\"source\":{\"path\":\"/p/b.zig\"},\"breakpoints\":[{\"line\":12},{\"line\":20}]");
    try expectSent(&s, "\"command\":\"configurationDone\"");
    try expectNothingSent(&s);
}

test "breakpoints set once it is configured go out at once, and an empty list clears the file" {
    var s = try running();
    defer s.deinit();
    try s.setBreakpoints("/p/a.zig", &.{7});
    try expectSent(&s, "\"source\":{\"path\":\"/p/a.zig\"},\"breakpoints\":[{\"line\":7}]");
    try s.setBreakpoints("/p/a.zig", &.{});
    try expectSent(&s, "\"source\":{\"path\":\"/p/a.zig\"},\"breakpoints\":[]");
    try expectNothingSent(&s);
}

test "the state is running once launch is answered, and a failed launch ends it with the adapter's message" {
    var s = Session.init(testing.allocator);
    defer s.deinit();
    try s.begin(app);
    try answer(&s, 1, "initialize", true, "{}");
    try event(&s, "initialized", "{}");
    try testing.expectEqual(State.starting, s.state); // not running until launch is answered
    try answer(&s, 3, "configurationDone", true, "null");
    try testing.expectEqual(State.starting, s.state);
    try answer(&s, 2, "launch", true, "null");
    try testing.expectEqual(State.running, s.state);

    var bad = Session.init(testing.allocator);
    defer bad.deinit();
    try bad.begin(app);
    try answer(&bad, 1, "initialize", true, "{}");
    const msg = "{\"seq\":9,\"type\":\"response\",\"request_seq\":2,\"success\":false,\"command\":\"launch\",\"message\":\"no such file: /p/app\"}";
    try bad.receive(msg);
    try testing.expectEqual(State.ended, bad.state);
    try testing.expectEqualStrings("no such file: /p/app", bad.failure);
}

test "a stop asks for the top frame of its thread, and the answer is the location" {
    var s = try running();
    defer s.deinit();
    try event(&s, "stopped", "{\"reason\":\"breakpoint\",\"threadId\":777,\"allThreadsStopped\":true}");
    try testing.expectEqual(State.stopped, s.state);
    try testing.expect(s.location == null); // not known yet
    try testing.expectEqualStrings("breakpoint", s.reason);
    try expectSent(&s, "\"command\":\"stackTrace\",\"arguments\":{\"threadId\":777,\"levels\":1}");
    try testing.expectEqual(@as(u64, 0), s.stops);
    try answer(&s, 4, "stackTrace", true, "{\"stackFrames\":[{\"id\":1,\"name\":\"app.add\",\"line\":4,\"column\":19,\"source\":{\"name\":\"a.zig\",\"path\":\"/p/a.zig\"}}]}");
    const at = s.location.?;
    try testing.expectEqualStrings("/p/a.zig", at.path);
    try testing.expectEqual(@as(usize, 4), at.line);
    try testing.expectEqualStrings("app.add", at.name);
    try testing.expectEqual(@as(u64, 1), s.stops);
}

test "a frame with no source has an empty path, and an answer with no frames is no location" {
    var s = try running();
    defer s.deinit();
    try event(&s, "stopped", "{\"reason\":\"step\",\"threadId\":5}");
    try answer(&s, 4, "stackTrace", true, "{\"stackFrames\":[{\"id\":1,\"name\":\"libc.start\",\"line\":0,\"column\":0}]}");
    try testing.expectEqualStrings("", s.location.?.path);
    try testing.expectEqualStrings("libc.start", s.location.?.name);
    try event(&s, "stopped", "{\"reason\":\"step\",\"threadId\":5}");
    try answer(&s, 5, "stackTrace", true, "{\"stackFrames\":[]}");
    try testing.expect(s.location == null);
    try testing.expectEqual(State.stopped, s.state);
}

test "stepping and continuing go to the stopped thread, and only when stopped" {
    var s = try stopped();
    defer s.deinit();
    try testing.expect(try s.stepOver());
    try expectSent(&s, "\"command\":\"next\",\"arguments\":{\"threadId\":777}");
    try testing.expect(try s.stepIn());
    try expectSent(&s, "\"command\":\"stepIn\",\"arguments\":{\"threadId\":777}");
    try testing.expect(try s.stepOut());
    try expectSent(&s, "\"command\":\"stepOut\",\"arguments\":{\"threadId\":777}");
    try testing.expect(try s.resumeRun());
    try expectSent(&s, "\"command\":\"continue\",\"arguments\":{\"threadId\":777}");
    // the adapter says the program runs again: the location goes, and the commands are refused until the next stop
    try event(&s, "continued", "{\"threadId\":777,\"allThreadsContinued\":true}");
    try testing.expectEqual(State.running, s.state);
    try testing.expect(s.location == null);
    try testing.expect(!(try s.stepOver()));
    try testing.expect(!(try s.stepIn()));
    try testing.expect(!(try s.stepOut()));
    try testing.expect(!(try s.resumeRun()));
    try expectNothingSent(&s);
}

test "a stop after a step is located again, and the stops are counted" {
    var s = try stopped();
    defer s.deinit();
    try testing.expectEqual(@as(u64, 1), s.stops);
    try testing.expect(try s.stepOver());
    drain(&s);
    try event(&s, "continued", "{\"threadId\":777}");
    try event(&s, "stopped", "{\"reason\":\"step\",\"threadId\":777}");
    try testing.expectEqualStrings("step", s.reason);
    try expectSent(&s, "\"command\":\"stackTrace\"");
    try answer(&s, 6, "stackTrace", true, "{\"stackFrames\":[{\"id\":2,\"name\":\"app.add\",\"line\":5,\"column\":5,\"source\":{\"path\":\"/p/a.zig\"}}]}");
    try testing.expectEqual(@as(usize, 5), s.location.?.line);
    try testing.expectEqual(@as(u64, 2), s.stops);
}

test "terminated and exited end it, the exit code is kept, and the client says disconnect" {
    var s = try stopped();
    defer s.deinit();
    try event(&s, "exited", "{\"exitCode\":3}");
    try testing.expectEqual(@as(?i64, 3), s.exit_code);
    try event(&s, "terminated", "{}");
    try testing.expectEqual(State.ended, s.state);
    try expectSent(&s, "\"command\":\"disconnect\"");
    try testing.expect(!(try s.resumeRun()));
    try testing.expect(!(try s.stepOver()));
}

test "terminate asks the adapter to end the program and ends at once; before starting it does nothing" {
    var idle = Session.init(testing.allocator);
    defer idle.deinit();
    try idle.terminate();
    try testing.expect(idle.takeOutgoing() == null);
    try testing.expectEqual(State.idle, idle.state);

    var s = try stopped();
    defer s.deinit();
    try s.terminate();
    try expectSent(&s, "\"command\":\"disconnect\",\"arguments\":{\"terminateDebuggee\":true}");
    try testing.expectEqual(State.ended, s.state);
    try s.terminate(); // already ended: nothing more
    try expectNothingSent(&s);
}

test "what the program prints is kept in order, and the adapter's own console chatter is not" {
    var s = try running();
    defer s.deinit();
    try event(&s, "output", "{\"category\":\"console\",\"output\":\"To get started with the debug console...\\r\\n\"}");
    try event(&s, "output", "{\"category\":\"stdout\",\"output\":\"total 3\\n\"}");
    try event(&s, "output", "{\"category\":\"important\",\"output\":\"warning: no plugin for zig\"}");
    try event(&s, "output", "{\"category\":\"stderr\",\"output\":\"oops\"}");
    try event(&s, "output", "{\"output\":\"no category: console by default\"}");
    const a = s.takeOutput().?;
    defer testing.allocator.free(a);
    try testing.expectEqualStrings("total 3\n", a);
    const b = s.takeOutput().?;
    defer testing.allocator.free(b);
    try testing.expectEqualStrings("oops", b);
    try testing.expect(s.takeOutput() == null);
}

test "only the last 100 pieces of output are kept" {
    var s = try running();
    defer s.deinit();
    for (0..150) |i| {
        const body = try std.fmt.allocPrint(testing.allocator, "{{\"category\":\"stdout\",\"output\":\"line {d}\"}}", .{i});
        defer testing.allocator.free(body);
        try event(&s, "output", body);
    }
    const first = s.takeOutput().?;
    defer testing.allocator.free(first);
    try testing.expectEqualStrings("line 50", first);
    var n: usize = 1;
    while (s.takeOutput()) |piece| : (n += 1) testing.allocator.free(piece);
    try testing.expectEqual(@as(usize, 100), n);
}

test "a request of the adapter's own is refused, not left waiting" {
    var s = try running();
    defer s.deinit();
    try s.receive("{\"seq\":7,\"type\":\"request\",\"command\":\"runInTerminal\",\"arguments\":{\"args\":[\"/p/app\"]}}");
    try expectSent(&s, "\"type\":\"response\",\"request_seq\":7,\"success\":false,\"command\":\"runInTerminal\"");
}

test "answers nobody asked for, and things that are not messages, are ignored" {
    var s = try running();
    defer s.deinit();
    try answer(&s, 999, "next", true, "{}");
    try s.receive("not json");
    try s.receive("{\"type\":\"banana\"}");
    try s.receive("{\"seq\":3,\"type\":\"event\",\"event\":\"somethingNew\",\"body\":{}}");
    try testing.expectEqual(State.running, s.state);
    try expectNothingSent(&s);
}

test "a whole run, in the order lldb-dap sent it" {
    var s = Session.init(testing.allocator);
    defer s.deinit();
    try s.setBreakpoints("/p/hello.zig", &.{4});
    try s.begin(.{ .program = "/p/hello", .cwd = "/p" });
    try expectSent(&s, "\"command\":\"initialize\"");
    try answer(&s, 1, "initialize", true, "{\"supportsConfigurationDoneRequest\":true,\"supportsRestartRequest\":false}");
    try expectSent(&s, "\"command\":\"launch\"");
    // output and module events come before `initialized`
    try event(&s, "output", "{\"category\":\"console\",\"output\":\"To get started...\"}");
    try event(&s, "module", "{\"reason\":\"new\",\"module\":{\"id\":\"1\",\"name\":\"hello\"}}");
    try testing.expectEqual(State.starting, s.state);
    try event(&s, "initialized", "{}");
    try expectSent(&s, "\"command\":\"setBreakpoints\"");
    try expectSent(&s, "\"command\":\"configurationDone\"");
    try answer(&s, 3, "setBreakpoints", true, "{\"breakpoints\":[{\"id\":1,\"verified\":true,\"line\":4}]}");
    try event(&s, "breakpoint", "{\"reason\":\"changed\",\"breakpoint\":{\"id\":1,\"verified\":true,\"line\":4}}");
    try event(&s, "process", "{\"name\":\"/p/hello\",\"systemProcessId\":121065,\"isLocalProcess\":true,\"startMethod\":\"launch\"}");
    try answer(&s, 4, "configurationDone", true, "null");
    try answer(&s, 2, "launch", true, "null");
    try testing.expectEqual(State.running, s.state);
    try event(&s, "stopped", "{\"reason\":\"breakpoint\",\"threadId\":121065,\"allThreadsStopped\":true,\"hitBreakpointIds\":[1]}");
    try expectSent(&s, "\"threadId\":121065,\"levels\":1");
    try answer(&s, 5, "stackTrace", true, "{\"stackFrames\":[{\"id\":524288,\"name\":\"hello.add\",\"line\":4,\"column\":19,\"source\":{\"name\":\"hello.zig\",\"path\":\"/p/hello.zig\"}}]}");
    try testing.expectEqual(@as(usize, 4), s.location.?.line);
    try testing.expect(try s.stepOver());
    try answer(&s, 6, "next", true, "null");
    try event(&s, "continued", "{\"threadId\":121065,\"allThreadsContinued\":true}");
    try event(&s, "stopped", "{\"reason\":\"step\",\"threadId\":121065,\"allThreadsStopped\":true}");
    try testing.expectEqual(State.stopped, s.state);
    try testing.expectEqual(@as(u64, 1), s.stops); // not located yet: the stackTrace answer has not come
    drain(&s);
    try event(&s, "terminated", "{}");
    try testing.expectEqual(State.ended, s.state);
}

test "a stack trace that arrives after the program went on is not a location, and a terminated after our own disconnect adds no second one" {
    var s = try running();
    defer s.deinit();
    try event(&s, "stopped", "{\"reason\":\"step\",\"threadId\":5}");
    drain(&s);
    try event(&s, "continued", "{\"threadId\":5}"); // it went on before the answer came
    try answer(&s, 4, "stackTrace", true, "{\"stackFrames\":[{\"id\":1,\"name\":\"late\",\"line\":9,\"source\":{\"path\":\"/p/a.zig\"}}]}");
    try testing.expect(s.location == null);
    try testing.expectEqual(@as(u64, 0), s.stops);

    try s.terminate();
    drain(&s);
    try event(&s, "terminated", "{}");
    try expectNothingSent(&s);
}

test "launch: preRunCommands are sent only when there are some" {
    inline for (.{ &[_][]const u8{}, &[_][]const u8{ "process handle SIGIO --stop false", "settings set target.input-path /tmp/in" } }) |commands| {
        var s = Session.init(testing.allocator);
        defer s.deinit();
        try s.begin(.{ .program = "/p/app", .cwd = "/p", .pre_run = commands });
        try s.receive("{\"seq\":1,\"type\":\"response\",\"request_seq\":1,\"success\":true,\"command\":\"initialize\",\"body\":{}}");
        var found = false;
        while (s.takeOutgoing()) |body| {
            defer testing.allocator.free(body);
            if (std.mem.indexOf(u8, body, "\"command\":\"launch\"") == null) continue;
            found = true;
            const has = std.mem.indexOf(u8, body, "preRunCommands") != null;
            try testing.expectEqual(commands.len > 0, has);
            if (has) try testing.expect(std.mem.indexOf(u8, body, "\"preRunCommands\":[\"process handle SIGIO --stop false\",\"settings set target.input-path /tmp/in\"]") != null);
        }
        try testing.expect(found);
    }
}
