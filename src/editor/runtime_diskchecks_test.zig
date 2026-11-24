//! Disk checks (`settings.disk_checks`, `Command.disk_checks`): the runtime looks at the open files' disk copies, and the user can switch that off. These tests are the specification.
const std = @import("std");
const core = @import("root.zig");

const testing = std.testing;
const Runtime = core.Runtime;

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
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "one\n" });
        fx.rt = try Runtime.init(testing.allocator, testing.io, fx.root, "scratch", "");
        fx.rt.lsp.enabled = false;
        fx.rt.syn.enabled = false;
        fx.rt.dap.enabled = false;
        fx.rt.vcs.enabled = false;
        fx.rt.poll_interval_ms = 0; // every poll looks: the test must not wait for a timer
        fx.snap = core.Snapshot.init(testing.allocator);
    }

    fn deinit(fx: *Fx) void {
        fx.snap.deinit();
        fx.rt.deinit();
        testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    fn reloaded(fx: *Fx) bool {
        for (fx.rt.events()) |e| if (e == .reloaded) return true;
        return false;
    }
};

fn open(fx: *Fx) !void {
    const path = try std.fmt.allocPrint(testing.allocator, "{s}/a.txt", .{fx.root});
    defer testing.allocator.free(path);
    _ = try fx.rt.openFile(path);
    fx.rt.clearEvents();
}

test "disk checks are on by default and a changed file is read again" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try open(&fx);
    try testing.expect(fx.rt.settings.disk_checks);
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "one two three\n" });
    try fx.rt.poll();
    try testing.expect(fx.reloaded());
}

test "with disk checks off a changed file is left alone, and switching them on looks again" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try open(&fx);
    try fx.rt.run(.disk_checks);
    try testing.expect(!fx.rt.settings.disk_checks);
    try testing.expectEqualStrings("disk checks: off", fx.rt.takeNote().?);
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "one two three\n" });
    try fx.rt.poll();
    try fx.rt.poll();
    try testing.expect(!fx.reloaded());
    try fx.rt.run(.disk_checks);
    try testing.expect(fx.rt.settings.disk_checks);
    try testing.expectEqualStrings("disk checks: on", fx.rt.takeNote().?);
    try fx.rt.poll();
    try testing.expect(fx.reloaded());
}

test "the snapshot says whether disk checks are on" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.rt.snapshot(&fx.snap, 10, 0);
    try testing.expect(fx.snap.disk_checks);
    try fx.rt.run(.disk_checks);
    _ = try fx.rt.snapshot(&fx.snap, 10, 0);
    try testing.expect(!fx.snap.disk_checks);
}

test "with disk checks off and no service the window sleeps longer" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.rt.poll_interval_ms = 500;
    try testing.expectEqual(@as(f32, 0.5), fx.rt.idleWake());
    try fx.rt.run(.disk_checks);
    try testing.expect(fx.rt.idleWake() >= 2.0);
}
