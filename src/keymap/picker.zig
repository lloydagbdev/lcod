//! The state of a picker over the open buffers. It is the host's: the core knows nothing of it. It is given the list
//! (`Runtime.buffers`), keeps which row is selected, and says which buffer was chosen; the host draws it
//! and runs the core's `switch_to` command with that id. The state is shared so the two hosts behave the same; each
//! draws it its own way.
const std = @import("std");
const editor = @import("editor");

pub const Picker = struct {
    /// The buffers, most recently used first, so the current one is on top and the previous one is next.
    items: []editor.BufferInfo = &.{},
    selected: usize = 0,
    open: bool = false,

    /// Opens the picker on `list` (what `Runtime.buffers` returned; the picker owns it from here), with the previous
    /// buffer selected: Enter at once goes back to it.
    pub fn show(p: *Picker, gpa: std.mem.Allocator, list: []editor.BufferInfo) void {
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

fn runtime(name: []const u8) !editor.Runtime {
    // contents, so that the first buffer is not the untouched scratch that the first opened file replaces
    return editor.Runtime.init(std.testing.allocator, std.testing.io, ".", name, "x");
}

test "it lists the most recently used first, and starts on the previous buffer" {
    const gpa = std.testing.allocator;
    var rt = try runtime("a");
    defer rt.deinit();
    const a = (try rt.buffers(gpa));
    const a_id = a[0].id;
    gpa.free(a);
    _ = try rt.open("picker-test-b");
    _ = try rt.open("picker-test-c");
    try rt.run(.{ .buffer = .{ .switch_to = a_id } }); // order of use: a, c, b

    var p: Picker = .{};
    defer p.hide(gpa);
    p.show(gpa, try rt.buffers(gpa));
    try std.testing.expect(p.open);
    try std.testing.expectEqualStrings("a", p.items[0].name);
    try std.testing.expectEqualStrings("picker-test-c", p.items[1].name);
    try std.testing.expectEqualStrings("picker-test-b", p.items[2].name);
    try std.testing.expectEqual(@as(usize, 1), p.selected); // the previous one

    try rt.run(.{ .buffer = .{ .switch_to = p.chosen().? } });
    var snap = editor.Snapshot.init(gpa);
    defer snap.deinit();
    _ = try rt.snapshot(&snap, 3, 0);
    try std.testing.expectEqualStrings("picker-test-c", snap.name);
}

test "moving stops at the ends, and a single buffer has only itself to pick" {
    const gpa = std.testing.allocator;
    var rt = try runtime("only");
    defer rt.deinit();
    var p: Picker = .{};
    defer p.hide(gpa);
    p.show(gpa, try rt.buffers(gpa));
    try std.testing.expectEqual(@as(usize, 0), p.selected);
    p.move(1);
    p.move(-5);
    try std.testing.expectEqual(@as(usize, 0), p.selected);
    try std.testing.expect(p.chosen() != null);

    _ = try rt.open("picker-test-two");
    _ = try rt.open("picker-test-three");
    p.show(gpa, try rt.buffers(gpa)); // showing again replaces the list
    p.move(10);
    try std.testing.expectEqual(@as(usize, 2), p.selected);
    p.hide(gpa);
    try std.testing.expect(!p.open);
    try std.testing.expect(p.chosen() == null);
}
