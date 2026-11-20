//! Files whose bytes are not all UTF-8 text, through the runtime on real files: they open, show, edit and save with their bytes exactly as they were (the editor's text is
//! bytes: see rule 5 of AGENTS.md), and a file that looks binary (a NUL byte in its first `binary_probe` bytes) is still refused. These tests are the specification.
const std = @import("std");
const core = @import("root.zig");

const testing = std.testing;

const Fx = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    rt: core.Runtime,

    fn init(fx: *Fx) !void {
        fx.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        fx.root = try fx.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(fx.root);
        fx.rt = try core.Runtime.init(testing.allocator, testing.io, fx.root, "scratch", "");
    }

    fn deinit(fx: *Fx) void {
        fx.rt.deinit();
        testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    fn put(fx: *Fx, name: []const u8, data: []const u8) !void {
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = data });
    }

    fn open(fx: *Fx, name: []const u8, data: []const u8, at: usize) !void {
        try fx.put(name, data);
        _ = (try fx.rt.open(name)) orelse return error.NotOpened;
        try fx.rt.run(.{ .move = .{ .to = at } });
    }

    fn expectDoc(fx: *Fx, want: []const u8) !void {
        const got = try fx.rt.documentText(testing.allocator);
        defer testing.allocator.free(got);
        try testing.expectEqualSlices(u8, want, got);
    }

    fn expectDisk(fx: *Fx, name: []const u8, want: []const u8) !void {
        const got = try fx.tmp.dir.readFileAlloc(testing.io, name, testing.allocator, .limited(1 << 20));
        defer testing.allocator.free(got);
        try testing.expectEqualSlices(u8, want, got);
    }
};

test "a file with bytes that are not UTF-8 opens as it is, and says so once" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.txt", "a\xffb\n\xc3(\n\xe2\x82", 0);
    try fx.expectDoc("a\xffb\n\xc3(\n\xe2\x82");
    const note = fx.rt.takeNote() orelse return error.NoNote;
    try testing.expect(std.mem.indexOf(u8, note, "UTF-8") != null);
    try testing.expect(fx.rt.takeNote() == null); // once
    try testing.expect(!fx.rt.ws.current().isDirty());
    try fx.open("b.txt", "plain text\n", 0); // valid text: no note
    try testing.expect(fx.rt.takeNote() == null);
}

test "saving writes the bytes back exactly, whatever was edited around them" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.txt", "a\xff b\n\xc3(\n", 0);
    try fx.rt.run(.{ .insert = "x" });
    try fx.rt.run(.{ .file = .save });
    try fx.expectDisk("a.txt", "xa\xff b\n\xc3(\n");
    try testing.expect(!fx.rt.ws.current().isDirty());
    // nothing was changed by the editor itself: a save of an untouched buffer after undo and redo is the same bytes
    try fx.rt.run(.undo);
    try fx.rt.run(.redo);
    try fx.rt.run(.{ .file = .save });
    try fx.expectDisk("a.txt", "xa\xff b\n\xc3(\n");
}

test "a file with CRLF line ends and invalid bytes keeps both" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.txt", "a\xff\r\nb\r\n", 0);
    try fx.expectDoc("a\xff\nb\n"); // the carriage returns are not in the text, as for any CRLF file
    try fx.rt.run(.{ .insert = "x" });
    try fx.rt.run(.{ .file = .save });
    try fx.expectDisk("a.txt", "xa\xff\r\nb\r\n");
}

test "an invalid byte is one character: Backspace and Delete take one byte, the caret steps over it" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.txt", "a\xff\xfeb", 3); // after the second invalid byte
    try fx.rt.run(.delete_back);
    try fx.expectDoc("a\xffb");
    try fx.rt.run(.delete_back);
    try fx.expectDoc("ab");
    try fx.open("b.txt", "a\xffb", 1);
    try fx.rt.run(.{ .move = .right });
    try testing.expectEqual(@as(usize, 2), fx.rt.ws.current().position().col); // one step over the byte: column 2 of the line, the caret after it
}

test "the view counts an invalid byte as one cell, and the text the snapshot gives is the bytes" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.txt", "a\xffb\n", 0);
    var snap = core.Snapshot.init(testing.allocator);
    defer snap.deinit();
    _ = try fx.rt.snapshot(&snap, 10, 0);
    const row = snap.rows()[0];
    try testing.expectEqualSlices(u8, "a\xffb", row.text);
    try testing.expectEqual(@as(usize, 2), row.cell(2)); // a, then the byte: b starts at cell 2
}

test "trimming blanks on save keeps the invalid bytes" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.rt.settings.trim_trailing_whitespace = true;
    try fx.open("a.txt", "a\xff  \nb\xfe\t\n", 0);
    try fx.rt.run(.{ .insert = "x" });
    try fx.rt.run(.{ .file = .save });
    try fx.expectDisk("a.txt", "xa\xff\nb\xfe\n");
}

test "a file that looks binary is refused: a NUL byte in the first bytes. One past that is text" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("bin", "ab\x00cd");
    try testing.expectEqual(@as(?core.BufferId, null), try fx.rt.open("bin"));
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(testing.allocator);
    try big.appendNTimes(testing.allocator, 'x', @import("runtime.zig").binary_probe);
    try big.append(testing.allocator, 0); // the first byte after the probe
    try fx.put("late", big.items);
    try testing.expect((try fx.rt.open("late")) != null);
}

test "a file that changes on disk into one with invalid bytes is reloaded as it is" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.txt", "plain\n", 0);
    try fx.put("a.txt", "now \xff bytes\n");
    try fx.rt.run(.{ .file = .reload });
    try fx.expectDoc("now \xff bytes\n");
}
