//! Moving a pane by the keyboard (`Alt+W m`), through the shared UI over the terminal's cell layout.
const std = @import("std");
const editor = @import("editor");
const keymap = @import("root.zig");
const Ui = @import("ui.zig").Ui;

const testing = std.testing;
const gpa = testing.allocator;
const Dir = keymap.panes.Dir;
const Rect = keymap.panes.Rect;

const area: Rect = .{ .x = 0, .y = 0, .w = 100, .h = 40 };

const Fx = struct {
    rt: editor.Runtime,
    ui: Ui,
    /// The pane on the left, and the one on the right, which has the focus after `init`.
    a: editor.ViewId,
    b: editor.ViewId,

    fn init(fx: *Fx) !void {
        fx.rt = try editor.Runtime.init(gpa, testing.io, ".", "t", "");
        fx.ui = .{};
        fx.ui.setPaneArea(area, 1);
        try fx.ui.syncPanes(gpa, &fx.rt);
        fx.a = fx.rt.focusedView();
        try fx.ui.paneAction(gpa, &fx.rt, .{ .split = .right });
        fx.b = fx.rt.focusedView();
    }
    fn deinit(fx: *Fx) void {
        fx.ui.deinit(gpa);
        fx.rt.deinit();
    }
    fn key(fx: *Fx, k: Ui.PaneKey) !void {
        _ = try fx.ui.paneKey(gpa, &fx.rt, k);
    }
    fn arrow(fx: *Fx, dir: Dir) !void {
        try fx.key(.{ .arrow = .{ .dir = dir, .shift = false } });
    }
    /// Alt+W, then m.
    fn begin(fx: *Fx) !void {
        try fx.ui.paneModeBegin(gpa);
        try fx.key(.{ .letter = 'm' });
    }
    fn rect(fx: *Fx, view: editor.ViewId) !Rect {
        var buf: [keymap.panes.max_panes]keymap.panes.Placed = undefined;
        for (fx.ui.placedPanes(&buf)) |p| if (p.view == view) return p.rect;
        return error.NotPlaced;
    }
    /// The move mode shows its keys as a list (like Alt+K's), headed `Alt+W › Move`.
    fn listed(fx: *Fx) !bool {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const ov = (try fx.ui.overlay(arena.allocator(), &fx.rt)) orelse return false;
        return std.mem.indexOf(u8, ov.header, "Move") != null and ov.rows.len == 3;
    }
    fn said(fx: *Fx, text: []const u8) bool {
        return std.mem.indexOf(u8, fx.ui.message.items, text) != null;
    }
};

test "arrows step through the other pane's places, from the pane being moved" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const left = try fx.rect(fx.a);
    try fx.begin();
    try testing.expect(fx.ui.paneModal());
    try testing.expect(try fx.listed());
    try testing.expect(!fx.said("move:")); // the status bar says nothing
    try testing.expect(fx.ui.moveTarget() == null); // nothing chosen yet
    try fx.arrow(.left); // the pane is the right one: the nearest place on its left is the left pane's right half
    try testing.expectEqual(keymap.panes.spotRect(left, .right), fx.ui.moveTarget().?);
    try fx.arrow(.left);
    try testing.expectEqual(left, fx.ui.moveTarget().?); // the middle: trade
    try fx.arrow(.left);
    try testing.expectEqual(keymap.panes.spotRect(left, .left), fx.ui.moveTarget().?);
    try fx.arrow(.left); // nothing further: it stays
    try testing.expectEqual(keymap.panes.spotRect(left, .left), fx.ui.moveTarget().?);
    try fx.arrow(.right);
    try fx.arrow(.down);
    try testing.expectEqual(keymap.panes.spotRect(left, .down), fx.ui.moveTarget().?);
    // nothing has moved yet
    try testing.expectEqual(left, try fx.rect(fx.a));
    try testing.expect(try fx.listed()); // the list stays through the keys
}

test "Enter moves the pane to the chosen place; it keeps the focus and the mode ends" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.begin();
    try fx.arrow(.left);
    try fx.arrow(.left);
    try fx.arrow(.left); // left half of the left pane
    try fx.key(.enter);
    try testing.expect(!fx.ui.paneModal());
    try testing.expect(fx.ui.moveTarget() == null);
    try testing.expect((try fx.rect(fx.b)).x < (try fx.rect(fx.a)).x);
    try testing.expectEqual(fx.b, fx.rt.focusedView());

    // trade: the middle
    try fx.begin();
    try fx.arrow(.right);
    try fx.arrow(.right);
    try fx.key(.enter);
    try testing.expect((try fx.rect(fx.b)).x > (try fx.rect(fx.a)).x);

    // under the other: stacked
    try fx.begin();
    try fx.arrow(.left);
    try fx.arrow(.left);
    try fx.arrow(.down);
    try fx.key(.enter);
    const a = try fx.rect(fx.a);
    const b = try fx.rect(fx.b);
    try testing.expectEqual(a.x, b.x);
    try testing.expect(b.y > a.y);
    var buf: [keymap.panes.max_panes]keymap.panes.Placed = undefined;
    try testing.expectEqual(@as(usize, 2), fx.ui.placedPanes(&buf).len);
}

test "Esc leaves the panes as they are; Enter with nothing chosen too; other keys are swallowed" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const before = try fx.rect(fx.b);
    try fx.begin();
    try fx.arrow(.left);
    try fx.key(.escape);
    try testing.expect(!fx.ui.paneModal() and fx.ui.moveTarget() == null);
    try testing.expectEqual(before, try fx.rect(fx.b));
    try fx.begin();
    try fx.key(.{ .letter = 'w' }); // not the close of the Alt+W mode
    try fx.key(.other);
    try testing.expect(fx.ui.paneModal());
    try fx.key(.enter);
    try testing.expect(!fx.ui.paneModal());
    try testing.expectEqual(before, try fx.rect(fx.b));
}

test "nothing to move to: one pane, or a dock with the focus" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.ui.paneAction(gpa, &fx.rt, .{ .dock_toggle = .bottom });
    try fx.begin();
    try testing.expect(!fx.ui.paneModal());
    try testing.expect(fx.said("Alt+Shift"));
    try fx.ui.paneAction(gpa, &fx.rt, .{ .dock_toggle = .bottom });
    try fx.ui.paneAction(gpa, &fx.rt, .close);
    try fx.begin();
    try testing.expect(!fx.ui.paneModal());
    try testing.expect(fx.said("only pane"));
}

test "the chord and the palette entry start the same mode" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.ui.runBinding(gpa, &fx.rt, .{ .shell = .pane_move });
    try testing.expect(fx.ui.paneModal());
    try testing.expect(try fx.listed());
}
