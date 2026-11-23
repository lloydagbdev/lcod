//! The breakpoint list of the debug pane (`DebugPanel.breakpoints`, `debug_inspect` `goto_breakpoint` / `remove_breakpoint`): the user's breakpoints in the open files,
//! with or without a session. These tests are the specification; the fake adapter is `tests/fake_dap.zig` (a breakpoint on line 8 or later has no code there).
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

    fn expectRow(fx: *Fx, i: usize, text: []const u8, line: u32, verified: bool) !void {
        try testing.expect(fx.panel.breakpoints.len > i);
        const r = fx.panel.breakpoints[i];
        try testing.expectEqualStrings(text, r.text);
        try testing.expectEqual(line, r.line);
        try testing.expectEqual(verified, r.verified);
        try testing.expect(std.mem.endsWith(u8, r.path, std.fs.path.basename(text[0..std.mem.indexOfScalar(u8, text, ':').?])));
    }
};

test "no breakpoints, no rows; a toggled one is a row, with no session, and the panel's version moves" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.fill();
    try testing.expectEqual(@as(usize, 0), fx.panel.breakpoints.len);
    const v = fx.rt.debugPanelVersion();
    try fx.breakpoint(3);
    try testing.expect(fx.rt.debugPanelVersion() != v);
    try fx.fill();
    try testing.expectEqual(@as(usize, 1), fx.panel.breakpoints.len);
    try fx.expectRow(0, "a.zig:3", 3, true);
    try testing.expect(!fx.panel.active); // the list needs no session
    const v2 = fx.rt.debugPanelVersion();
    try fx.rt.run(.debug_breakpoint); // toggled off
    try testing.expect(fx.rt.debugPanelVersion() != v2);
    try fx.fill();
    try testing.expectEqual(@as(usize, 0), fx.panel.breakpoints.len);
}

test "files in the order they were opened, lines ascending in each" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.breakpoint(9);
    try fx.breakpoint(2);
    _ = try fx.rt.open("b.zig");
    try fx.breakpoint(4);
    try fx.fill();
    try testing.expectEqual(@as(usize, 3), fx.panel.breakpoints.len);
    try fx.expectRow(0, "a.zig:2", 2, true);
    try fx.expectRow(1, "a.zig:9", 9, true);
    try fx.expectRow(2, "b.zig:4", 4, true);
}

test "a line that moves with an edit above it is a different row, and the version says the rows changed" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.breakpoint(3);
    try fx.fill();
    const v = fx.rt.debugPanelVersion();
    try fx.rt.run(.{ .move = .{ .to_line_cell = .{ .line = 0, .cell = 0 } } });
    try fx.rt.run(.{ .insert = "new\n" });
    try testing.expect(fx.rt.debugPanelVersion() != v);
    try fx.fill();
    try fx.expectRow(0, "a.zig:4", 4, true);
}

test "goto opens the file of the row and puts the caret on its line" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.breakpoint(2);
    _ = try fx.rt.open("b.zig");
    try fx.breakpoint(4);
    _ = try fx.rt.open("a.zig"); // the other file is the current one now
    try fx.fill();
    try fx.rt.run(.{ .debug_inspect = .{ .goto_breakpoint = 1 } }); // b.zig:4
    try fx.snapshot();
    const row = fx.snap.rows()[3];
    try testing.expectEqualStrings("b4", row.text);
    try testing.expect(row.primary != null);
    try fx.rt.run(.{ .debug_inspect = .{ .goto_breakpoint = 0 } });
    try fx.snapshot();
    try testing.expectEqualStrings("a2", fx.snap.rows()[1].text);
    try testing.expect(fx.snap.rows()[1].primary != null);
    // an index that is not there does nothing and says so
    try fx.rt.run(.{ .debug_inspect = .{ .goto_breakpoint = 9 } });
    try fx.snapshot();
    try testing.expect(fx.snap.rows()[1].primary != null);
    try testing.expect(std.mem.indexOf(u8, fx.snap.debug_message, "no such breakpoint") != null);
}

test "remove deletes the row's breakpoint (the mark goes from the gutter) and says nothing is there for a wrong index" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.breakpoint(2);
    try fx.breakpoint(5);
    try fx.fill();
    try fx.rt.run(.{ .debug_inspect = .{ .remove_breakpoint = 0 } });
    try fx.fill();
    try testing.expectEqual(@as(usize, 1), fx.panel.breakpoints.len);
    try fx.expectRow(0, "a.zig:5", 5, true);
    try fx.snapshot();
    try testing.expect(!fx.snap.rows()[1].breakpoint);
    try testing.expect(fx.snap.rows()[4].breakpoint);
    try fx.rt.run(.{ .debug_inspect = .{ .remove_breakpoint = 5 } });
    try fx.fill();
    try testing.expectEqual(@as(usize, 1), fx.panel.breakpoints.len);
    try fx.snapshot();
    try testing.expect(std.mem.indexOf(u8, fx.snap.debug_message, "no such breakpoint") != null);
}

test "with a session: a row without code is not verified, a removed breakpoint is taken from the adapter too" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.breakpoint(3);
    try fx.breakpoint(8);
    try fx.rt.run(.debug_start);
    try fx.waitState(.stopped);
    var tries: usize = 0;
    while (true) : (tries += 1) {
        try fx.fill();
        if (fx.panel.breakpoints.len == 2 and !fx.panel.breakpoints[1].verified) break;
        if (tries > 800) return error.Timeout;
        try fx.pump();
    }
    try fx.expectRow(0, "a.zig:3", 3, true);
    try fx.expectRow(1, "a.zig:8", 8, false);
    // removing the one at line 3 while stopped there: the program then runs to the end without a stop (line 8 has no code)
    try fx.rt.run(.{ .debug_inspect = .{ .remove_breakpoint = 0 } });
    try fx.rt.run(.debug_continue);
    try fx.waitState(.off);
}

test "the list is offered without a session, and stays when the session ends" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try testing.expect(fx.rt.available(.{ .debug_inspect = .{ .goto_breakpoint = 0 } }));
    try testing.expect(fx.rt.available(.{ .debug_inspect = .{ .remove_breakpoint = 0 } }));
    try fx.breakpoint(3);
    try fx.rt.run(.debug_start);
    try fx.waitState(.stopped);
    try fx.rt.run(.debug_stop);
    try fx.waitState(.off);
    try fx.fill();
    try testing.expectEqual(@as(usize, 1), fx.panel.breakpoints.len);
}
