//! The runtime sleeps on a directory watcher (`watcher.zig`) instead of looking at the disk on a timer. These tests are the specification.
const std = @import("std");
const builtin = @import("builtin");
const core = @import("root.zig");

const testing = std.testing;
const Runtime = core.Runtime;

const Fx = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    rt: Runtime,

    fn init(fx: *Fx) !void {
        fx.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        fx.root = try fx.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(fx.root);
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "one\n" });
        fx.rt = try Runtime.init(testing.allocator, testing.io, fx.root, "scratch", "");
        fx.rt.lsp.enabled = false;
        fx.rt.syn.enabled = false;
        fx.rt.dap.enabled = false;
        fx.rt.vcs.enabled = false;
        fx.rt.poll_interval_ms = 1_000_000; // the timer never comes due: only the watcher can make the runtime look
    }

    fn deinit(fx: *Fx) void {
        fx.rt.deinit();
        testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    fn reloaded(fx: *Fx) bool {
        for (fx.rt.events()) |e| if (e == .reloaded) return true;
        return false;
    }

    fn open(fx: *Fx) !void {
        const path = try std.fmt.allocPrint(testing.allocator, "{s}/a.txt", .{fx.root});
        defer testing.allocator.free(path);
        _ = try fx.rt.openFile(path);
        try fx.rt.poll(); // the first poll always looks: the watcher is set up and the timer starts
        fx.rt.clearEvents();
    }
};

test "an open file's directory is watched: its descriptor is one to sleep on" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open();
    var fds: [Runtime.max_watch_fds]i32 = undefined;
    try testing.expect(fx.rt.watchFds(&fds) >= 1);
}

test "a file changed by another program is read again when the directory says so, with no timer due" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open();
    try fx.rt.poll();
    try testing.expect(!fx.reloaded()); // nothing happened: nothing looked at
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "one two three\n" });
    var tries: usize = 0;
    while (!fx.reloaded() and tries < 200) : (tries += 1) {
        try fx.rt.poll();
        if (!fx.reloaded()) std.Io.sleep(testing.io, .fromMilliseconds(10), .awake) catch {};
    }
    try testing.expect(fx.reloaded());
}

test "with everything watched and no service the window sleeps for a long time, and with disk checks off too" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open();
    try testing.expect(fx.rt.idleWake() >= 10.0); // a safety net only: the watcher wakes the host
    fx.rt.poll_interval_ms = 500;
    try testing.expect(fx.rt.idleWake() >= 10.0); // the timer setting does not matter while the watcher covers the disk
}

test "a directory that could not be watched keeps the timer" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.rt.poll_interval_ms = 500;
    fx.rt.watch.add(testing.allocator, "/nonexistent/fugon-watch-test"); // the watcher the runtime owns
    try testing.expectEqual(@as(f32, 0.5), fx.rt.idleWake());
}

test "the watcher is not used with disk checks off" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.rt.run(.disk_checks);
    try fx.open();
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "one two three\n" });
    var tries: usize = 0;
    while (tries < 30) : (tries += 1) {
        try fx.rt.poll();
        std.Io.sleep(testing.io, .fromMilliseconds(10), .awake) catch {};
    }
    try testing.expect(!fx.reloaded());
}
