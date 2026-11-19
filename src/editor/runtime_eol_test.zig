//! Files with `\r\n` line endings: read without the `\r`, written back with it. These tests are the specification of that in `Runtime`
//! (`eol.zig` has the rules of the line endings themselves).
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

    fn write(fx: *Fixture, name: []const u8, data: []const u8) !void {
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = data });
    }

    fn expectFile(fx: *Fixture, name: []const u8, want: []const u8) !void {
        const got = try fx.tmp.dir.readFileAlloc(testing.io, name, testing.allocator, .limited(1 << 20));
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(want, got);
    }

    /// The text of the current buffer (up to 16 lines), the rows joined with `\n`.
    fn text(fx: *Fixture) ![]u8 {
        var snap = core.Snapshot.init(testing.allocator);
        defer snap.deinit();
        _ = try fx.rt.snapshot(&snap, 16, 0);
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(testing.allocator);
        for (snap.rows(), 0..) |row, i| {
            if (i > 0) try out.append(testing.allocator, '\n');
            try out.appendSlice(testing.allocator, row.text);
        }
        return out.toOwnedSlice(testing.allocator);
    }
};

test "a crlf file opens without the carriage returns, and saves back byte for byte" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.write("a.txt", "one\r\ntwo\r\n");
    _ = try fx.rt.open("a.txt");
    const t = try fx.text();
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("one\ntwo\n", t);

    try fx.rt.run(.{ .file = .save }); // untouched: the same bytes
    try fx.expectFile("a.txt", "one\r\ntwo\r\n");
}

test "typing in a crlf file, Enter included, saves with crlf" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.write("a.txt", "one\r\ntwo");
    _ = try fx.rt.open("a.txt");
    try fx.rt.run(.{ .insert = "X" });
    // the insert leaves the caret after the X; the line break the test wants is at the end of "Xone"
    try fx.rt.run(.{ .move = .{ .to_line_col = .{ .line = 0, .col = 4 } } });
    try fx.rt.run(.newline);
    try fx.rt.run(.{ .insert = "new" });
    try fx.rt.run(.{ .file = .save });
    try fx.expectFile("a.txt", "Xone\r\nnew\r\ntwo");
}

test "an lf file stays lf, and a mixed file is left exactly as it was" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.write("lf.txt", "a\nb\n");
    try fx.write("mixed.txt", "a\r\nb\nc\r\n");
    _ = try fx.rt.open("lf.txt");
    try fx.rt.run(.{ .insert = "x" });
    try fx.rt.run(.{ .file = .save });
    try fx.expectFile("lf.txt", "xa\nb\n");

    _ = try fx.rt.open("mixed.txt"); // not crlf throughout: the carriage returns are characters of the text
    const t = try fx.text();
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("a\r\nb\nc\r\n", t);
    try fx.rt.run(.{ .insert = "x" });
    try fx.rt.run(.{ .file = .save });
    try fx.expectFile("mixed.txt", "xa\r\nb\nc\r\n");
}

test "a reload reads the new line endings, and a new file saved as is lf" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.write("a.txt", "one\n");
    _ = try fx.rt.open("a.txt");
    try fx.write("a.txt", "one\r\ntwo\r\n"); // changed outside, to crlf
    try fx.rt.run(.{ .file = .revert });
    const t = try fx.text();
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("one\ntwo\n", t);
    try fx.rt.run(.{ .insert = "x" });
    try fx.rt.run(.{ .file = .save });
    try fx.expectFile("a.txt", "xone\r\ntwo\r\n");

    _ = try fx.rt.open("fresh.txt"); // does not exist: a new file
    try fx.rt.run(.{ .insert = "a" });
    try fx.rt.run(.newline);
    try fx.rt.run(.{ .file = .save });
    try fx.expectFile("fresh.txt", "a\n");
}

test "the snapshot says when the buffer is crlf" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.write("a.txt", "one\r\n");
    try fx.write("b.txt", "one\n");
    var snap = core.Snapshot.init(testing.allocator);
    defer snap.deinit();
    _ = try fx.rt.open("a.txt");
    _ = try fx.rt.snapshot(&snap, 3, 0);
    try testing.expect(snap.crlf);
    _ = try fx.rt.open("b.txt");
    _ = try fx.rt.snapshot(&snap, 3, 0);
    try testing.expect(!snap.crlf);
}
