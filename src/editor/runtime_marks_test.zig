//! User markers through the runtime (`runtime_marks.zig`): toggle, note, list, next and previous across files, go to, remove, clear, and the file that keeps them.
//! These tests are the specification.
const std = @import("std");
const core = @import("root.zig");

const testing = std.testing;
const Runtime = core.Runtime;

const a_text = "a1\na2\na3\na4\na5\na6\na7\na8\n";
const b_text = "b1\nb2\nb3\nb4\n";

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
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.zig", .data = a_text });
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "b.zig", .data = b_text });
        try fx.start();
        _ = try fx.rt.open("a.zig");
    }

    /// A runtime on the directory (a second one, after `stop`, is the editor started again).
    fn start(fx: *Fx) !void {
        fx.rt = try Runtime.init(testing.allocator, testing.io, fx.root, "scratch", "");
        fx.rt.lsp.enabled = false;
        fx.rt.syn.enabled = false;
        fx.rt.dap.enabled = false;
        fx.snap = core.Snapshot.init(testing.allocator);
    }

    fn stop(fx: *Fx) void {
        fx.snap.deinit();
        fx.rt.deinit();
    }

    fn deinit(fx: *Fx) void {
        fx.stop();
        testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    fn line(fx: *Fx, n: usize) !void {
        try fx.rt.run(.{ .move = .{ .to_line_cell = .{ .line = n - 1, .cell = 0 } } });
    }

    fn mark(fx: *Fx, n: usize) !void {
        try fx.line(n);
        try fx.rt.run(.mark_toggle);
    }

    fn snapshot(fx: *Fx) !void {
        fx.snap.version = 0;
        _ = try fx.rt.snapshot(&fx.snap, 12, 0);
    }

    /// The text of the line the primary caret is on, and the name of the current buffer's first row text: where the caret is.
    fn caretText(fx: *Fx) ![]const u8 {
        try fx.snapshot();
        for (fx.snap.rows()) |r| if (r.primary != null) return r.text;
        return "";
    }

    fn message(fx: *Fx) ![]const u8 {
        try fx.snapshot();
        return fx.snap.debug_message;
    }
};

fn expectMark(m: core.MarkInfo, path: []const u8, line: u32, note: []const u8, text: []const u8) !void {
    try testing.expectEqualStrings(path, m.path);
    try testing.expectEqual(line, m.line);
    try testing.expectEqualStrings(note, m.note);
    try testing.expectEqualStrings(text, m.text);
}

test "toggle puts a mark on the caret's line and takes it off; the row says so; a breakpoint on the same line is another thing" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.mark(3);
    try fx.snapshot();
    try testing.expect(fx.snap.rows()[2].user_mark);
    try testing.expect(!fx.snap.rows()[1].user_mark);
    try testing.expect(!fx.snap.rows()[2].breakpoint);
    try fx.rt.run(.debug_breakpoint);
    try fx.snapshot();
    try testing.expect(fx.snap.rows()[2].user_mark and fx.snap.rows()[2].breakpoint);
    try fx.rt.run(.debug_breakpoint); // the breakpoint off: the mark stays
    try fx.snapshot();
    try testing.expect(fx.snap.rows()[2].user_mark and !fx.snap.rows()[2].breakpoint);
    try fx.rt.run(.mark_toggle);
    try fx.snapshot();
    try testing.expect(!fx.snap.rows()[2].user_mark);
}

test "a mark moves with its line when the text above changes, and goes when its line does" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.mark(3);
    try fx.mark(6);
    try fx.line(1);
    try fx.rt.run(.{ .insert = "new\n" });
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var list = try fx.rt.markList(arena.allocator());
    try testing.expectEqual(@as(usize, 2), list.len);
    try testing.expectEqual(@as(u32, 4), list[0].line);
    try testing.expectEqual(@as(u32, 7), list[1].line);
    try fx.line(4); // "a3": delete the whole line
    try fx.rt.run(.delete_lines);
    list = try fx.rt.markList(arena.allocator());
    try testing.expectEqual(@as(usize, 1), list.len);
    try testing.expectEqual(@as(u32, 6), list[0].line);
}

test "the list: path, line, note and the line's text, by path then line, across files, open or not" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.mark(6);
    try fx.mark(2);
    try fx.rt.run(.{ .mark_note = "first one" });
    _ = try fx.rt.open("b.zig");
    try fx.mark(3);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const list = try fx.rt.markList(arena.allocator());
    try testing.expectEqual(@as(usize, 3), list.len);
    try expectMark(list[0], "a.zig", 2, "first one", "a2");
    try expectMark(list[1], "a.zig", 6, "", "a6");
    try expectMark(list[2], "b.zig", 3, "", "b3");
}

test "a note sets the note of the mark on the caret's line, creates the mark when there is none, and empty leaves the mark" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.line(4);
    try fx.rt.run(.{ .mark_note = "check this" }); // no mark yet: it is made
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var list = try fx.rt.markList(arena.allocator());
    try testing.expectEqual(@as(usize, 1), list.len);
    try expectMark(list[0], "a.zig", 4, "check this", "a4");
    try fx.rt.run(.{ .mark_note = "" });
    list = try fx.rt.markList(arena.allocator());
    try testing.expectEqual(@as(usize, 1), list.len);
    try testing.expectEqualStrings("", list[0].note);
    // toggling a line with a note removes it, note and all; a new mark there has no note
    try fx.rt.run(.{ .mark_note = "again" });
    try fx.rt.run(.mark_toggle);
    try fx.rt.run(.mark_toggle);
    list = try fx.rt.markList(arena.allocator());
    try testing.expectEqualStrings("", list[0].note);
}

test "next and previous walk the project's list, open the file of the mark, and wrap" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.mark(3);
    try fx.mark(6);
    _ = try fx.rt.open("b.zig");
    try fx.mark(2);
    _ = try fx.rt.open("a.zig");
    try fx.line(1);
    try fx.rt.run(.mark_next);
    try testing.expectEqualStrings("a3", try fx.caretText());
    try fx.rt.run(.mark_next);
    try testing.expectEqualStrings("a6", try fx.caretText());
    try fx.rt.run(.mark_next); // the next one is in b.zig
    try testing.expectEqualStrings("b2", try fx.caretText());
    try fx.rt.run(.mark_next); // wraps to the first
    try testing.expectEqualStrings("a3", try fx.caretText());
    try fx.rt.run(.mark_previous); // wraps to the last
    try testing.expectEqualStrings("b2", try fx.caretText());
    try fx.rt.run(.mark_previous);
    try testing.expectEqualStrings("a6", try fx.caretText());
}

test "with no marks, next and previous say so and the caret stays" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.line(3);
    try fx.rt.run(.mark_next);
    try testing.expect(std.mem.indexOf(u8, try fx.message(), "no marks") != null);
    try testing.expectEqualStrings("a3", try fx.caretText());
    try fx.rt.run(.mark_previous);
    try testing.expectEqualStrings("a3", try fx.caretText());
}

test "go to opens the file and puts the caret on the line; remove takes the mark off; a wrong index says so" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.mark(3);
    _ = try fx.rt.open("b.zig");
    try fx.mark(2);
    _ = try fx.rt.open("a.zig");
    try fx.rt.run(.{ .mark_goto = 1 }); // b.zig:2
    try testing.expectEqualStrings("b2", try fx.caretText());
    try fx.rt.run(.{ .mark_goto = 0 });
    try testing.expectEqualStrings("a3", try fx.caretText());
    try fx.rt.run(.{ .mark_remove = 1 });
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var list = try fx.rt.markList(arena.allocator());
    try testing.expectEqual(@as(usize, 1), list.len);
    try testing.expectEqualStrings("a.zig", list[0].path);
    try fx.rt.run(.{ .mark_goto = 7 });
    try testing.expect(std.mem.indexOf(u8, try fx.message(), "no such mark") != null);
    try fx.rt.run(.{ .mark_remove = 7 });
    try testing.expect(std.mem.indexOf(u8, try fx.message(), "no such mark") != null);
    list = try fx.rt.markList(arena.allocator());
    try testing.expectEqual(@as(usize, 1), list.len);
}

test "clear removes the marks of the current file only" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.mark(3);
    try fx.mark(5);
    _ = try fx.rt.open("b.zig");
    try fx.mark(2);
    _ = try fx.rt.open("a.zig");
    try fx.rt.run(.mark_clear_file);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const list = try fx.rt.markList(arena.allocator());
    try testing.expectEqual(@as(usize, 1), list.len);
    try testing.expectEqualStrings("b.zig", list[0].path);
}

test "the marks are kept in .fugon/marks.zon: they survive the editor, and show on the rows when the file is opened again" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.mark(3);
    try fx.rt.run(.{ .mark_note = "keep \"this\"\nline two é" });
    _ = try fx.rt.open("b.zig");
    try fx.mark(2);
    const kept = try fx.tmp.dir.readFileAlloc(testing.io, ".fugon/marks.zon", testing.allocator, .limited(1 << 16));
    defer testing.allocator.free(kept);
    try testing.expect(std.mem.indexOf(u8, kept, "a.zig") != null);
    try testing.expect(std.mem.indexOf(u8, kept, "b.zig") != null);

    fx.stop(); // the editor ends ...
    try fx.start(); // ... and starts again on the same directory
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var list = try fx.rt.markList(arena.allocator()); // nothing is open: the list comes from the file
    try testing.expectEqual(@as(usize, 2), list.len);
    try expectMark(list[0], "a.zig", 3, "keep \"this\"\nline two é", "a3");
    try expectMark(list[1], "b.zig", 2, "", "b2");
    _ = try fx.rt.open("a.zig");
    try fx.snapshot();
    try testing.expect(fx.snap.rows()[2].user_mark);
    // an edit of the open buffer is what the list shows, and what is written
    try fx.line(1);
    try fx.rt.run(.{ .insert = "new\n" });
    list = try fx.rt.markList(arena.allocator());
    try testing.expectEqual(@as(u32, 4), list[0].line);
    fx.stop();
    try fx.start();
    list = try fx.rt.markList(arena.allocator());
    try testing.expectEqual(@as(u32, 4), list[0].line);
}

test "a mark past the end of a file that got shorter, an odd file and a file of a path that is gone do not break anything" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.tmp.dir.createDir(testing.io, ".fugon", .default_dir);
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = ".fugon/marks.zon", .data = ".{ .marks = .{ .{ .path = \"a.zig\", .line = 3, .note = \"ok\" }, .{ .path = \"a.zig\", .line = 400, .note = \"far\" }, .{ .path = \"gone.zig\", .line = 1, .note = \"\" } } }" });
    fx.stop();
    try fx.start();
    _ = try fx.rt.open("a.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const list = try fx.rt.markList(arena.allocator());
    // the one on line 3 is there; the one past the end of the file is dropped; one of a file that does not exist is kept as written (the file may come back)
    var found3 = false;
    for (list) |m| {
        if (std.mem.eql(u8, m.path, "a.zig")) {
            try testing.expect(m.line <= 8);
            if (m.line == 3) found3 = true;
        }
    }
    try testing.expect(found3);
    // garbage in the file: no marks, no crash, and the editor still works and rewrites it
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = ".fugon/marks.zon", .data = "this is {{ not zon \xff\xfe" });
    fx.stop();
    try fx.start();
    _ = try fx.rt.open("a.zig");
    const none = try fx.rt.markList(arena.allocator());
    try testing.expectEqual(@as(usize, 0), none.len);
    try fx.mark(2);
    const again = try fx.rt.markList(arena.allocator());
    try testing.expectEqual(@as(usize, 1), again.len);
}

test "the commands are available when they would do something" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try testing.expect(fx.rt.available(.mark_toggle));
    try testing.expect(fx.rt.available(.mark_next)); // it says "no marks" rather than being unavailable
    try testing.expect(fx.rt.available(.{ .mark_note = "x" }));
    try testing.expect(fx.rt.available(.{ .mark_goto = 0 }));
}
