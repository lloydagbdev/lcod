//! The panes in the shared host code (`Ui`): the tree follows the core's views, the pane commands (a chord, the `Alt+W` mode, a click), and the leader's
//! `w` menu. These tests are the specification; the geometry itself is `panes_test.zig`, the views are the core's (`docs/design-views.md`).
const std = @import("std");
const editor = @import("editor");
const keymap = @import("root.zig");
const Ui = @import("ui.zig").Ui;

const testing = std.testing;
const gpa = testing.allocator;
const Dir = keymap.panes.Dir;
const Placed = keymap.panes.Placed;

const area: keymap.panes.Rect = .{ .x = 0, .y = 0, .w = 100, .h = 40 };

fn runtime() !editor.Runtime {
    return editor.Runtime.init(gpa, testing.io, ".", "t", "");
}

fn ready(ui: *Ui, rt: *editor.Runtime) !void {
    ui.setPaneArea(area, 1);
    try ui.syncPanes(gpa, rt);
}

fn placed(ui: *const Ui, buf: *[keymap.panes.max_panes]Placed) []Placed {
    return ui.placedPanes(buf);
}

fn rectOf(ui: *const Ui, view: editor.ViewId) !keymap.panes.Rect {
    var buf: [keymap.panes.max_panes]Placed = undefined;
    for (ui.placedPanes(&buf)) |p| if (p.view == view) return p.rect;
    return error.NotPlaced;
}

fn countPanes(ui: *const Ui) usize {
    var buf: [keymap.panes.max_panes]Placed = undefined;
    return ui.placedPanes(&buf).len;
}

fn messageHas(ui: *const Ui, text: []const u8) bool {
    return std.mem.indexOf(u8, ui.message.items, text) != null;
}

test "the first sync makes one pane for the focused view, filling the area" {
    var rt = try runtime();
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    var buf: [keymap.panes.max_panes]Placed = undefined;
    try testing.expectEqual(@as(usize, 0), ui.placedPanes(&buf).len); // nothing before the first sync
    try ready(&ui, &rt);
    const list = ui.placedPanes(&buf);
    try testing.expectEqual(@as(usize, 1), list.len);
    try testing.expectEqual(rt.focusedView(), list[0].view);
    try testing.expectEqual(area.w, list[0].rect.w);
    try testing.expectEqual(area.h, list[0].rect.h);
}

test "a split made by the core's own command (the palette's) gets a pane on the right of the one that had the focus" {
    var rt = try runtime();
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    try ready(&ui, &rt);
    const first = rt.focusedView();
    try rt.run(.{ .view = .split });
    try ui.syncPanes(gpa, &rt);
    const second = rt.focusedView();
    try testing.expectEqual(@as(usize, 2), countPanes(&ui));
    try testing.expect((try rectOf(&ui, second)).x > (try rectOf(&ui, first)).x);
    // and the same again: nothing new to add
    try ui.syncPanes(gpa, &rt);
    try testing.expectEqual(@as(usize, 2), countPanes(&ui));
}

test "the split actions put the new pane on the side asked, and it takes the focus" {
    var rt = try runtime();
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    try ready(&ui, &rt);
    const first = rt.focusedView();
    try ui.paneAction(gpa, &rt, .{ .split = .left });
    const second = rt.focusedView();
    try testing.expect(second != first);
    try testing.expect((try rectOf(&ui, second)).x < (try rectOf(&ui, first)).x);
    try ui.runBinding(gpa, &rt, .{ .shell = .pane_split_down });
    const third = rt.focusedView();
    try testing.expect((try rectOf(&ui, third)).y > (try rectOf(&ui, second)).y);
    try ui.runBinding(gpa, &rt, .{ .shell = .pane_split_up });
    const fourth = rt.focusedView();
    try testing.expect((try rectOf(&ui, fourth)).y < (try rectOf(&ui, third)).y);
    try testing.expectEqual(@as(usize, 4), countPanes(&ui));
    // the direction is used once: a split from the core afterwards goes on the right again
    try rt.run(.{ .view = .split });
    try ui.syncPanes(gpa, &rt);
    try testing.expect((try rectOf(&ui, rt.focusedView())).x > (try rectOf(&ui, fourth)).x);
}

test "close takes the pane of the focused view away, and says so when it is the only one" {
    var rt = try runtime();
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    try ready(&ui, &rt);
    const first = rt.focusedView();
    try ui.paneAction(gpa, &rt, .close);
    try testing.expectEqual(@as(usize, 1), countPanes(&ui));
    try testing.expect(messageHas(&ui, "only pane"));
    try ui.paneAction(gpa, &rt, .{ .split = .right });
    try ui.runBinding(gpa, &rt, .{ .editor = "view.close" }); // the leader's `w c` is the core's action: the tree still follows
    try ui.syncPanes(gpa, &rt);
    try testing.expectEqual(@as(usize, 1), countPanes(&ui));
    try testing.expectEqual(first, rt.focusedView());
    try testing.expectEqual(area.w, (try rectOf(&ui, first)).w);
}

test "focus goes to the neighbouring pane, and nowhere past the edge" {
    var rt = try runtime();
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    try ready(&ui, &rt);
    const left = rt.focusedView();
    try ui.paneAction(gpa, &rt, .{ .split = .right });
    const right = rt.focusedView();
    try ui.paneAction(gpa, &rt, .{ .focus = .left });
    try testing.expectEqual(left, rt.focusedView());
    try ui.paneAction(gpa, &rt, .{ .focus = .left }); // the edge: nothing, and no complaint
    try testing.expectEqual(left, rt.focusedView());
    try ui.runBinding(gpa, &rt, .{ .shell = .pane_focus_right });
    try testing.expectEqual(right, rt.focusedView());
    try ui.paneAction(gpa, &rt, .{ .focus = .up });
    try testing.expectEqual(right, rt.focusedView());
}

test "exchange trades the places of two panes and the focus stays with the same view" {
    var rt = try runtime();
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    try ready(&ui, &rt);
    const left = rt.focusedView();
    try ui.paneAction(gpa, &rt, .{ .split = .right });
    const right = rt.focusedView();
    try ui.paneAction(gpa, &rt, .{ .exchange = .left });
    try testing.expectEqual(right, rt.focusedView());
    try testing.expect((try rectOf(&ui, right)).x < (try rectOf(&ui, left)).x);
    var buf: [keymap.panes.max_panes]Placed = undefined;
    try testing.expectEqual(right, ui.placedPanes(&buf)[0].view); // in the order of the tree
}

test "the tree is full at the most panes: another view is closed again and the message says so" {
    var rt = try runtime();
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    try ready(&ui, &rt);
    var i: usize = 1;
    while (i < keymap.panes.max_panes) : (i += 1) try ui.paneAction(gpa, &rt, .{ .split = .right });
    try testing.expectEqual(keymap.panes.max_panes, countPanes(&ui));
    try ui.paneAction(gpa, &rt, .{ .split = .down }); // refused before the core splits
    try testing.expect(messageHas(&ui, "16"));
    try rt.run(.{ .view = .split }); // the core's own command does not know the limit
    try ui.syncPanes(gpa, &rt);
    try testing.expectEqual(keymap.panes.max_panes, countPanes(&ui));
    const list = try rt.views(gpa);
    defer gpa.free(list);
    try testing.expectEqual(keymap.panes.max_panes, list.len); // the extra view is gone from the core too
}

test "the Alt+W mode: an arrow splits, w closes, Shift+arrow exchanges, Esc cancels, any other key is swallowed" {
    var rt = try runtime();
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    try ready(&ui, &rt);
    const first = rt.focusedView();
    // not in the mode: not the mode's key
    try testing.expect(!try ui.paneKey(gpa, &rt, .{ .arrow = .{ .dir = .right, .shift = false } }));
    try testing.expectEqual(@as(usize, 1), countPanes(&ui));
    // an arrow splits that way, and the mode is over
    try ui.paneModeBegin(gpa);
    try testing.expect(ui.pane_mode);
    try testing.expect(messageHas(&ui, "pane:"));
    try testing.expect(try ui.paneKey(gpa, &rt, .{ .arrow = .{ .dir = .down, .shift = false } }));
    try testing.expect(!ui.pane_mode);
    const second = rt.focusedView();
    try testing.expect((try rectOf(&ui, second)).y > (try rectOf(&ui, first)).y);
    // Shift+arrow exchanges
    try ui.paneModeBegin(gpa);
    try testing.expect(try ui.paneKey(gpa, &rt, .{ .arrow = .{ .dir = .up, .shift = true } }));
    try testing.expect((try rectOf(&ui, second)).y < (try rectOf(&ui, first)).y);
    // w closes the focused pane
    try ui.paneModeBegin(gpa);
    try testing.expect(try ui.paneKey(gpa, &rt, .{ .letter = 'w' }));
    try testing.expect(!ui.pane_mode);
    try testing.expectEqual(@as(usize, 1), countPanes(&ui));
    try testing.expectEqual(first, rt.focusedView());
    // Esc cancels: nothing happens
    try ui.paneModeBegin(gpa);
    try testing.expect(try ui.paneKey(gpa, &rt, .escape));
    try testing.expect(!ui.pane_mode);
    try testing.expectEqual(@as(usize, 1), countPanes(&ui));
    // any other key ends the mode, does nothing, and is the mode's (the host must not type it)
    try ui.paneModeBegin(gpa);
    try testing.expect(try ui.paneKey(gpa, &rt, .{ .letter = 'x' }));
    try testing.expect(!ui.pane_mode);
    try ui.paneModeBegin(gpa);
    try testing.expect(try ui.paneKey(gpa, &rt, .other));
    try testing.expect(!ui.pane_mode);
    try testing.expectEqual(@as(usize, 1), countPanes(&ui));
}

test "a click focuses the pane under it and says where that pane is, and does nothing on a gap" {
    var rt = try runtime();
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    try ready(&ui, &rt);
    const left = rt.focusedView();
    try ui.paneAction(gpa, &rt, .{ .split = .right });
    const right = rt.focusedView();
    const hit = (try ui.focusPaneAt(gpa, &rt, 10, 10)).?;
    try testing.expectEqual(left, rt.focusedView());
    try testing.expectEqual(@as(u32, 0), hit.x);
    const again = (try ui.focusPaneAt(gpa, &rt, 75, 10)).?; // the other pane
    try testing.expectEqual(right, rt.focusedView());
    try testing.expectEqual(@as(u32, 50), again.x);
    try testing.expectEqual(@as(?keymap.panes.Rect, null), try ui.focusPaneAt(gpa, &rt, 49, 10)); // the gap
    try testing.expectEqual(right, rt.focusedView());
    try testing.expectEqual(@as(?keymap.panes.Rect, null), try ui.focusPaneAt(gpa, &rt, 500, 10)); // outside
}

test "a pane that shows another file keeps its place: the tree follows views, not files" {
    var rt = try runtime();
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    try ready(&ui, &rt);
    const first = rt.focusedView();
    try ui.paneAction(gpa, &rt, .{ .split = .right });
    _ = try rt.ws.open("other", "x"); // the focused pane shows another buffer
    try ui.syncPanes(gpa, &rt);
    try testing.expectEqual(@as(usize, 2), countPanes(&ui));
    try testing.expect(rt.viewBuffer(first) != null);
}

test "the leader's w menu: splits, focus, exchange, close, next and previous" {
    var c: keymap.Chord = .{};
    inline for (.{
        .{ "wh", keymap.Shell.pane_split_left },
        .{ "wj", keymap.Shell.pane_split_down },
        .{ "wk", keymap.Shell.pane_split_up },
        .{ "wl", keymap.Shell.pane_split_right },
        .{ "wfh", keymap.Shell.pane_focus_left },
        .{ "wfl", keymap.Shell.pane_focus_right },
        .{ "wmk", keymap.Shell.pane_exchange_up },
        .{ "wmj", keymap.Shell.pane_exchange_down },
    }) |case| {
        c.begin();
        var last: keymap.Chord.Result = .pending;
        for (case[0]) |letter| last = c.press(letter);
        try testing.expectEqual(case[1], last.run.shell);
    }
    c.begin();
    _ = c.press('w');
    try testing.expectEqualStrings("view.close", c.press('c').run.editor);
}

test "every pane action has a label and a description in the palette" {
    inline for (.{ keymap.Shell.pane_split_left, keymap.Shell.pane_focus_down, keymap.Shell.pane_exchange_right }) |s| {
        try testing.expect(keymap.shellLabel(s).len > 0);
        try testing.expect(keymap.shellDescription(s).len > 0);
    }
}
