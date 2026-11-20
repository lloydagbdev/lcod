//! Tidying a text when it is saved (`settings.trim_trailing_whitespace`, `settings.final_newline`), through the runtime on real files. These tests are the
//! specification of `runtime_tidy.zig`: the tidy is edits to the buffer in ONE undo step, made before the write, so the buffer and the file agree and the buffer is clean afterwards.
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

    /// Writes `data` to `name`, opens it, puts the caret at `at` and types `x` there, so the buffer is dirty (`x` is in `want`).
    fn open(fx: *Fx, name: []const u8, data: []const u8, at: usize) !void {
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = data });
        _ = try fx.rt.open(name);
        try fx.rt.run(.{ .move = .{ .to = at } });
    }

    fn disk(fx: *Fx, name: []const u8) ![]u8 {
        return fx.tmp.dir.readFileAlloc(testing.io, name, testing.allocator, .limited(1 << 20));
    }

    fn doc(fx: *Fx) ![]u8 {
        return fx.rt.documentText(testing.allocator);
    }

    fn expectDisk(fx: *Fx, name: []const u8, want: []const u8) !void {
        const got = try fx.disk(name);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(want, got);
    }

    fn expectDoc(fx: *Fx, want: []const u8) !void {
        const got = try fx.doc();
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(want, got);
    }
};

test "both off at first: a save writes the text as it is" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "a  \nb", 0);
    try fx.rt.run(.{ .insert = "x" });
    try fx.rt.run(.{ .file = .save });
    try fx.expectDisk("a.zig", "xa  \nb");
}

test "trim_trailing_whitespace takes spaces and tabs off every line, the last one without a line break too" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.rt.settings.trim_trailing_whitespace = true;
    try fx.open("a.zig", "a  \n\tb \t\n   \n c   ", 0);
    try fx.rt.run(.{ .insert = "x" });
    try fx.rt.run(.{ .file = .save });
    try fx.expectDisk("a.zig", "xa\n\tb\n\n c");
    try fx.expectDoc("xa\n\tb\n\n c"); // the buffer is what was written
    try testing.expect(!fx.rt.ws.current().isDirty());
    try fx.rt.run(.undo); // the tidy is one undo step of its own, after the typing
    try fx.expectDoc("xa  \n\tb \t\n   \n c   ");
    try testing.expect(fx.rt.ws.current().isDirty());
}

test "trim_trailing_whitespace leaves Markdown alone: two spaces are a line break there" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.rt.settings.trim_trailing_whitespace = true;
    try fx.open("a.md", "a  \nb", 0);
    try fx.rt.run(.{ .insert = "x" });
    try fx.rt.run(.{ .file = .save });
    try fx.expectDisk("a.md", "xa  \nb");
}

test "trimming moves a caret that was inside the blanks to where they began, and leaves the others" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.rt.settings.trim_trailing_whitespace = true;
    try fx.open("a.zig", "ab   \ncd", 0);
    try fx.rt.run(.{ .insert = "x" }); // "xab   \ncd", dirty
    try fx.rt.run(.{ .move = .{ .to = 5 } }); // inside the blanks of the first line (they are at 3..6)
    try fx.rt.run(.{ .file = .save });
    try fx.expectDoc("xab\ncd");
    const sels = fx.rt.selections();
    try testing.expectEqual(@as(usize, 1), sels.len);
    try testing.expectEqual(@as(usize, 3), sels[0].head);
    try fx.rt.run(.{ .move = .{ .to = 5 } }); // between c and d, in a line after the tidied one
    try fx.rt.run(.{ .insert = "q" });
    try fx.rt.run(.{ .file = .save });
    try fx.expectDoc("xab\ncqd");
}

test "final_newline adds one line break to a text that lacks it, and never a second" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.rt.settings.final_newline = true;
    try fx.open("a.zig", "a\nb", 0);
    try fx.rt.run(.{ .insert = "x" });
    try fx.rt.run(.{ .file = .save });
    try fx.expectDisk("a.zig", "xa\nb\n");
    try fx.expectDoc("xa\nb\n");
    try fx.rt.run(.{ .insert = "y" });
    try fx.rt.run(.{ .file = .save }); // already ends with one
    try fx.expectDisk("a.zig", "xya\nb\n"); // the caret was after the x, and the appended line break did not move it
    try fx.open("b.zig", "a\n\n", 0); // blank lines at the end are the user's: not touched
    try fx.rt.run(.{ .insert = "x" });
    try fx.rt.run(.{ .file = .save });
    try fx.expectDisk("b.zig", "xa\n\n");
}

test "final_newline leaves an empty text empty" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.rt.settings.final_newline = true;
    try fx.open("a.zig", "x", 0);
    try fx.rt.run(.{ .select_all = {} });
    try fx.rt.run(.delete_back);
    try fx.rt.run(.{ .file = .save });
    try fx.expectDisk("a.zig", "");
}

test "both together: the blanks go, and the line break is added after them, in one undo step" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.rt.settings.trim_trailing_whitespace = true;
    fx.rt.settings.final_newline = true;
    try fx.open("a.zig", "a \nb  ", 0);
    try fx.rt.run(.{ .insert = "x" });
    try fx.rt.run(.{ .file = .save });
    try fx.expectDisk("a.zig", "xa\nb\n");
    try fx.rt.run(.undo);
    try fx.expectDoc("xa \nb  "); // one step took both back
}

test "a CRLF file keeps its line breaks: the tidy is of the text, the file is written as it was read" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.rt.settings.trim_trailing_whitespace = true;
    fx.rt.settings.final_newline = true;
    try fx.open("a.zig", "a \r\nb", 0);
    try fx.rt.run(.{ .insert = "x" });
    try fx.rt.run(.{ .file = .save });
    try fx.expectDisk("a.zig", "xa\r\nb\r\n");
}

test "save all and save as tidy too; a buffer that is not saved is not touched" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.rt.settings.trim_trailing_whitespace = true;
    try fx.open("a.zig", "a  ", 0);
    try fx.rt.run(.{ .insert = "x" });
    try fx.open("b.zig", "b  ", 0);
    try fx.rt.run(.{ .insert = "y" });
    try fx.rt.run(.{ .file = .save_all });
    try fx.expectDisk("a.zig", "xa");
    try fx.expectDisk("b.zig", "yb");
    try fx.open("c.zig", "c  ", 0);
    try fx.rt.run(.{ .insert = "z" });
    try fx.rt.run(.{ .file = .{ .save_as = "d.zig" } });
    try fx.expectDisk("d.zig", "zc");
    try fx.expectDisk("c.zig", "c  "); // the old file is not written
    try fx.open("e.zig", "e  ", 0); // clean and never saved: nothing is touched
    try fx.expectDoc("e  ");
    try testing.expect(!fx.rt.ws.current().isDirty());
}

test "a save that is refused tidies nothing: a file changed on disk is a conflict first" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.rt.settings.trim_trailing_whitespace = true;
    fx.rt.settings.final_newline = true;
    try fx.open("a.zig", "a  ", 0);
    try fx.rt.run(.{ .insert = "x" });
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.zig", .data = "other change on disk" });
    fx.rt.clearEvents();
    try fx.rt.run(.{ .file = .save });
    try fx.expectDoc("xa  "); // the buffer is as typed
    try fx.expectDisk("a.zig", "other change on disk");
    try testing.expect(fx.rt.ws.current().isDirty());
}
