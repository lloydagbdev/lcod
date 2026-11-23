//! Conditional breakpoints and logpoints through the runtime (`debug_inspect` `breakpoint_condition` / `breakpoint_log`, `BreakpointRow.condition` / `log_message`,
//! `Row.breakpoint_kind`), against the fake adapter (`tests/fake_dap.zig`: a condition of `false` is never hit; a log message is printed as a `console` output and
//! the program does not stop there). These tests are the specification.
const std = @import("std");
const core = @import("root.zig");
const test_options = @import("test_options");

const testing = std.testing;
const Runtime = core.Runtime;

var fake_path_buf: [std.fs.max_path_bytes]u8 = undefined;
var fake_argv: [1][]const u8 = undefined;

fn fakeCommand() []const []const u8 {
    const n = std.Io.Dir.cwd().realPathFile(testing.io, test_options.fake_dap, &fake_path_buf) catch @panic("the fake debug adapter is not built");
    fake_argv[0] = fake_path_buf[0..n];
    return fake_argv[0..1];
}

const launch_zon = ".{ .configurations = .{ .{ .name = \"run\", .program = \"${workspaceFolder}/prog\" } } }";

const Fx = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    rt: Runtime,
    snap: core.Snapshot,
    panel: core.DebugPanel,

    fn init(fx: *Fx) !void {
        fx.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        fx.root = try fx.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(fx.root);
        fx.rt = try Runtime.init(testing.allocator, testing.io, fx.root, "scratch", "");
        errdefer fx.rt.deinit();
        fx.rt.lsp.enabled = false;
        fx.rt.syn.enabled = false;
        fx.rt.dap.enabled = true;
        fx.rt.dap.command = fakeCommand();
        fx.rt.dap.command_from_env = true;
        fx.snap = core.Snapshot.init(testing.allocator);
        fx.panel = core.DebugPanel.init(testing.allocator);
        try fx.tmp.dir.createDir(testing.io, ".fugon", .default_dir);
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = ".fugon/launch.zon", .data = launch_zon });
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.zig", .data = "a1\na2\na3\na4\na5\na6\na7\na8\na9\na10\n" });
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "b.zig", .data = "b1\nb2\nb3\nb4\nb5\n" });
        _ = try fx.rt.open("a.zig");
    }

    fn deinit(fx: *Fx) void {
        fx.panel.deinit();
        fx.snap.deinit();
        fx.rt.deinit();
        testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    fn breakpoint(fx: *Fx, line: usize) !void {
        try fx.rt.run(.{ .move = .{ .to_line_cell = .{ .line = line - 1, .cell = 0 } } });
        try fx.rt.run(.debug_breakpoint);
    }

    fn fill(fx: *Fx) !void {
        fx.panel.reset();
        try fx.rt.fillDebugPanel(&fx.panel);
    }

    fn pump(fx: *Fx) !void {
        try fx.rt.poll();
        testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }

    fn snapshot(fx: *Fx) !void {
        fx.snap.version = 0;
        _ = try fx.rt.snapshot(&fx.snap, 12, 0);
    }

    fn waitState(fx: *Fx, want: core.DebugState) !void {
        var tries: usize = 0;
        while (true) : (tries += 1) {
            try fx.snapshot();
            if (fx.snap.debug_state == want) return;
            if (tries > 800) return error.Timeout;
            try fx.pump();
        }
    }

    fn setCondition(fx: *Fx, index: usize, text: []const u8) !void {
        try fx.rt.run(.{ .debug_inspect = .{ .breakpoint_condition = .{ .index = index, .text = text } } });
    }

    fn setLog(fx: *Fx, index: usize, text: []const u8) !void {
        try fx.rt.run(.{ .debug_inspect = .{ .breakpoint_log = .{ .index = index, .text = text } } });
    }

    fn message(fx: *Fx) ![]const u8 {
        try fx.snapshot();
        return fx.snap.debug_message;
    }
};

test "a condition is kept with its breakpoint, shows in the rows and the gutter's kind, and the version moves" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.breakpoint(3);
    const v = fx.rt.debugPanelVersion();
    try fx.setCondition(0, "x > 3");
    try testing.expect(fx.rt.debugPanelVersion() != v);
    try fx.fill();
    try testing.expectEqualStrings("x > 3", fx.panel.breakpoints[0].condition);
    try testing.expectEqualStrings("", fx.panel.breakpoints[0].log_message);
    try fx.snapshot();
    try testing.expectEqual(core.BreakpointKind.conditional, fx.snap.rows()[2].breakpoint_kind);
    try testing.expect(fx.snap.rows()[2].breakpoint);
    // the text is copied (the caller's slice may go away) and an empty one clears it
    try fx.setCondition(0, "");
    try fx.fill();
    try testing.expectEqualStrings("", fx.panel.breakpoints[0].condition);
    try fx.snapshot();
    try testing.expectEqual(core.BreakpointKind.plain, fx.snap.rows()[2].breakpoint_kind);
}

test "a log message makes it a logpoint, whatever else it has" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.breakpoint(3);
    try fx.setLog(0, "hit {x}");
    try fx.fill();
    try testing.expectEqualStrings("hit {x}", fx.panel.breakpoints[0].log_message);
    try fx.snapshot();
    try testing.expectEqual(core.BreakpointKind.log, fx.snap.rows()[2].breakpoint_kind);
    try fx.setCondition(0, "x > 1");
    try fx.snapshot();
    try testing.expectEqual(core.BreakpointKind.log, fx.snap.rows()[2].breakpoint_kind);
    try fx.setLog(0, "");
    try fx.snapshot();
    try testing.expectEqual(core.BreakpointKind.conditional, fx.snap.rows()[2].breakpoint_kind);
}

test "the details follow their line when the text above changes, and only theirs" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.breakpoint(3);
    try fx.breakpoint(6);
    try fx.setCondition(1, "second");
    try fx.rt.run(.{ .move = .{ .to_line_cell = .{ .line = 0, .cell = 0 } } });
    try fx.rt.run(.{ .insert = "new\n" });
    try fx.fill();
    try testing.expectEqual(@as(u32, 4), fx.panel.breakpoints[0].line);
    try testing.expectEqualStrings("", fx.panel.breakpoints[0].condition);
    try testing.expectEqual(@as(u32, 7), fx.panel.breakpoints[1].line);
    try testing.expectEqualStrings("second", fx.panel.breakpoints[1].condition);
}

test "toggling the breakpoint off and on, or removing it, forgets its details" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.breakpoint(3);
    try fx.setCondition(0, "x");
    try fx.setLog(0, "m");
    try fx.rt.run(.debug_breakpoint); // off (the caret is still on line 3)
    try fx.rt.run(.debug_breakpoint); // on again
    try fx.fill();
    try testing.expectEqual(@as(usize, 1), fx.panel.breakpoints.len);
    try testing.expectEqualStrings("", fx.panel.breakpoints[0].condition);
    try testing.expectEqualStrings("", fx.panel.breakpoints[0].log_message);
    try fx.setCondition(0, "y");
    try fx.rt.run(.{ .debug_inspect = .{ .remove_breakpoint = 0 } });
    try fx.rt.run(.debug_breakpoint);
    try fx.fill();
    try testing.expectEqualStrings("", fx.panel.breakpoints[0].condition);
}

test "a wrong index says so and changes nothing; a text that is too long is refused with a message" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.breakpoint(3);
    try fx.setCondition(4, "x");
    try testing.expect(std.mem.indexOf(u8, try fx.message(), "no such breakpoint") != null);
    try fx.setLog(4, "x");
    try testing.expect(std.mem.indexOf(u8, try fx.message(), "no such breakpoint") != null);
    const long = try testing.allocator.alloc(u8, 5000);
    defer testing.allocator.free(long);
    @memset(long, 'a');
    try fx.setCondition(0, long);
    try testing.expect(std.mem.indexOf(u8, try fx.message(), "too long") != null);
    try fx.fill();
    try testing.expectEqualStrings("", fx.panel.breakpoints[0].condition);
}

test "with a session, a condition that is false keeps the program from stopping there, and one that is true does not" {
    {
        var fx: Fx = undefined;
        try fx.init();
        defer fx.deinit();
        try fx.breakpoint(3);
        try fx.breakpoint(5);
        try fx.rt.run(.debug_start);
        try fx.waitState(.stopped); // at line 3
        try fx.setCondition(1, "false"); // set while stopped: the adapter is told
        try fx.rt.run(.debug_continue);
        try fx.waitState(.off); // never stopped at 5
        try testing.expectEqualStrings("exited with code 0", try fx.message());
    }
    {
        var fx: Fx = undefined;
        try fx.init();
        defer fx.deinit();
        try fx.breakpoint(3);
        try fx.breakpoint(5);
        try fx.setCondition(1, "x > 1"); // set before the session: sent with the breakpoints
        try fx.rt.run(.debug_start);
        try fx.waitState(.stopped);
        try fx.rt.run(.debug_continue);
        try fx.waitState(.stopped); // at line 5: the condition was true
        try testing.expect(std.mem.indexOf(u8, try fx.message(), "a.zig:5") != null);
    }
}

test "a logpoint does not stop, and its message is a line of the debug console" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.breakpoint(3);
    try fx.breakpoint(5);
    try fx.breakpoint(6);
    try fx.setLog(1, "hello {x}");
    try fx.rt.run(.{ .debug_inspect = .{ .panel = true } });
    try fx.rt.run(.debug_start);
    try fx.waitState(.stopped); // at line 3
    try fx.rt.run(.debug_continue);
    try fx.waitState(.stopped);
    try testing.expect(std.mem.indexOf(u8, try fx.message(), "a.zig:6") != null); // went past line 5
    var tries: usize = 0;
    while (true) : (tries += 1) {
        try fx.fill();
        var found = false;
        for (fx.panel.console) |row| {
            if (!row.input and std.mem.eql(u8, row.text, "logpoint: hello {x}")) found = true;
        }
        if (found) break;
        if (tries > 800) return error.Timeout;
        try fx.pump();
    }
}
