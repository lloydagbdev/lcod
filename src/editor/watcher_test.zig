//! `Watcher` (`watcher.zig`): directories watched with inotify. These tests are the specification.
const std = @import("std");
const builtin = @import("builtin");
const Watcher = @import("watcher.zig").Watcher;

const testing = std.testing;

/// Waits up to two seconds for the watcher's descriptor to be readable.
fn readable(w: *const Watcher) !bool {
    var fds = [1]std.posix.pollfd{.{ .fd = w.fd, .events = std.posix.POLL.IN, .revents = 0 }};
    return (try std.posix.poll(&fds, 2000)) > 0;
}

test "where the system has no inotify the watcher is inert" {
    if (builtin.os.tag == .linux) return error.SkipZigTest;
    var w = Watcher.init();
    defer w.deinit();
    try testing.expect(!w.active());
    w.add(testing.allocator, "/");
    try testing.expect(!w.take());
}

test "a quiet directory says nothing and a written file says so once" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    var w = Watcher.init();
    defer w.deinit();
    try testing.expect(w.active());
    w.add(testing.allocator, dir);
    defer w.clear(testing.allocator);
    try testing.expect(w.complete());
    try testing.expect(!w.take());
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "x" });
    try testing.expect(try readable(&w));
    try testing.expect(w.take());
    try testing.expect(!w.take()); // drained: nothing new
    try testing.expect(!(try readable(&w)) or w.take() == false);
}

test "watching a directory twice is one watch, a missing one is skipped and says the set is not complete" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    var w = Watcher.init();
    defer w.deinit();
    w.add(testing.allocator, dir);
    w.add(testing.allocator, dir);
    try testing.expect(w.complete());
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "x" });
    try testing.expect(try readable(&w));
    try testing.expect(w.take());
    w.add(testing.allocator, "/nonexistent/fugon-watch-test");
    try testing.expect(!w.complete());
    w.clear(testing.allocator);
    try testing.expect(w.complete()); // nothing asked for, nothing missing
}

test "after clear a change in the old directory is not seen" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    var w = Watcher.init();
    defer w.deinit();
    w.add(testing.allocator, dir);
    w.clear(testing.allocator);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "x" });
    try testing.expect(!(try readable(&w)) or !w.take());
}

test "a deleted and a renamed file are changes too" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "x" });
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    var w = Watcher.init();
    defer w.deinit();
    w.add(testing.allocator, dir);
    defer w.clear(testing.allocator);
    try tmp.dir.rename("a.txt", tmp.dir, "b.txt", testing.io);
    try testing.expect(try readable(&w));
    try testing.expect(w.take());
    try tmp.dir.deleteFile(testing.io, "b.txt");
    try testing.expect(try readable(&w));
    try testing.expect(w.take());
}
