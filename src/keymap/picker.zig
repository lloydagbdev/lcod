//! The state of a picker over the open buffers. It is the host's: the core knows nothing of it. It asks the workspace
//! for the list (`Workspace.buffers`), keeps which row is selected, and says which buffer was chosen; the host draws it
//! and runs the core's `switch_to` command with that id. The state is shared so the two hosts behave the same; each
//! draws it its own way.
const std = @import("std");
const editor = @import("editor");

pub const Picker = struct {
    /// The buffers, most recently used first, so the current one is on top and the previous one is next.
    items: []editor.BufferInfo = &.{},
    selected: usize = 0,
    open: bool = false,

    /// Opens the picker on the workspace's buffers, with the previous buffer selected: Enter at once goes back to it.
    pub fn show(p: *Picker, gpa: std.mem.Allocator, ws: *const editor.Workspace) !void {
        const list = try ws.buffers(gpa);
        std.mem.sort(editor.BufferInfo, list, {}, newestFirst);
        p.hide(gpa);
        p.items = list;
        p.selected = @min(1, list.len -| 1);
        p.open = true;
    }

    pub fn hide(p: *Picker, gpa: std.mem.Allocator) void {
        if (p.items.len > 0) gpa.free(p.items);
        p.items = &.{};
        p.open = false;
    }

    /// Up or down one row, stopping at the ends.
    pub fn move(p: *Picker, delta: isize) void {
        if (p.items.len == 0) return;
        const next = std.math.clamp(@as(isize, @intCast(p.selected)) + delta, 0, @as(isize, @intCast(p.items.len - 1)));
        p.selected = @intCast(next);
    }

    /// The id of the selected buffer.
    pub fn chosen(p: *const Picker) ?editor.BufferId {
        return if (p.selected < p.items.len) p.items[p.selected].id else null;
    }
};

fn newestFirst(_: void, a: editor.BufferInfo, b: editor.BufferInfo) bool {
    return a.last_used > b.last_used;
}

test "it lists the most recently used first, and starts on the previous buffer" {
    var ws = try editor.Workspace.init(std.testing.allocator, "a", "");
    defer ws.deinit();
    const a = ws.currentId();
    _ = try ws.open("b", "");
    _ = try ws.open("c", "");
    try ws.run(.{ .buffer = .{ .switch_to = a } }); // order of use: a, c, b

    var p: Picker = .{};
    defer p.hide(std.testing.allocator);
    try p.show(std.testing.allocator, &ws);
    try std.testing.expect(p.open);
    try std.testing.expectEqualStrings("a", p.items[0].name);
    try std.testing.expectEqualStrings("c", p.items[1].name);
    try std.testing.expectEqualStrings("b", p.items[2].name);
    try std.testing.expectEqual(@as(usize, 1), p.selected); // the previous one

    try ws.run(.{ .buffer = .{ .switch_to = p.chosen().? } });
    try std.testing.expectEqualStrings("c", ws.currentName());
}

test "moving stops at the ends, and a single buffer has only itself to pick" {
    var ws = try editor.Workspace.init(std.testing.allocator, "only", "");
    defer ws.deinit();
    var p: Picker = .{};
    defer p.hide(std.testing.allocator);
    try p.show(std.testing.allocator, &ws);
    try std.testing.expectEqual(@as(usize, 0), p.selected);
    p.move(1);
    p.move(-5);
    try std.testing.expectEqual(@as(usize, 0), p.selected);
    try std.testing.expectEqual(ws.currentId(), p.chosen().?);

    _ = try ws.open("two", "");
    _ = try ws.open("three", "");
    try p.show(std.testing.allocator, &ws); // showing again replaces the list
    p.move(10);
    try std.testing.expectEqual(@as(usize, 2), p.selected);
    p.hide(std.testing.allocator);
    try std.testing.expect(!p.open);
    try std.testing.expect(p.chosen() == null);
}
