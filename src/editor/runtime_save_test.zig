//! Save through the runtime is atomic: the file is replaced, never written in place. These tests are the specification of `Runtime.write` using
//! `atomic_write.zig`; the rules of the writing itself are tested there.
const std = @import("std");
const core = @import("root.zig");

const testing = std.testing;

const Fixture = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    rt: core.Runtime,

    fn init(fx: *Fixture) !void {
        fx.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        fx.root = try fx.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(fx.root);
        fx.rt = try core.Runtime.init(testing.allocator, testing.io, fx.root, "scratch", "");
    }

    fn deinit(fx: *Fixture) void {
        fx.rt.deinit();
        testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    fn count(fx: *Fixture) !usize {
        var n: usize = 0;
        var it = fx.tmp.dir.iterate();
        while (try it.next(testing.io)) |_| n += 1;
        return n;
    }
};

test "save replaces the file with a new one, with the edited text, and leaves nothing beside it" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "old\n" });
    const before = try fx.tmp.dir.statFile(testing.io, "a.txt", .{});
    _ = try fx.rt.open("a.txt");
    try fx.rt.run(.{ .insert = "new " });
    try fx.rt.run(.{ .file = .save });
    const text = try fx.tmp.dir.readFileAlloc(testing.io, "a.txt", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("new old\n", text);
    const after = try fx.tmp.dir.statFile(testing.io, "a.txt", .{});
    try testing.expect(before.inode != after.inode); // a new file took its place
    try testing.expectEqual(@as(usize, 1), try fx.count());
}

test "save keeps an executable executable, and saving through a link keeps the link" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "run.sh", .data = "echo\n", .flags = .{ .permissions = .fromMode(0o755) } });
    _ = try fx.rt.open("run.sh");
    try fx.rt.run(.{ .insert = "#" });
    try fx.rt.run(.{ .file = .save });
    const st = try fx.tmp.dir.statFile(testing.io, "run.sh", .{});
    try testing.expectEqual(@as(std.posix.mode_t, 0o755), st.permissions.toMode() & 0o777);

    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "real.txt", .data = "r\n" });
    try fx.tmp.dir.symLink(testing.io, "real.txt", "link.txt", .{});
    _ = try fx.rt.open("link.txt");
    try fx.rt.run(.{ .insert = "x" });
    try fx.rt.run(.{ .file = .save });
    var buf: [64]u8 = undefined;
    const n = try fx.tmp.dir.readLink(testing.io, "link.txt", &buf);
    try testing.expectEqualStrings("real.txt", buf[0..n]);
    const real = try fx.tmp.dir.readFileAlloc(testing.io, "real.txt", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(real);
    try testing.expectEqualStrings("xr\n", real);
}

test "after a save the file is not seen as changed on disk, and a second save works" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "a\n" });
    _ = try fx.rt.open("a.txt");
    try fx.rt.run(.{ .insert = "1" });
    try fx.rt.run(.{ .file = .save });
    try fx.rt.run(.{ .insert = "2" }); // a second save must not be a conflict with the first one's own write
    try fx.rt.run(.{ .file = .save });
    const text = try fx.tmp.dir.readFileAlloc(testing.io, "a.txt", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("12a\n", text);
}
