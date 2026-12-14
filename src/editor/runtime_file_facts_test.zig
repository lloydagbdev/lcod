//! What the snapshot says about the current file for the pane's status bar: its language and whether its bytes are UTF-8. These tests are the
//! specification of that in `Runtime`.
const std = @import("std");
const core = @import("root.zig");

const testing = std.testing;

const Fixture = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    rt: core.Runtime,
    snap: core.Snapshot,

    fn init(fx: *Fixture) !void {
        fx.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        fx.root = try fx.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(fx.root);
        fx.rt = try core.Runtime.init(testing.allocator, testing.io, fx.root, "scratch", "");
        fx.snap = core.Snapshot.init(testing.allocator);
    }

    fn deinit(fx: *Fixture) void {
        fx.snap.deinit();
        fx.rt.deinit();
        testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    fn write(fx: *Fixture, name: []const u8, data: []const u8) !void {
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = data });
    }

    fn open(fx: *Fixture, name: []const u8) !void {
        _ = try fx.rt.open(name);
        _ = try fx.rt.snapshot(&fx.snap, 3, 0);
    }
};

test "the snapshot names the file's language: by its name, by its shebang line, else Text" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.rt.snapshot(&fx.snap, 3, 0);
    try testing.expectEqualStrings("Text", fx.snap.language); // the unnamed buffer
    try fx.write("a.zig", "const a = 1;\n");
    try fx.write("tool", "#!/bin/bash\n");
    try fx.write("notes.txt", "hello\n");
    try fx.open("a.zig");
    try testing.expectEqualStrings("Zig", fx.snap.language);
    try fx.open("tool");
    try testing.expectEqualStrings("Shell", fx.snap.language);
    try fx.open("notes.txt");
    try testing.expectEqualStrings("Text", fx.snap.language);
}

test "the snapshot says when the file is not UTF-8, per buffer, from the load and again after a save or a reload" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.write("bad.txt", "a\xffb\r\n");
    try fx.write("good.txt", "h\xc3\xa9\n");
    try fx.open("bad.txt"); // replaces the untouched first buffer
    try testing.expect(!fx.snap.utf8);
    try fx.open("good.txt"); // a buffer of its own
    try testing.expect(fx.snap.utf8);
    try fx.rt.run(.{ .file = .save });
    _ = try fx.rt.snapshot(&fx.snap, 3, 0);
    try testing.expect(fx.snap.utf8);
    try fx.open("bad.txt"); // back to the first: still not
    try testing.expect(!fx.snap.utf8);
    try fx.rt.run(.{ .file = .save }); // the bytes are kept, so it stays so
    _ = try fx.rt.snapshot(&fx.snap, 3, 0);
    try testing.expect(!fx.snap.utf8);
    try fx.write("bad.txt", "ab\n"); // fixed by another program
    try fx.rt.run(.{ .file = .revert });
    _ = try fx.rt.snapshot(&fx.snap, 3, 0);
    try testing.expect(fx.snap.utf8);

    try fx.write("fix.txt", "a\xffb");
    try fx.open("fix.txt");
    try testing.expect(!fx.snap.utf8);
    try fx.rt.run(.{ .move = .{ .to_line_col = .{ .line = 0, .col = 1 } } });
    try fx.rt.run(.delete_forward); // the bad byte
    try fx.rt.run(.{ .file = .save });
    _ = try fx.rt.snapshot(&fx.snap, 3, 0);
    try testing.expect(fx.snap.utf8);
}
