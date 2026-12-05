//! The user's markers as a list to choose from (`Alt+K m l`): `Runtime.markList` made into rows, `a.zig:12  note  | the line`, Enter goes there (`mark_goto`). Shared code of
//! both interfaces; the core owns the marks (`runtime_marks.zig`).
const std = @import("std");
const editor = @import("editor");
const keymap = @import("root.zig");

const Ui = keymap.Ui;

/// Shows the marks in the fuzzy list (title `Marks`, `Ui.finder_kind` `.marks`); a row's `value` is its index in `Runtime.markList` (the index `mark_goto` and `mark_remove`
/// take). No marks: no list, and the message `no marks`. Dropped, with `marks: close the prompt first`, while a prompt or a picker has the keys.
pub fn show(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
    if (ui.prompt.open or ui.picker.open or ui.files.open) return ui.say(gpa, "marks: close the prompt first", .{});
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const list = try rt.markList(arena.allocator());
    if (list.len == 0) return ui.say(gpa, "no marks", .{});
    ui.hideFinder(gpa);
    var items: std.ArrayList(keymap.FinderItem) = .empty;
    defer items.deinit(gpa);
    for (list, 0..) |m, i| {
        // an agent's mark says so (and its kind), so it is not taken for the person's own: `a.zig:12  [agent opencode, suggestion]  note  | the line`
        const who = if (m.meta.author_kind == .agent)
            try std.fmt.allocPrint(arena.allocator(), "  [agent {s}{s}{s}]", .{ m.meta.author, if (m.meta.kind == .pin) "" else ", ", if (m.meta.kind == .pin) "" else @tagName(m.meta.kind) })
        else
            "";
        const label = if (m.note.len > 0)
            try std.fmt.allocPrint(arena.allocator(), "{s}:{d}{s}  {s}  | {s}", .{ m.path, m.line, who, m.note, m.text })
        else
            try std.fmt.allocPrint(arena.allocator(), "{s}:{d}{s}  | {s}", .{ m.path, m.line, who, m.text });
        try items.append(gpa, .{ .label = label, .value = i });
    }
    ui.finder_kind = .marks;
    try ui.finder.show(gpa, "Marks", items.items);
}

/// What Enter on the row with this `index` does: the list closes, then the mark is gone to (the file is opened when it is not the current one).
pub fn choose(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, index: usize) !void {
    ui.hideFinder(gpa);
    try rt.run(.{ .mark_goto = index });
}
