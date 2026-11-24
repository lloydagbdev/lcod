//! Breakpoints the adapter could not place, through the runtime, against the fake adapter (`tests/fake_dap.zig`: a breakpoint on line 7 is unverified until an event
//! verifies it after `configurationDone`; one on line 8 or later has no code, stays unverified and is never hit). The rows of the snapshot say it
//! (`Row.breakpoint_unverified`) and the status line says it when the program ends without ever stopping. These tests are the specification.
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

const ten_lines = "l1\nl2\nl3\nl4\nl5\nl6\nl7\nl8\nl9\nl10\n";
const launch_zon = ".{ .configurations = .{ .{ .name = \"run\", .program = \"${workspaceFolder}/prog\" } } }";

const Fx = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    rt: Runtime,
    snap: core.Snapshot,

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
        try fx.tmp.dir.createDir(testing.io, ".fugon", .default_dir);
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = ".fugon/launch.zon", .data = launch_zon });
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.zig", .data = ten_lines });
        _ = try fx.rt.open("a.zig");
    }

    fn deinit(fx: *Fx) void {
        fx.snap.deinit();
        fx.rt.deinit();
        testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    fn breakpoint(fx: *Fx, line: usize) !void {
        try fx.rt.run(.{ .move = .{ .to_line_cell = .{ .line = line - 1, .cell = 0 } } });
        try fx.rt.run(.debug_breakpoint);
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

    /// Pumps until the row of `line` has (or has not) the unverified mark.
    fn waitUnverified(fx: *Fx, line: usize, want: bool) !void {
        var tries: usize = 0;
        while (true) : (tries += 1) {
            try fx.snapshot();
            if (fx.snap.rows()[line - 1].breakpoint_unverified == want) return;
            if (tries > 800) return error.Timeout;
            try fx.pump();
        }
    }
};

test "with no session no breakpoint is unverified" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.breakpoint(8);
    try fx.snapshot();
    try testing.expect(fx.snap.rows()[7].breakpoint);
    try testing.expect(!fx.snap.rows()[7].breakpoint_unverified);
}

test "a breakpoint on a line without code is marked unverified while the session lives; the placed one is not" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.breakpoint(3);
    try fx.breakpoint(8);
    try fx.rt.run(.debug_start);
    try fx.waitState(.stopped); // at line 3
    try fx.waitUnverified(8, true);
    try fx.snapshot();
    try testing.expect(fx.snap.rows()[7].breakpoint); // it is still a breakpoint, and it stays in the gutter
    try testing.expect(!fx.snap.rows()[2].breakpoint_unverified);
    try testing.expect(fx.snap.rows()[2].breakpoint);
}

test "a breakpoint the adapter verifies later loses the mark" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.breakpoint(3);
    try fx.breakpoint(7);
    try fx.rt.run(.debug_start);
    try fx.waitState(.stopped);
    try fx.waitUnverified(7, false); // the event came after configurationDone
    try fx.snapshot();
    try testing.expect(fx.snap.rows()[6].breakpoint);
}

test "the program ends without stopping because every breakpoint had no code: the message says so, with the places" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.breakpoint(8);
    try fx.rt.run(.debug_start);
    try fx.waitState(.off);
    try fx.snapshot();
    try testing.expectEqualStrings("exited with code 0 without stopping: 1 breakpoint had no code (a.zig:8)", fx.snap.debug_message);
    try testing.expect(!fx.snap.rows()[7].breakpoint_unverified); // no session: the mark is gone, the breakpoint is not
    try testing.expect(fx.snap.rows()[7].breakpoint);
}

test "two of them: the plural, in line order" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.breakpoint(10);
    try fx.breakpoint(8);
    try fx.rt.run(.debug_start);
    try fx.waitState(.off);
    try fx.snapshot();
    try testing.expectEqualStrings("exited with code 0 without stopping: 2 breakpoints had no code (a.zig:8, a.zig:10)", fx.snap.debug_message);
}

test "a program that stopped says nothing of it, and one that ends with no breakpoint at all has nothing to explain" {
    {
        var fx: Fx = undefined;
        try fx.init();
        defer fx.deinit();
        try fx.breakpoint(3);
        try fx.breakpoint(8);
        try fx.rt.run(.debug_start);
        try fx.waitState(.stopped);
        try fx.rt.run(.debug_continue); // line 8 is never hit: the program ends
        try fx.waitState(.off);
        try fx.snapshot();
        try testing.expectEqualStrings("exited with code 0", fx.snap.debug_message);
    }
    {
        var fx: Fx = undefined;
        try fx.init();
        defer fx.deinit();
        try fx.rt.run(.debug_start);
        try fx.waitState(.off);
        try fx.snapshot();
        try testing.expectEqualStrings("exited with code 0", fx.snap.debug_message);
    }
}

test "a host may sleep longer when no server or adapter is running, and wakes at the quarter second while one is" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try testing.expectEqual(@as(f32, 0.5), fx.rt.idleWake());
    try fx.breakpoint(3);
    try fx.rt.run(.debug_start);
    try fx.waitState(.stopped);
    // The adapter's output wakes a host that sleeps on `watchFds`, so only the disk is looked at on a timer; where no descriptor is given (Windows) the quarter second stays.
    var watch: [core.Runtime.max_watch_fds]i32 = undefined;
    const n = fx.rt.watchFds(&watch);
    if (@import("builtin").os.tag == .windows) {
        try testing.expectEqual(@as(usize, 0), n);
        try testing.expectEqual(@as(f32, 0.25), fx.rt.idleWake());
    } else {
        try testing.expect(n >= 1);
        // The adapter's descriptor and the disk watcher wake the host: with the watcher covering the disk (Linux) only the safety net is left,
        // otherwise (macOS, a directory that could not be watched) the disk's own timer, a second at least.
        if (@import("builtin").os.tag == .linux) try testing.expect(fx.rt.idleWake() >= 10.0) else try testing.expect(fx.rt.idleWake() >= 1.0);
    }
    try fx.rt.run(.debug_stop);
    try fx.waitState(.off);
    if (@import("builtin").os.tag == .linux) {
        // The watcher covered the disk in the polls above: the wake is now its safety net, not the disk timer.
        try testing.expect(fx.rt.idleWake() >= 10.0);
    } else {
        try testing.expectEqual(@as(f32, 0.5), fx.rt.idleWake());
    }
}

test "with a language server running, the wake is a quarter second while the user is at work and a second when idle" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try testing.expectEqual(@as(f32, 0.5), fx.rt.idleWake()); // no server, no adapter: the disk interval
    const Server = @typeInfo(@TypeOf(fx.rt.lsp.servers.items)).pointer.child;
    try fx.rt.lsp.servers.append(testing.allocator, @as(Server, .{ .lang = .zig, .client = null })); // an entry whose program is gone has nothing to sleep on: the timer stays
    defer _ = fx.rt.lsp.servers.pop();
    try testing.expectEqual(@as(f32, 1.0), fx.rt.idleWake()); // nothing has run yet: idle
    try fx.rt.run(.{ .move = .left });
    try testing.expectEqual(@as(f32, 0.25), fx.rt.idleWake()); // a command just ran
    const now = std.Io.Timestamp.now(testing.io, .awake);
    fx.rt.last_run = .{ .nanoseconds = now.nanoseconds - 10 * std.time.ns_per_s };
    try testing.expectEqual(@as(f32, 1.0), fx.rt.idleWake());
}
