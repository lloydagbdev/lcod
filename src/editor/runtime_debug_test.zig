//! Debugging through the runtime, against the fake adapter (`tests/fake_dap.zig`: it stops at the breakpoints of the file it heard of
//! first, one after the other, then ends the program; each step goes to the next line). These tests are the specification; the
//! implementation is in `runtime.zig` (section `// ---- debugging ----`).
const std = @import("std");
const core = @import("root.zig");
const test_options = @import("test_options");

const testing = std.testing;
const Runtime = core.Runtime;

var fake_path_buf: [std.fs.max_path_bytes]u8 = undefined;
var fake_argv: [2][]const u8 = undefined;

/// The fake adapter's command, its path absolute (it is started in the project's directory), with an optional flag.
fn fakeCommand(extra: []const u8) []const []const u8 {
    const n = std.Io.Dir.cwd().realPathFile(testing.io, test_options.fake_dap, &fake_path_buf) catch @panic("the fake debug adapter is not built");
    fake_argv[0] = fake_path_buf[0..n];
    if (extra.len == 0) return fake_argv[0..1];
    fake_argv[1] = extra;
    return fake_argv[0..2];
}

const eight_lines = "l1\nl2\nl3\nl4\nl5\nl6\nl7\nl8\n";
const launch_zon = ".{ .configurations = .{ .{ .name = \"run\", .program = \"${workspaceFolder}/prog\" } } }";

const Fx = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    rt: Runtime,
    snap: core.Snapshot,

    /// `launch`: whether `.fugon/launch.zon` exists.
    fn init(fx: *Fx, extra: []const u8, launch: bool) !void {
        fx.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        fx.root = try fx.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(fx.root);
        fx.rt = try Runtime.init(testing.allocator, testing.io, fx.root, "scratch", "");
        errdefer fx.rt.deinit();
        fx.rt.lsp.enabled = false;
        fx.rt.syn.enabled = false;
        fx.rt.dap.enabled = true;
        fx.rt.dap.command = fakeCommand(extra);
        fx.rt.dap.command_from_env = true; // the fake adapter stands in for FUGON_DAP: it replaces every adapter, the language's included
        fx.snap = core.Snapshot.init(testing.allocator);
        if (launch) {
            try fx.tmp.dir.createDir(testing.io, ".fugon", .default_dir);
            try fx.put(".fugon/launch.zon", launch_zon);
        }
    }

    fn deinit(fx: *Fx) void {
        fx.snap.deinit();
        fx.rt.deinit();
        testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    fn put(fx: *Fx, name: []const u8, data: []const u8) !void {
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = data });
    }

    /// Opens `name` (eight lines) and makes it the current buffer.
    fn open(fx: *Fx, name: []const u8) !void {
        try fx.put(name, eight_lines);
        _ = try fx.rt.open(name);
    }

    /// Toggles a breakpoint on `line` (1-based) of the current buffer.
    fn breakpoint(fx: *Fx, line: usize) !void {
        try fx.rt.run(.{ .move = .{ .to_line_cell = .{ .line = line - 1, .cell = 0 } } });
        try fx.rt.run(.debug_breakpoint);
    }

    fn view(fx: *Fx) !void {
        fx.snap.version = 0;
        _ = try fx.rt.snapshot(&fx.snap, 8, 0);
    }

    fn state(fx: *Fx) !core.DebugState {
        try fx.view();
        return fx.snap.debug_state;
    }

    /// Polls until the debugger is in `want`.
    fn waitFor(fx: *Fx, want: core.DebugState) !void {
        var tries: usize = 0;
        while (true) : (tries += 1) {
            if ((try fx.state()) == want) return;
            if (tries > 800) {
                std.debug.print("gave up waiting for {s}; it is {s}: {s}\n", .{ @tagName(want), @tagName(fx.snap.debug_state), fx.snap.debug_message });
                return error.Timeout;
            }
            try fx.rt.poll();
            testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
    }

    /// Polls until the current buffer's execution mark is on `line`.
    fn waitForLine(fx: *Fx, line: usize) !void {
        var tries: usize = 0;
        while (fx.rt.ws.current().executionLine() != line) : (tries += 1) {
            if (tries > 800) {
                std.debug.print("gave up waiting for line {d}; it is {?d}\n", .{ line, fx.rt.ws.current().executionLine() });
                return error.Timeout;
            }
            try fx.rt.poll();
            testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
    }

    fn message(fx: *Fx) ![]const u8 {
        try fx.view();
        return fx.snap.debug_message;
    }

    fn expectMessage(fx: *Fx, needle: []const u8) !void {
        const m = try fx.message();
        if (std.mem.indexOf(u8, m, needle) == null) {
            std.debug.print("the message is \"{s}\", wanted \"{s}\" in it\n", .{ m, needle });
            return error.WrongMessage;
        }
    }
};

test "a breakpoint is toggled with no session at all, and the debugger is off" {
    var fx: Fx = undefined;
    try fx.init("", true);
    defer fx.deinit();
    try fx.open("a.zig");
    try testing.expect(fx.rt.available(.debug_breakpoint));
    try testing.expect(!fx.rt.available(.debug_continue));
    try testing.expect(!fx.rt.available(.debug_stop));
    try fx.breakpoint(3);
    const lines = try fx.rt.ws.current().breakpointLines(testing.allocator);
    defer testing.allocator.free(lines);
    try testing.expectEqualSlices(u32, &.{3}, lines);
    try testing.expectEqual(core.DebugState.off, try fx.state());
}

test "starting says why when it cannot: debugging off, no launch file, a bad one, no adapter" {
    var fx: Fx = undefined;
    try fx.init("", false);
    defer fx.deinit();
    try fx.open("a.zig");
    try fx.breakpoint(3);

    fx.rt.dap.enabled = false;
    try testing.expect(!fx.rt.available(.debug_start));
    try fx.rt.run(.debug_start);
    try testing.expectEqual(core.DebugState.off, try fx.state());
    try fx.expectMessage("off");

    fx.rt.dap.enabled = true;
    try testing.expect(fx.rt.available(.debug_start));
    try fx.rt.run(.debug_start); // no .fugon/launch.zon (launch_default is ask: nothing is made, a host opens the picker)
    try testing.expectEqual(core.DebugState.off, try fx.state());
    try fx.expectMessage("launch.zon");
    try testing.expect(fx.rt.dap.client == null);

    try fx.tmp.dir.createDir(testing.io, ".fugon", .default_dir);
    try fx.put(".fugon/launch.zon", ".{ not zon");
    try fx.rt.run(.debug_start);
    try testing.expectEqual(core.DebugState.off, try fx.state());
    try fx.expectMessage("launch.zon:"); // the parser's line and column

    try fx.put(".fugon/launch.zon", launch_zon);
    fx.rt.dap.command = &.{"/nonexistent/fugon-test-adapter"};
    try fx.rt.run(.debug_start);
    try testing.expectEqual(core.DebugState.off, try fx.state());
    try fx.expectMessage("adapter");
    try testing.expect(fx.rt.dap.client == null);
}

test "debugging from a breakpoint to the end of the program: stops, marks, steps, continues, exit" {
    var fx: Fx = undefined;
    try fx.init("", true);
    defer fx.deinit();
    try fx.open("a.zig");
    try fx.breakpoint(3);
    try fx.breakpoint(5);
    try fx.rt.run(.debug_start);
    try testing.expect(!fx.rt.available(.debug_start)); // one session at a time
    try testing.expect(fx.rt.available(.debug_stop));

    try fx.waitFor(.stopped);
    try fx.expectMessage("breakpoint");
    try fx.expectMessage("a.zig:3");
    try testing.expectEqual(@as(?usize, 3), fx.rt.ws.current().executionLine());
    try testing.expectEqual(@as(usize, 2), fx.rt.ws.current().position().line); // the caret went to the line
    try testing.expect(fx.snap.rows()[2].execution);
    try testing.expect(fx.snap.rows()[2].breakpoint);
    try testing.expect(fx.rt.available(.debug_continue));
    try testing.expect(fx.rt.available(.debug_next));

    try fx.rt.run(.debug_continue);
    try fx.waitForLine(5);
    try testing.expectEqual(@as(?usize, null), blk: {
        // the mark is only on one line at a time
        var n: usize = 0;
        for (fx.rt.ws.current().decos.get(.debug).items) |d| {
            if (d.kind == .execution) n += 1;
        }
        break :blk if (n == 1) null else n;
    });

    try fx.rt.run(.debug_next); // the fake goes to the next line
    try fx.waitForLine(6);
    try fx.expectMessage("a.zig:6");
    try fx.rt.run(.debug_step_in);
    try fx.waitForLine(7);
    try fx.expectMessage("callee");
    try fx.rt.run(.debug_step_out);
    try fx.waitForLine(8);

    try fx.rt.run(.debug_continue); // no breakpoint after 5: the program ends
    try fx.waitFor(.off);
    try fx.expectMessage("exited with code 0");
    try testing.expectEqual(@as(?usize, null), fx.rt.ws.current().executionLine());
    try testing.expect(fx.rt.dap.client == null);
    try testing.expect(fx.rt.available(.debug_start)); // and it can be started again
    try testing.expect(!fx.rt.available(.debug_continue));
}

test "a breakpoint set while stopped reaches the adapter, so the next continue stops there" {
    var fx: Fx = undefined;
    try fx.init("", true);
    defer fx.deinit();
    try fx.open("a.zig");
    try fx.breakpoint(3);
    try fx.rt.run(.debug_start);
    try fx.waitFor(.stopped);
    try fx.breakpoint(7);
    try fx.rt.run(.debug_continue);
    try fx.waitForLine(7);
    try fx.rt.run(.debug_breakpoint); // the caret is on 7: toggle it off again
    try fx.rt.run(.debug_continue);
    try fx.waitFor(.off);
    try fx.expectMessage("exited");
}

test "the stop is shown in its own file, which is opened" {
    var fx: Fx = undefined;
    try fx.init("", true);
    defer fx.deinit();
    try fx.open("b.zig");
    try fx.breakpoint(2);
    try fx.open("a.zig"); // the current buffer has no breakpoints
    try fx.rt.run(.debug_start);
    try fx.waitFor(.stopped);
    const path = fx.rt.currentPath() orelse return error.NoPath;
    try testing.expect(std.mem.endsWith(u8, path, "b.zig"));
    try testing.expectEqual(@as(?usize, 2), fx.rt.ws.current().executionLine());
    try testing.expectEqual(@as(?usize, null), blk: {
        _ = try fx.rt.open("a.zig");
        break :blk fx.rt.ws.current().executionLine(); // the other file has no mark
    });
}

test "stopping ends the session, clears the mark, and says so" {
    var fx: Fx = undefined;
    try fx.init("", true);
    defer fx.deinit();
    try fx.open("a.zig");
    try fx.breakpoint(3);
    try fx.rt.run(.debug_start);
    try fx.waitFor(.stopped);
    try fx.rt.run(.debug_stop);
    try testing.expectEqual(core.DebugState.off, try fx.state());
    try fx.expectMessage("stopped debugging");
    try testing.expectEqual(@as(?usize, null), fx.rt.ws.current().executionLine());
    try testing.expect(fx.rt.dap.client == null);
    try testing.expect(!fx.rt.available(.debug_stop));
    // the breakpoint is still in the buffer
    const lines = try fx.rt.ws.current().breakpointLines(testing.allocator);
    defer testing.allocator.free(lines);
    try testing.expectEqualSlices(u32, &.{3}, lines);
}

test "a launch the adapter refuses ends the session with the adapter's words" {
    var fx: Fx = undefined;
    try fx.init("--fail-launch", true);
    defer fx.deinit();
    try fx.open("a.zig");
    try fx.breakpoint(3);
    try fx.rt.run(.debug_start);
    try fx.waitFor(.off);
    try fx.expectMessage("cannot launch the program");
    try testing.expect(fx.rt.dap.client == null);
}

test "running with no session says it is not stopped; a running program takes no step" {
    var fx: Fx = undefined;
    try fx.init("", true);
    defer fx.deinit();
    try fx.open("a.zig");
    try fx.rt.run(.debug_continue); // nothing to continue
    try fx.expectMessage("not");
    try testing.expectEqual(core.DebugState.off, try fx.state());
}
