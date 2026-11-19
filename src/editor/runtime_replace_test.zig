//! Replace in files (`Runtime.replaceInProject`) and Save all (`file.save_all`): these tests are the specification of both (`runtime_search.zig`, `runtime.zig`).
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

    fn put(fx: *Fixture, path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(path)) |d| try fx.tmp.dir.createDirPath(testing.io, d);
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
    }

    fn disk(fx: *Fixture, path: []const u8) ![]u8 {
        return fx.tmp.dir.readFileAlloc(testing.io, path, testing.allocator, .limited(1 << 20));
    }

    fn expectDisk(fx: *Fixture, path: []const u8, want: []const u8) !void {
        const got = try fx.disk(path);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(want, got);
    }

    /// Switches to the buffer of `path` (opening it) and checks its text.
    fn expectBuffer(fx: *Fixture, path: []const u8, want: []const u8) !void {
        _ = try fx.rt.open(path);
        const got = try fx.rt.documentText(testing.allocator);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(want, got);
    }

    fn count(fx: *Fixture, kind: enum { saved, failed }) usize {
        var n: usize = 0;
        for (fx.rt.events()) |e| switch (e) {
            .saved => if (kind == .saved) {
                n += 1;
            },
            .failed => if (kind == .failed) {
                n += 1;
            },
            else => {},
        };
        return n;
    }
};

test "replace in files edits each file with matches in a buffer, unsaved, and the current buffer stays current" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("a.txt", "foo bar\nfoo\nno\n");
    try fx.put("sub/b.txt", "x foo y");
    try fx.put("c.txt", "nothing here\n");
    try fx.put("bin.dat", "foo\x00foo");
    try fx.put("d.txt", "\xff foo"); // not UTF-8: not searched
    try fx.put("cur.txt", "mine\n");
    _ = try fx.rt.open("cur.txt");

    const r = try fx.rt.replaceInProject(testing.allocator, .{ .query = "foo" }, "baz");
    try testing.expectEqual(@as(usize, 3), r.matches);
    try testing.expectEqual(@as(usize, 2), r.files);
    try testing.expect(!r.invalid and !r.too_many);
    try testing.expectEqualStrings("cur.txt", fx.rt.nameFor(fx.rt.currentPath().?));

    try fx.expectDisk("a.txt", "foo bar\nfoo\nno\n"); // nothing was written
    try fx.expectDisk("sub/b.txt", "x foo y");
    try fx.expectBuffer("a.txt", "baz bar\nbaz\nno\n");
    try testing.expect(fx.rt.ws.current().isDirty());
    try fx.expectBuffer("sub/b.txt", "x baz y");
    try fx.expectBuffer("c.txt", "nothing here\n");
    try testing.expect(!fx.rt.ws.current().isDirty()); // a file with no match is not touched
    try fx.expectDisk("bin.dat", "foo\x00foo");
    try fx.expectDisk("d.txt", "\xff foo");
}

test "each file is one undo step, and a file open with unsaved changes is replaced in its buffer's text" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("a.txt", "foo\nfoo\nfoo\n");
    try fx.put("b.txt", "foo\n");
    _ = try fx.rt.open("b.txt");
    try fx.rt.run(.{ .insert = "foo " }); // unsaved: the buffer says "foo foo\n", the disk "foo\n"
    const r = try fx.rt.replaceInProject(testing.allocator, .{ .query = "foo" }, "x");
    try testing.expectEqual(@as(usize, 5), r.matches);
    try testing.expectEqual(@as(usize, 2), r.files);
    try fx.expectBuffer("b.txt", "x x\n");
    try fx.rt.run(.undo); // the replace in this file is one step: the typed text stays
    const once = try fx.rt.documentText(testing.allocator);
    defer testing.allocator.free(once);
    try testing.expectEqualStrings("foo foo\n", once);
    try fx.expectBuffer("a.txt", "x\nx\nx\n");
    try fx.rt.run(.undo);
    const back = try fx.rt.documentText(testing.allocator);
    defer testing.allocator.free(back);
    try testing.expectEqualStrings("foo\nfoo\nfoo\n", back);
}

test "a pattern: groups in the replacement, smart case, one line at a time" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("a.txt", "john smith\nAda Lovelace\njohn\n");
    const r = try fx.rt.replaceInProject(testing.allocator, .{ .query = "(\\w+) (\\w+)", .regex = true }, "$2, $1");
    try testing.expectEqual(@as(usize, 2), r.matches);
    try fx.expectBuffer("a.txt", "smith, john\nLovelace, Ada\njohn\n");
    // $1 means nothing to a literal search
    try fx.put("b.txt", "cat\n");
    const lit = try fx.rt.replaceInProject(testing.allocator, .{ .query = "cat" }, "$1");
    try testing.expectEqual(@as(usize, 1), lit.matches);
    try fx.expectBuffer("b.txt", "$1\n");
}

test "an invalid pattern, an empty query and too many files do nothing" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("a.txt", "foo(\n");
    const bad = try fx.rt.replaceInProject(testing.allocator, .{ .query = "foo(", .regex = true }, "x");
    try testing.expect(bad.invalid);
    try testing.expectEqual(@as(usize, 0), bad.matches);
    const none = try fx.rt.replaceInProject(testing.allocator, .{ .query = "" }, "x");
    try testing.expectEqual(@as(usize, 0), none.matches);
    try fx.expectDisk("a.txt", "foo(\n");

    for (0..core.Runtime.replace_files_max + 1) |i| {
        var name: [16]u8 = undefined;
        try fx.put(try std.fmt.bufPrint(&name, "m{d}.txt", .{i}), "needle\n");
    }
    const many = try fx.rt.replaceInProject(testing.allocator, .{ .query = "needle" }, "x");
    try testing.expect(many.too_many);
    try testing.expectEqual(@as(usize, 0), many.files);
    try fx.expectBuffer("m0.txt", "needle\n"); // untouched, not even changed in a buffer
}

test "a replacement text with line breaks and an empty one both work" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("a.txt", "a,b\n");
    _ = try fx.rt.replaceInProject(testing.allocator, .{ .query = "," }, "\n");
    try fx.expectBuffer("a.txt", "a\nb\n");
    try fx.put("b.txt", "x-y\n");
    _ = try fx.rt.replaceInProject(testing.allocator, .{ .query = "-" }, "");
    try fx.expectBuffer("b.txt", "xy\n");
}

test "save all writes every buffer with a file and unsaved changes, once each, and leaves the current buffer current" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("a.txt", "a\n");
    try fx.put("b.txt", "b\n");
    try fx.put("c.txt", "c\n");
    _ = try fx.rt.open("a.txt");
    try fx.rt.run(.{ .insert = "1" });
    _ = try fx.rt.open("b.txt");
    try fx.rt.run(.{ .insert = "2" });
    _ = try fx.rt.open("c.txt"); // clean
    _ = try fx.rt.open("a.txt");
    try testing.expect(fx.rt.available(.{ .file = .save_all }));
    fx.rt.clearEvents();
    try fx.rt.run(.{ .file = .save_all });
    try testing.expectEqual(@as(usize, 2), fx.count(.saved));
    try fx.expectDisk("a.txt", "1a\n");
    try fx.expectDisk("b.txt", "2b\n");
    try fx.expectDisk("c.txt", "c\n");
    try testing.expectEqualStrings("a.txt", fx.rt.nameFor(fx.rt.currentPath().?));
    try testing.expect(!fx.rt.available(.{ .file = .save_all })); // nothing left to save
}

test "save all does not overwrite a file that changed on disk, reports it, and still writes the others" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("a.txt", "a\n");
    try fx.put("b.txt", "b\n");
    _ = try fx.rt.open("a.txt");
    try fx.rt.run(.{ .insert = "1" });
    _ = try fx.rt.open("b.txt");
    try fx.rt.run(.{ .insert = "2" });
    try fx.put("a.txt", "changed elsewhere\n");
    fx.rt.clearEvents();
    try fx.rt.run(.{ .file = .save_all });
    try fx.expectDisk("a.txt", "changed elsewhere\n");
    try fx.expectDisk("b.txt", "2b\n");
    try testing.expectEqual(@as(usize, 1), fx.count(.saved));
    try testing.expectEqual(@as(usize, 1), fx.count(.failed));
}

test "a scratch buffer with no file is not saved by save all" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.rt.run(.{ .insert = "typed" });
    try testing.expect(!fx.rt.available(.{ .file = .save_all }));
    try fx.rt.run(.{ .file = .save_all });
    try testing.expectEqual(@as(usize, 0), fx.rt.events().len);
}
