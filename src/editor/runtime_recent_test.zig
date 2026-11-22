//! Recent files and recent root directories through the runtime. These tests are the specification; the implementation is `runtime_recent.zig` (read its header).
const std = @import("std");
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
        fx.rt = try Runtime.init(testing.allocator, testing.io, fx.root, "scratch", "");
    }

    fn deinit(fx: *Fx) void {
        fx.rt.deinit();
        testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    fn file(fx: *Fx, name: []const u8) !void {
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = "x\n" });
    }

    /// The recent files as `name` (the part after the root), joined with `,`.
    fn files(fx: *Fx, buf: []u8) ![]const u8 {
        const list = try fx.rt.recentFiles(testing.allocator);
        defer Runtime.freeRecent(testing.allocator, list);
        var n: usize = 0;
        for (list, 0..) |p, i| {
            try testing.expect(std.mem.startsWith(u8, p, fx.root)); // absolute
            const name = p[fx.root.len + 1 ..];
            if (i > 0) {
                buf[n] = ',';
                n += 1;
            }
            @memcpy(buf[n..][0..name.len], name);
            n += name.len;
        }
        return buf[0..n];
    }
};

test "recent files: the files opened, most recent first, once each; a file opened again moves to the front; a buffer with no file is not there" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("", try fx.files(&buf));
    try fx.file("a.txt");
    try fx.file("b.txt");
    try fx.file("c.txt");
    _ = try fx.rt.open("a.txt");
    _ = try fx.rt.open("b.txt");
    _ = try fx.rt.open("c.txt");
    try testing.expectEqualStrings("c.txt,b.txt,a.txt", try fx.files(&buf));
    _ = try fx.rt.open("a.txt"); // already open: it is used again
    try testing.expectEqualStrings("a.txt,c.txt,b.txt", try fx.files(&buf));
}

test "recent files: a file that is gone from the disk is left out, and the list is cut at files_max" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var buf: [256]u8 = undefined;
    try fx.file("a.txt");
    try fx.file("b.txt");
    _ = try fx.rt.open("a.txt");
    _ = try fx.rt.open("b.txt");
    try fx.tmp.dir.deleteFile(testing.io, "a.txt");
    try testing.expectEqualStrings("b.txt", try fx.files(&buf));

    for (0..core.runtime_recent_files_max + 5) |i| {
        var name_buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "f{d}.txt", .{i});
        try fx.file(name);
        _ = try fx.rt.open(name);
    }
    const list = try fx.rt.recentFiles(testing.allocator);
    defer Runtime.freeRecent(testing.allocator, list);
    try testing.expectEqual(@as(usize, core.runtime_recent_files_max), list.len);
    try testing.expect(std.mem.endsWith(u8, list[0], "f54.txt")); // the last one opened
}

test "recent directories: the current root is first, then the roots used before, once each, and one that is gone is left out" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.tmp.dir.createDir(testing.io, "sub", .default_dir);
    try fx.tmp.dir.createDir(testing.io, "gone", .default_dir);
    {
        const list = try fx.rt.recentDirs(testing.allocator);
        defer Runtime.freeRecent(testing.allocator, list);
        try testing.expectEqual(@as(usize, 1), list.len);
        try testing.expectEqualStrings(fx.root, list[0]);
    }
    try fx.rt.run(.{ .file = .{ .set_root = "gone" } });
    try fx.rt.run(.{ .file = .{ .set_root = "../sub" } });
    try fx.tmp.dir.deleteDir(testing.io, "gone");
    {
        const list = try fx.rt.recentDirs(testing.allocator);
        defer Runtime.freeRecent(testing.allocator, list);
        try testing.expectEqual(@as(usize, 2), list.len); // sub (the root now), the first root; `gone` was a root once but is not there
        try testing.expect(std.mem.endsWith(u8, list[0], "/sub"));
        try testing.expectEqualStrings(fx.root, list[1]);
    }
    try fx.rt.run(.{ .file = .{ .set_root = ".." } }); // back to the first root: it moves to the front, not twice in the list
    const list = try fx.rt.recentDirs(testing.allocator);
    defer Runtime.freeRecent(testing.allocator, list);
    try testing.expectEqual(@as(usize, 2), list.len);
    try testing.expectEqualStrings(fx.root, list[0]);
}

test "the lists are kept between sessions in recent.txt next to the settings file, which is made when it is not there" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    const settings = try std.fs.path.join(testing.allocator, &.{ fx.root, "cfg", "settings.zon" }); // the folder `cfg` does not exist yet
    defer testing.allocator.free(settings);
    try env.put("FUGON_CONFIG", settings);
    try fx.file("a.txt");

    {
        try testing.expect((try fx.rt.loadSettings(&env)) == null);
        _ = try fx.rt.open("a.txt");
    }
    const state = try fx.tmp.dir.readFileAlloc(testing.io, "cfg/recent.txt", testing.allocator, .limited(1 << 16));
    defer testing.allocator.free(state);
    try testing.expect(std.mem.indexOf(u8, state, "f ") != null);
    try testing.expect(std.mem.indexOf(u8, state, "a.txt") != null);

    // a new runtime in the same place starts with them
    var rt2 = try Runtime.init(testing.allocator, testing.io, fx.root, "scratch", "");
    defer rt2.deinit();
    try testing.expect((try rt2.loadSettings(&env)) == null);
    const list = try rt2.recentFiles(testing.allocator);
    defer Runtime.freeRecent(testing.allocator, list);
    try testing.expectEqual(@as(usize, 1), list.len);
    try testing.expect(std.mem.endsWith(u8, list[0], "/a.txt"));
}

test "a state file with garbage in it is no error: bad lines are skipped" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.file("a.txt");
    const a = try std.fs.path.join(testing.allocator, &.{ fx.root, "a.txt" });
    defer testing.allocator.free(a);
    const content = try std.fmt.allocPrint(testing.allocator, "garbage\nf relative.txt\nf {s}\n\xff\xfe\nd \n", .{a});
    defer testing.allocator.free(content);
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "recent.txt", .data = content });
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    const settings = try std.fs.path.join(testing.allocator, &.{ fx.root, "settings.zon" });
    defer testing.allocator.free(settings);
    try env.put("FUGON_CONFIG", settings);
    try testing.expect((try fx.rt.loadSettings(&env)) == null);
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("a.txt", try fx.files(&buf));
}
