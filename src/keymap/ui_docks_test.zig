//! Docks in the shared host code: the terminal's cell geometry (`keymap.panes.DockState`), the commands (a chord, a binding, the focus moving between the panes
//! and the docks), and what is left for the panes. These tests are the specification (`docs/ROADMAP.md`, "Next, before the debug pane: docks"); the window's
//! docks are the same commands over `tiles` and are tested in `src/desktop`. A dock is empty for now: nothing is typed into it.
const std = @import("std");
const editor = @import("editor");
const keymap = @import("root.zig");
const Ui = @import("ui.zig").Ui;

const testing = std.testing;
const gpa = testing.allocator;
const panes = keymap.panes;
const Rect = panes.Rect;
const Dock = panes.Dock;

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

fn disjoint(a: Rect, b: Rect) bool {
    return a.w == 0 or a.h == 0 or b.w == 0 or b.h == 0 or right(a) <= b.x or right(b) <= a.x or bottom(a) <= b.y or bottom(b) <= a.y;
}

fn dockRect(ui: *const Ui, d: Dock) ?Rect {
    var buf: [3]Ui.PlacedDock = undefined;
    for (ui.placedDocks(&buf)) |p| if (p.dock == d) return p.rect;
    return null;
}

fn paneRects(ui: *const Ui, buf: *[panes.max_panes]panes.Placed) []panes.Placed {
    return ui.placedPanes(buf);
}

fn toggle(ui: *Ui, rt: *editor.Runtime, d: Dock) !void {
    try ui.paneAction(gpa, rt, .{ .dock_toggle = d });
}

fn focus(ui: *Ui, rt: *editor.Runtime, dir: panes.Dir) !void {
    try ui.paneAction(gpa, rt, .{ .focus = dir });
}

// ---- the geometry, pure

test "no dock open: the panes have the whole area" {
    const s: panes.DockState = .{};
    const r = s.room(area, 1);
    try testing.expectEqual(area, r.panes);
    for (r.docks) |d| try testing.expect(d == null);
}

test "the left dock takes the whole height on the left, a gap, then the panes" {
    var s: panes.DockState = .{};
    s.open[Dock.left.index()] = true;
    s.size[Dock.left.index()] = 20;
    const r = s.room(area, 1);
    try testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 20, .h = 40 }, r.docks[Dock.left.index()].?);
    try testing.expectEqual(Rect{ .x = 21, .y = 0, .w = 79, .h = 40 }, r.panes);
}

test "the right dock takes the whole height on the right" {
    var s: panes.DockState = .{};
    s.open[Dock.right.index()] = true;
    s.size[Dock.right.index()] = 30;
    const r = s.room(area, 1);
    try testing.expectEqual(Rect{ .x = 70, .y = 0, .w = 30, .h = 40 }, r.docks[Dock.right.index()].?);
    try testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 69, .h = 40 }, r.panes);
}

test "the bottom dock lies between the side docks, under the panes" {
    var s: panes.DockState = .{};
    s.open = .{ true, true, true };
    s.size = .{ 20, 30, 8 };
    const r = s.room(area, 1);
    const l = r.docks[Dock.left.index()].?;
    const rr = r.docks[Dock.right.index()].?;
    const b = r.docks[Dock.bottom.index()].?;
    try testing.expectEqual(@as(u32, 40), l.h); // the side docks are as tall as the area
    try testing.expectEqual(@as(u32, 40), rr.h);
    try testing.expectEqual(right(l) + 1, b.x); // the bottom dock starts after the left one and its gap
    try testing.expectEqual(rr.x, right(b) + 1); // and ends before the right one's
    try testing.expectEqual(@as(u32, 40), bottom(b)); // it sits on the bottom edge
    try testing.expectEqual(@as(u32, 8), b.h);
    try testing.expectEqual(b.x, r.panes.x); // the panes are above it, the same width
    try testing.expectEqual(b.w, r.panes.w);
    try testing.expectEqual(b.y, bottom(r.panes) + 1);
}

test "a dock's size is kept between the smallest and its share of the room" {
    var s: panes.DockState = .{};
    s.open[Dock.left.index()] = true;
    s.size[Dock.left.index()] = 500;
    try testing.expect(s.room(area, 1).docks[Dock.left.index()].?.w <= 60); // 600 thousandths of 100
    s.size[Dock.left.index()] = 1;
    try testing.expectEqual(panes.dock_min, s.room(area, 1).docks[Dock.left.index()].?.w);
}

test "docks and panes never overlap and never leave the area, for any area and any sizes" {
    var prng = std.Random.DefaultPrng.init(0xd0c5);
    const rand = prng.random();
    for (0..2000) |_| {
        const a: Rect = .{ .x = rand.uintLessThan(u32, 5), .y = rand.uintLessThan(u32, 5), .w = rand.uintLessThan(u32, 140), .h = rand.uintLessThan(u32, 60) };
        var s: panes.DockState = .{};
        for (0..3) |i| {
            s.open[i] = rand.boolean();
            s.size[i] = rand.uintLessThan(u32, 200);
        }
        const gap = rand.uintLessThan(u32, 3);
        const r = s.room(a, gap);
        var rects: [4]Rect = undefined;
        var n: usize = 0;
        for (r.docks) |maybe| if (maybe) |d| {
            rects[n] = d;
            n += 1;
        };
        rects[n] = r.panes;
        n += 1;
        for (rects[0..n], 0..) |x, i| {
            try testing.expect(inside(x, a));
            for (rects[i + 1 .. n]) |y| try testing.expect(disjoint(x, y));
        }
    }
}

// ---- through the Ui: the terminal's own layout

test "showing a dock takes its room from the panes, and hiding it gives the room back" {
    var rt = try runtime();
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    try ready(&ui, &rt);
    var buf: [panes.max_panes]panes.Placed = undefined;
    try testing.expectEqual(@as(u32, 100), paneRects(&ui, &buf)[0].rect.w);
    try testing.expect(!ui.dockOpen(.left));
    try toggle(&ui, &rt, .left);
    try testing.expect(ui.dockOpen(.left));
    const d = dockRect(&ui, .left).?;
    const p = paneRects(&ui, &buf)[0].rect;
    try testing.expect(p.x >= right(d)); // beside the dock, not under it
    try testing.expectEqual(@as(u32, 100), right(p));
    try toggle(&ui, &rt, .left);
    try testing.expect(!ui.dockOpen(.left));
    try testing.expect(dockRect(&ui, .left) == null);
    try testing.expectEqual(@as(u32, 100), paneRects(&ui, &buf)[0].rect.w);
}

test "showing a dock gives it the focus, and hiding the focused dock gives the focus back to the panes" {
    var rt = try runtime();
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    try ready(&ui, &rt);
    const view = rt.focusedView();
    try toggle(&ui, &rt, .bottom);
    try testing.expectEqual(@as(?Dock, .bottom), ui.dockFocused());
    try testing.expectEqual(view, rt.focusedView()); // the core's focus is untouched
    try toggle(&ui, &rt, .bottom);
    try testing.expectEqual(@as(?Dock, null), ui.dockFocused());
    // hiding a dock that is not the focused one leaves the focus where it is
    try toggle(&ui, &rt, .left);
    try toggle(&ui, &rt, .right);
    try testing.expectEqual(@as(?Dock, .right), ui.dockFocused());
    try toggle(&ui, &rt, .left);
    try testing.expectEqual(@as(?Dock, .right), ui.dockFocused());
}

test "the bindings and the leader's w d / w o chords reach the same commands" {
    var rt = try runtime();
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    try ready(&ui, &rt);
    try ui.runBinding(gpa, &rt, .{ .shell = .dock_right });
    try testing.expect(ui.dockOpen(.right));
    try ui.runBinding(gpa, &rt, .{ .shell = .dock_send_bottom });
    try testing.expect(ui.dockOpen(.bottom) and !ui.dockOpen(.right));
    var c: keymap.Chord = .{};
    inline for (.{
        .{ "wdl", keymap.Shell.dock_left },
        .{ "wdr", keymap.Shell.dock_right },
        .{ "wdb", keymap.Shell.dock_bottom },
        .{ "wol", keymap.Shell.dock_send_left },
        .{ "wor", keymap.Shell.dock_send_right },
        .{ "wob", keymap.Shell.dock_send_bottom },
    }) |case| {
        c.begin();
        var last: keymap.Chord.Result = .pending;
        for (case[0]) |letter| last = c.press(letter);
        try testing.expectEqual(case[1], last.run.shell);
        try testing.expect(keymap.shellLabel(case[1]).len > 0);
        try testing.expect(keymap.shellDescription(case[1]).len > 0);
    }
}

test "focus goes from a pane with no neighbour that way into an open dock, and back" {
    var rt = try runtime();
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    try ready(&ui, &rt);
    const view = rt.focusedView();
    try focus(&ui, &rt, .left); // a closed dock is nowhere to go
    try testing.expectEqual(@as(?Dock, null), ui.dockFocused());
    try toggle(&ui, &rt, .left);
    try focus(&ui, &rt, .right); // from the dock, the panes lie to its right
    try testing.expectEqual(@as(?Dock, null), ui.dockFocused());
    try testing.expectEqual(view, rt.focusedView());
    try focus(&ui, &rt, .left); // the pane's left edge: the dock
    try testing.expectEqual(@as(?Dock, .left), ui.dockFocused());
    try focus(&ui, &rt, .up); // nothing above or below the left dock, nothing to the left of it
    try focus(&ui, &rt, .down);
    try focus(&ui, &rt, .left);
    try testing.expectEqual(@as(?Dock, .left), ui.dockFocused());
}

test "with a neighbouring pane the focus goes to it first, and only at the edge into the dock" {
    var rt = try runtime();
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    try ready(&ui, &rt);
    const first = rt.focusedView();
    try ui.paneAction(gpa, &rt, .{ .split = .right });
    const second = rt.focusedView();
    try toggle(&ui, &rt, .left);
    try focus(&ui, &rt, .right);
    try testing.expectEqual(second, rt.focusedView()); // the dock gave the focus back to the pane that had it
    try focus(&ui, &rt, .left);
    try testing.expectEqual(first, rt.focusedView());
    try testing.expectEqual(@as(?Dock, null), ui.dockFocused());
    try focus(&ui, &rt, .left);
    try testing.expectEqual(@as(?Dock, .left), ui.dockFocused());
}

test "the bottom dock: down from the panes, up from it, sideways to a side dock" {
    var rt = try runtime();
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    try ready(&ui, &rt);
    try toggle(&ui, &rt, .left);
    try toggle(&ui, &rt, .right);
    try toggle(&ui, &rt, .bottom);
    try testing.expectEqual(@as(?Dock, .bottom), ui.dockFocused());
    try focus(&ui, &rt, .up);
    try testing.expectEqual(@as(?Dock, null), ui.dockFocused());
    try focus(&ui, &rt, .down);
    try testing.expectEqual(@as(?Dock, .bottom), ui.dockFocused());
    try focus(&ui, &rt, .left); // the bottom dock lies between the side docks
    try testing.expectEqual(@as(?Dock, .left), ui.dockFocused());
    try focus(&ui, &rt, .down); // the left dock spans the height: nothing below it
    try testing.expectEqual(@as(?Dock, .left), ui.dockFocused());
    try focus(&ui, &rt, .right); // to the panes, not to the bottom dock
    try testing.expectEqual(@as(?Dock, null), ui.dockFocused());
}

test "sending a dock: it goes to the other edge, open, and the focus follows; the size stays with its edge" {
    var rt = try runtime();
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    try ready(&ui, &rt);
    try ui.paneAction(gpa, &rt, .{ .dock_send = .right });
    try testing.expect(ui.message.items.len > 0); // no dock has the focus: it says so
    try testing.expect(!ui.dockOpen(.right));
    ui.docks.size[Dock.left.index()] = 20;
    ui.docks.size[Dock.right.index()] = 30;
    try toggle(&ui, &rt, .left);
    try ui.paneAction(gpa, &rt, .{ .dock_send = .right });
    try testing.expect(ui.dockOpen(.right) and !ui.dockOpen(.left));
    try testing.expectEqual(@as(?Dock, .right), ui.dockFocused());
    try testing.expectEqual(@as(u32, 30), dockRect(&ui, .right).?.w);
    try ui.paneAction(gpa, &rt, .{ .dock_send = .right }); // to where it already is: nothing
    try testing.expect(ui.dockOpen(.right));
}

test "the resize mode moves the focused dock's inner edge" {
    var rt = try runtime();
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    try ready(&ui, &rt);
    try toggle(&ui, &rt, .left);
    const before = dockRect(&ui, .left).?.w;
    try ui.runBinding(gpa, &rt, .{ .shell = .pane_resize });
    try testing.expect(try ui.paneKey(gpa, &rt, .{ .arrow = .{ .dir = .right, .shift = false } }));
    try testing.expect(dockRect(&ui, .left).?.w > before); // the edge toward the panes moves toward them
    try testing.expect(try ui.paneKey(gpa, &rt, .{ .arrow = .{ .dir = .left, .shift = false } }));
    try testing.expect(try ui.paneKey(gpa, &rt, .{ .arrow = .{ .dir = .left, .shift = false } }));
    try testing.expect(dockRect(&ui, .left).?.w < before);
    for (0..100) |_| _ = try ui.paneKey(gpa, &rt, .{ .arrow = .{ .dir = .left, .shift = false } });
    try testing.expectEqual(panes.dock_min, dockRect(&ui, .left).?.w);
}

test "a hidden dock keeps its size for when it is shown again" {
    var rt = try runtime();
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    try ready(&ui, &rt);
    ui.docks.size[Dock.bottom.index()] = 14;
    try toggle(&ui, &rt, .bottom);
    try toggle(&ui, &rt, .bottom);
    try toggle(&ui, &rt, .bottom);
    try testing.expectEqual(@as(u32, 14), dockRect(&ui, .bottom).?.h);
}

test "a host with its own layout and no docks says so and changes nothing" {
    var rt = try runtime();
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    try ready(&ui, &rt);
    const real = ui.paneBackend();
    ui.pane_backend = .{ .ctx = real.ctx, .vt = real.vt }; // the same panes, without the docks vtable
    try toggle(&ui, &rt, .left);
    try testing.expect(!ui.dockOpen(.left));
    try testing.expectEqual(@as(?Dock, null), ui.dockFocused());
    try testing.expect(ui.message.items.len > 0);
}

fn dockHeader(arena: *std.heap.ArenaAllocator, ui: *const Ui, rt: *const editor.Runtime) ![]const u8 {
    const ov = (try ui.overlay(arena.allocator(), rt)) orelse return "";
    return ov.header;
}

test "Alt+W d: the docks mode shows a list, its letters show and hide the docks, and Esc leaves" {
    var rt = try runtime();
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    try ready(&ui, &rt);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    try ui.paneModeBegin(gpa);
    try testing.expect(try ui.paneKey(gpa, &rt, .{ .letter = 'd' }));
    try testing.expect(ui.dock_mode and !ui.pane_mode and ui.paneModal());
    try testing.expectEqualStrings(" Alt+W \u{203a} Docks", try dockHeader(&arena, &ui, &rt));
    try testing.expectEqualStrings("", ui.message.items); // the keys are the list's, not the status bar's

    try testing.expect(try ui.paneKey(gpa, &rt, .{ .letter = '1' }));
    try testing.expect(dockRect(&ui, .left) != null);
    try testing.expect(ui.dock_mode); // the mode stays: it is sticky like the resize mode
    try testing.expect(try ui.paneKey(gpa, &rt, .{ .letter = '3' }));
    try testing.expect(dockRect(&ui, .bottom) != null);
    try testing.expect(try ui.paneKey(gpa, &rt, .{ .letter = '1' })); // again: hidden
    try testing.expect(dockRect(&ui, .left) == null);
    try testing.expect(try ui.paneKey(gpa, &rt, .{ .letter = 'x' })); // anything else is swallowed
    try testing.expect(ui.dock_mode);

    try testing.expect(try ui.paneKey(gpa, &rt, .escape));
    try testing.expect(!ui.dock_mode and !ui.paneModal());
    try testing.expectEqualStrings("", try dockHeader(&arena, &ui, &rt));
    try testing.expect(!try ui.paneKey(gpa, &rt, .{ .letter = '2' })); // back to the host's keys
    try testing.expect(dockRect(&ui, .right) == null);
}

test "Alt+W d o: send waits for a side, Esc backs out of it first, and a side moves the focused dock" {
    var rt = try runtime();
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    try ready(&ui, &rt);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    try toggle(&ui, &rt, .left); // the left dock is open and has the focus
    try ui.paneModeBegin(gpa);
    _ = try ui.paneKey(gpa, &rt, .{ .letter = 'd' });
    _ = try ui.paneKey(gpa, &rt, .{ .letter = 'o' });
    try testing.expect(ui.dock_send);
    try testing.expectEqualStrings(" Alt+W \u{203a} Docks \u{203a} Send", try dockHeader(&arena, &ui, &rt));
    _ = try ui.paneKey(gpa, &rt, .escape); // backs out of the send only
    try testing.expect(ui.dock_mode and !ui.dock_send);

    _ = try ui.paneKey(gpa, &rt, .{ .letter = 'o' });
    _ = try ui.paneKey(gpa, &rt, .{ .letter = '2' }); // the left dock's tabs go to the right dock
    try testing.expect(!ui.dock_send and ui.dock_mode);
    try testing.expect(dockRect(&ui, .left) == null);
    try testing.expect(dockRect(&ui, .right) != null);
    try testing.expect(ui.dock_tabs.shown(.right) == .files);
}

test "Alt+W d l: the list of panels, a letter shows that panel and ends the mode, Esc goes back to the docks mode" {
    var rt = try runtime();
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    try ready(&ui, &rt);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    try ui.paneModeBegin(gpa);
    _ = try ui.paneKey(gpa, &rt, .{ .letter = 'd' });
    _ = try ui.paneKey(gpa, &rt, .{ .letter = 'l' });
    try testing.expect(ui.dock_list);
    const ov = (try ui.overlay(arena.allocator(), &rt)).?;
    try testing.expect(std.mem.indexOf(u8, ov.header, "Panels") != null);
    try testing.expectEqual(@as(usize, 4), ov.rows.len); // Files, Agent, Diff, Debug
    try testing.expect(std.mem.indexOf(u8, ov.rows[0].text, "Files") != null);
    try testing.expect(std.mem.indexOf(u8, ov.rows[0].detail, "left dock") != null);
    try testing.expect(std.mem.indexOf(u8, ov.rows[2].detail, "right dock") != null);

    _ = try ui.paneKey(gpa, &rt, .{ .letter = 'z' }); // not a panel: the list stays
    try testing.expect(ui.dock_list and ui.dock_mode);
    _ = try ui.paneKey(gpa, &rt, .escape); // back to the docks mode, which is still on
    try testing.expect(!ui.dock_list and ui.dock_mode);

    _ = try ui.paneKey(gpa, &rt, .{ .letter = 'l' });
    _ = try ui.paneKey(gpa, &rt, .{ .letter = 'd' }); // the diff: its dock opens, the mode is over
    try testing.expect(!ui.dock_mode and !ui.dock_list and !ui.paneModal());
    try testing.expect(dockRect(&ui, .right) != null);
    try testing.expect(ui.dock_tabs.shown(.right) == .diff);
    try testing.expect(ui.dockFocused() == .right);
}
