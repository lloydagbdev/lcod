//! A language inside another, through the runtime: a Python fence in a Markdown file is coloured as Python, and the colours follow the typing inside it. These tests are the
//! specification; the mechanism is in `src/syntax`.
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
        fx.rt = try Runtime.init(testing.allocator, testing.io, fx.root, "scratch", "");
        errdefer fx.rt.deinit();
        fx.snap = core.Snapshot.init(testing.allocator);
    }

    fn deinit(fx: *Fx) void {
        fx.snap.deinit();
        fx.rt.deinit();
        testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    fn open(fx: *Fx, name: []const u8, text: []const u8) !void {
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = text });
        _ = try fx.rt.open(name);
    }

    fn classAt(fx: *Fx, row: usize, start: usize) !?core.SyntaxClass {
        _ = try fx.rt.snapshot(&fx.snap, 20, 0);
        for (fx.snap.rows()[row].decorations) |d| {
            if (d.kind == .syntax and d.start == start) return d.class;
        }
        return null;
    }
};

test "a Python fence in a Markdown file is coloured as Python, and the colours follow the typing in it" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("notes.md", "# Title\n\n```python\nx = 42\n```\n\nText.\n");
    try testing.expectEqual(@as(?core.SyntaxClass, .keyword), try fx.classAt(0, 2)); // the heading
    try testing.expectEqual(@as(?core.SyntaxClass, .number), try fx.classAt(3, 4)); // 42, in the fence

    // type "def f(): pass" on a new line inside the fence: the new keyword is found, and what is below moves
    try fx.rt.run(.{ .move = .{ .to_line_col = .{ .line = 3, .col = 6 } } });
    try fx.rt.run(.{ .insert = "\ndef f(): pass" });
    try testing.expectEqual(@as(?core.SyntaxClass, .keyword), try fx.classAt(4, 0)); // def
    try testing.expectEqual(@as(?core.SyntaxClass, .number), try fx.classAt(3, 4)); // 42 still
    try fx.rt.run(.undo);
    try testing.expect((try fx.classAt(4, 0)) != core.SyntaxClass.keyword); // the closing fence's row again: not Python code

    // change the language of the fence: the code is coloured as the new one
    try fx.rt.run(.{ .move = .{ .to_line_col = .{ .line = 2, .col = 9 } } }); // the end of "```python"
    try fx.rt.run(.delete_back);
    try testing.expectEqual(@as(?core.SyntaxClass, null), try fx.classAt(3, 4)); // "pytho": no such language, plain
}
