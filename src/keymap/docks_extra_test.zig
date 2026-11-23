//! Docks beyond the specification tests in `ui_docks_test.zig`: the awkward areas, and Esc giving the focus back to the panes.
const std = @import("std");
const editor = @import("editor");
const keymap = @import("root.zig");
const Ui = @import("ui.zig").Ui;

const testing = std.testing;
const gpa = testing.allocator;
const panes = keymap.panes;
const Rect = panes.Rect;

const area: Rect = .{ .x = 0, .y = 0, .w = 100, .h = 40 };

fn runtime() !editor.Runtime {
    return editor.Runtime.init(gpa, testing.io, ".", "t", "");
}

fn ready(ui: *Ui, rt: *editor.Runtime) !void {
    ui.setPaneArea(area, 1);
    try ui.syncPanes(gpa, rt);
}

fn right(r: Rect) u32 {
    return r.x + r.w;
}

fn bottom(r: Rect) u32 {
    return r.y + r.h;
}

fn inside(r: Rect, outer: Rect) bool {
    return r.x >= outer.x and r.y >= outer.y and right(r) <= right(outer) and bottom(r) <= bottom(outer);
}

test "a dock open when the area shrinks below its minimum: no panic, and the panes keep what is left" {
    var rt = try runtime();
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    try ready(&ui, &rt);
    for (panes.Dock.all) |d| try ui.paneAction(gpa, &rt, .{ .dock_toggle = d });
    // The docks fit at first: the left one takes its cells from the panes.
    var dock_buf: [3]Ui.PlacedDock = undefined;
    try testing.expect(ui.placedDocks(&dock_buf).len == 3);

    const tiny: Rect = .{ .x = 0, .y = 0, .w = 10, .h = 3 };
    ui.setPaneArea(tiny, 1);
    try ui.syncPanes(gpa, &rt);
    for (ui.placedDocks(&dock_buf)) |p| {
        try testing.expect(inside(p.rect, tiny)); // a dock that cannot fit is 0 cells, not a negative or a panic
        try testing.expect(p.rect.w == 0 or p.rect.h == 0);
    }
    var pane_buf: [panes.max_panes]panes.Placed = undefined;
    const placed = ui.placedPanes(&pane_buf);
    try testing.expectEqual(@as(usize, 1), placed.len);
    try testing.expect(inside(placed[0].rect, tiny));
    try testing.expectEqual(tiny, placed[0].rect); // the whole tiny area is the pane's

    // And back: the docks come back with the size they kept.
    ui.setPaneArea(area, 1);
    try ui.syncPanes(gpa, &rt);
    try testing.expect(ui.placedDocks(&dock_buf).len == 3);
    for (ui.placedDocks(&dock_buf)) |p| try testing.expect(p.rect.w > 0 and p.rect.h > 0);
    const back = ui.placedPanes(&pane_buf);
    try testing.expect(inside(back[0].rect, area));
}

test "Esc leaves a focused dock open and gives the focus back to the pane that had it" {
    var rt = try runtime();
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    try ready(&ui, &rt);
    const view = rt.focusedView();
    try ui.paneAction(gpa, &rt, .{ .dock_toggle = .left });
    try testing.expectEqual(@as(?panes.Dock, .left), ui.dockFocused());
    try testing.expect(try ui.escape(gpa, &rt));
    try testing.expectEqual(@as(?panes.Dock, null), ui.dockFocused());
    try testing.expect(ui.dockOpen(.left)); // Esc is the way out, not the way to close
    try testing.expectEqual(view, rt.focusedView());
    try testing.expect(!try ui.escape(gpa, &rt)); // nothing left to leave: the key is the editor's again
}

test "the right dock: left is the panes, the other ways are nothing; the bottom dock's right is the right dock" {
    var rt = try runtime();
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    try ready(&ui, &rt);
    const view = rt.focusedView();
    try ui.paneAction(gpa, &rt, .{ .dock_toggle = .right });
    try testing.expectEqual(@as(?panes.Dock, .right), ui.dockFocused());
    try ui.paneAction(gpa, &rt, .{ .focus = .up });
    try ui.paneAction(gpa, &rt, .{ .focus = .right });
    try testing.expectEqual(@as(?panes.Dock, .right), ui.dockFocused()); // neither way leaves it
    try ui.paneAction(gpa, &rt, .{ .focus = .left });
    try testing.expectEqual(@as(?panes.Dock, null), ui.dockFocused());
    try testing.expectEqual(view, rt.focusedView());
    try ui.paneAction(gpa, &rt, .{ .focus = .right }); // no pane to the right: the open dock
    try testing.expectEqual(@as(?panes.Dock, .right), ui.dockFocused());

    try ui.paneAction(gpa, &rt, .{ .dock_toggle = .bottom });
    try testing.expectEqual(@as(?panes.Dock, .bottom), ui.dockFocused());
    try ui.paneAction(gpa, &rt, .{ .focus = .left }); // the left dock is closed: no target
    try testing.expectEqual(@as(?panes.Dock, .bottom), ui.dockFocused());
    try ui.paneAction(gpa, &rt, .{ .focus = .right }); // the bottom dock lies between the side docks
    try testing.expectEqual(@as(?panes.Dock, .right), ui.dockFocused());
}
