//! The marks list and the note prompt (`marks.zig`, `Alt+K m l` and `Alt+K m e`).
const std = @import("std");
const editor = @import("editor");
const keymap = @import("root.zig");
const Ui = @import("ui.zig").Ui;

const testing = std.testing;
const gpa = testing.allocator;

const Fx = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    rt: editor.Runtime,
    ui: Ui,

    fn init(fx: *Fx) !void {
        fx.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        fx.root = try fx.tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
        errdefer gpa.free(fx.root);
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.zig", .data = "one\ntwo\nthree\nfour\n" });
        fx.rt = try editor.Runtime.init(gpa, testing.io, fx.root, "t", "");
        errdefer fx.rt.deinit();
        fx.rt.lsp.enabled = false;
        fx.rt.syn.enabled = false;
        fx.ui = .{};
        _ = try fx.rt.open("a.zig");
    }

    fn deinit(fx: *Fx) void {
        fx.ui.deinit(gpa);
        fx.rt.deinit();
        gpa.free(fx.root);
        fx.tmp.cleanup();
    }

    fn mark(fx: *Fx, line: usize) !void {
        try fx.rt.run(.{ .move = .{ .to_line_cell = .{ .line = line - 1, .cell = 0 } } });
        try fx.rt.run(.mark_toggle);
    }
};

test "the list shows path, line, note and the line's text, and Enter goes to the mark" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.mark(2);
    try fx.rt.run(.{ .mark_note = "look here" });
    try fx.mark(4);
    try fx.rt.run(.{ .move = .{ .to_line_cell = .{ .line = 0, .cell = 0 } } });
    try fx.ui.runBinding(gpa, &fx.rt, .{ .shell = .marks_list });
    try testing.expect(fx.ui.finder.open);
    try testing.expectEqual(Ui.FinderKind.marks, fx.ui.finder_kind);
    const items = fx.ui.finder.items.items;
    try testing.expectEqual(@as(usize, 2), items.len);
    try testing.expectEqualStrings("a.zig:2  look here  | two", items[0].label);
    try testing.expectEqualStrings("a.zig:4  | four", items[1].label);
    try keymap.marks.choose(&fx.ui, gpa, &fx.rt, 1);
    try testing.expect(!fx.ui.finder.open);
    var snap = editor.Snapshot.init(gpa);
    defer snap.deinit();
    _ = try fx.rt.snapshot(&snap, 10, 0);
    try testing.expectEqual(@as(usize, 3), snap.position.line);
}

test "no marks: no list, and the message says so" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.ui.runBinding(gpa, &fx.rt, .{ .shell = .marks_list });
    try testing.expect(!fx.ui.finder.open);
    try testing.expectEqualStrings("no marks", fx.ui.message.items);
}

test "the note prompt sets the note of the mark on the caret's line, and makes the mark when there is none" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.rt.run(.{ .move = .{ .to_line_cell = .{ .line = 2, .cell = 0 } } });
    try fx.ui.runBinding(gpa, &fx.rt, .{ .shell = .mark_note_prompt });
    try testing.expect(fx.ui.prompt.open);
    try testing.expectEqual(keymap.Prompt.Kind.mark_note, fx.ui.prompt.kind);
    try fx.ui.prompt.insert(gpa, "check \"this\"");
    _ = try fx.ui.modalKey(gpa, &fx.rt, .enter);
    try testing.expect(!fx.ui.prompt.open);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const list = try fx.rt.markList(arena.allocator());
    try testing.expectEqual(@as(usize, 1), list.len);
    try testing.expectEqual(@as(u32, 3), list[0].line);
    try testing.expectEqualStrings("check \"this\"", list[0].note);
}
