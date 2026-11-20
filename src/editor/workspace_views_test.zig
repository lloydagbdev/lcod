//! The workspace's views: the specification for `Workspace.views`, `focusedView`, `viewBuffer` and the `view` commands, and for how `buffer` commands act on the
//! focused view (`docs/design-views.md`, "Step 2"). A pane keeps its `ViewId` when it shows another file; every document keeps a (hidden) view.
const std = @import("std");
const core = @import("root.zig");

const testing = std.testing;
const Workspace = core.Workspace;

fn made() !Workspace {
    return Workspace.init(testing.allocator, "a", "one two three four five");
}

fn goto(ws: *Workspace, at: usize) !void {
    try ws.run(.{ .move = .{ .to = at } });
}

fn caret(ws: *Workspace) usize {
    const ed = ws.current();
    return ed.sels.items[ed.primary].head;
}

fn shown(ws: *const Workspace) ![]core.ViewInfo {
    return ws.views(testing.allocator);
}

fn expectDoc(ws: *Workspace, want: []const u8) !void {
    try core.expectText(ws.current().text(), want);
}

test "a workspace starts with one shown view, the focused one, on its buffer" {
    var ws = try made();
    defer ws.deinit();
    try testing.expectEqual(@as(usize, 1), ws.viewCount());
    const list = try shown(&ws);
    defer testing.allocator.free(list);
    try testing.expectEqual(@as(usize, 1), list.len);
    try testing.expect(list[0].focused);
    try testing.expectEqual(ws.focusedView(), list[0].id);
    try testing.expectEqual(ws.currentId(), list[0].buffer);
    try testing.expectEqual(ws.currentId(), ws.viewBuffer(ws.focusedView()).?);
    try testing.expect(ws.viewBuffer(@fromBackingInt(@intCast(99))) == null);
    // with one view there is nothing to close or to step through; the others are always possible
    try testing.expect(!ws.available(.{ .view = .close }));
    try testing.expect(!ws.available(.{ .view = .next }));
    try testing.expect(!ws.available(.{ .view = .previous }));
    try testing.expect(ws.available(.{ .view = .split }));
    try testing.expect(!ws.available(.{ .view = .{ .focus = ws.focusedView() } })); // already there
}

test "split: a copy of the focused view that takes the focus, on the same buffer" {
    var ws = try made();
    defer ws.deinit();
    const first = ws.focusedView();
    try goto(&ws, 4);
    try ws.run(.{ .view = .split });
    try testing.expectEqual(@as(usize, 2), ws.viewCount());
    const second = ws.focusedView();
    try testing.expect(second != first);
    try testing.expectEqual(@as(usize, 4), caret(&ws)); // a copy
    try testing.expectEqual(ws.viewBuffer(first).?, ws.viewBuffer(second).?);
    try testing.expectEqual(@as(usize, 1), ws.count()); // still one document
    const list = try shown(&ws);
    defer testing.allocator.free(list);
    try testing.expectEqual(first, list[0].id); // in the order they were made
    try testing.expectEqual(second, list[1].id);
    try testing.expect(!list[0].focused and list[1].focused);
    // the views are independent: moving one does not move the other
    try goto(&ws, 10);
    try ws.run(.{ .view = .{ .focus = first } });
    try testing.expectEqual(first, ws.focusedView());
    try testing.expectEqual(@as(usize, 4), caret(&ws));
    try ws.run(.{ .view = .{ .focus = second } });
    try testing.expectEqual(@as(usize, 10), caret(&ws));
}

test "an edit through one view moves the carets of the others, and undo comes back to the view that typed" {
    var ws = try made();
    defer ws.deinit();
    const first = ws.focusedView();
    try goto(&ws, 8);
    try ws.run(.{ .view = .split });
    const second = ws.focusedView();
    try goto(&ws, 0);
    try ws.run(.{ .insert = ">>" });
    try ws.run(.{ .view = .{ .focus = first } });
    try testing.expectEqual(@as(usize, 10), caret(&ws)); // moved by the two bytes typed before it
    try ws.run(.{ .view = .{ .focus = second } });
    try ws.run(.{ .view = .{ .focus = first } });
    try ws.run(.undo); // made by the second view
    try expectDoc(&ws, "one two three four five");
    try testing.expectEqual(@as(usize, 8), caret(&ws));
    try ws.run(.{ .view = .{ .focus = second } });
    try testing.expectEqual(@as(usize, 0), caret(&ws)); // where the second view was before it typed
}

test "next and previous go round the shown views in the order they were made" {
    var ws = try made();
    defer ws.deinit();
    const v0 = ws.focusedView();
    try ws.run(.{ .view = .split });
    const v1 = ws.focusedView();
    try ws.run(.{ .view = .split });
    const v2 = ws.focusedView();
    try testing.expect(v0 != v1 and v1 != v2 and v0 != v2);
    try ws.run(.{ .view = .next });
    try testing.expectEqual(v0, ws.focusedView()); // round
    try ws.run(.{ .view = .next });
    try testing.expectEqual(v1, ws.focusedView());
    try ws.run(.{ .view = .previous });
    try testing.expectEqual(v0, ws.focusedView());
    try ws.run(.{ .view = .previous });
    try testing.expectEqual(v2, ws.focusedView()); // round
}

test "close: the document stays, the focus goes to the view that had it before" {
    var ws = try made();
    defer ws.deinit();
    const v0 = ws.focusedView();
    try ws.run(.{ .view = .split });
    const v1 = ws.focusedView();
    try ws.run(.{ .view = .split });
    const v2 = ws.focusedView();
    try ws.run(.{ .view = .{ .focus = v0 } });
    try ws.run(.{ .view = .{ .focus = v2 } }); // the order of the focus: v1, v2, v0, v2
    try testing.expect(ws.available(.{ .view = .close }));
    try ws.run(.{ .view = .close });
    try testing.expectEqual(@as(usize, 2), ws.viewCount());
    try testing.expectEqual(v0, ws.focusedView()); // the one that had it before
    try testing.expect(ws.viewBuffer(v2) == null);
    try testing.expectEqual(@as(usize, 1), ws.count());
    try ws.run(.{ .view = .close });
    try testing.expectEqual(v1, ws.focusedView());
    try testing.expectEqual(@as(usize, 1), ws.viewCount());
    try testing.expect(!ws.available(.{ .view = .close })); // the last shown view stays
    try ws.run(.{ .view = .close });
    try testing.expectEqual(@as(usize, 1), ws.viewCount());
}

test "focus: only a shown view, and the document of that view becomes the current one" {
    var ws = try made();
    defer ws.deinit();
    const v0 = ws.focusedView();
    try ws.run(.{ .view = .split });
    const v1 = ws.focusedView();
    _ = try ws.open("b", "bbbb"); // the focused view (v1) now shows b
    try testing.expectEqualStrings("b", ws.currentName());
    try ws.run(.{ .view = .{ .focus = v0 } });
    try testing.expectEqualStrings("a", ws.currentName());
    try testing.expectEqual(ws.viewBuffer(v0).?, ws.currentId());
    try ws.run(.{ .view = .{ .focus = v1 } });
    try testing.expectEqualStrings("b", ws.currentName());
    // not a view: nothing happens
    try testing.expect(!ws.available(.{ .view = .{ .focus = @fromBackingInt(@intCast(999)) } }));
    try ws.run(.{ .view = .{ .focus = @fromBackingInt(@intCast(999)) } });
    try testing.expectEqual(v1, ws.focusedView());
}

test "a pane keeps its view id when it shows another file, and the file it left keeps its place" {
    var ws = try made();
    defer ws.deinit();
    const a_id = ws.currentId();
    const v0 = ws.focusedView();
    try goto(&ws, 6);
    const b_id = try ws.open("b", "bbbbbbbb"); // the only view retargets: a is left with a hidden view
    try testing.expectEqual(v0, ws.focusedView()); // the same pane's id
    try testing.expectEqual(b_id, ws.viewBuffer(v0).?);
    try testing.expectEqual(@as(usize, 1), ws.viewCount()); // hidden views are not shown
    try goto(&ws, 3);
    try ws.run(.{ .buffer = .{ .switch_to = a_id } });
    try testing.expectEqual(v0, ws.focusedView());
    try testing.expectEqual(a_id, ws.viewBuffer(v0).?);
    try testing.expectEqual(@as(usize, 6), caret(&ws)); // a's caret is where it was left
    try ws.run(.{ .buffer = .next });
    try testing.expectEqual(@as(usize, 3), caret(&ws)); // and b's too
    try testing.expectEqual(@as(usize, 1), ws.viewCount());
}

test "switching a pane to a file another pane shows gives it its own copy of that view" {
    var ws = try made();
    defer ws.deinit();
    const a_id = ws.currentId();
    const v0 = ws.focusedView();
    try goto(&ws, 5);
    try ws.run(.{ .view = .split });
    const v1 = ws.focusedView();
    const b_id = try ws.open("b", "bbbb"); // v1 shows b; v0 shows a
    try ws.run(.{ .buffer = .{ .switch_to = a_id } }); // v1 shows a as well: a copy of what v0 has
    try testing.expectEqual(a_id, ws.viewBuffer(v0).?);
    try testing.expectEqual(a_id, ws.viewBuffer(v1).?);
    try testing.expectEqual(@as(usize, 5), caret(&ws));
    try goto(&ws, 9);
    try ws.run(.{ .view = .{ .focus = v0 } });
    try testing.expectEqual(@as(usize, 5), caret(&ws)); // two views of one text, two carets
    try ws.run(.{ .buffer = .{ .switch_to = b_id } });
    try testing.expectEqual(b_id, ws.viewBuffer(v0).?);
    try testing.expectEqual(a_id, ws.viewBuffer(v1).?); // the other pane is not touched
    try testing.expectEqual(@as(usize, 2), ws.viewCount());
}

test "buffer.close retargets every view of the closed document to the most recently used one" {
    var ws = try made();
    defer ws.deinit();
    const a_id = ws.currentId();
    const v0 = ws.focusedView();
    try ws.run(.{ .view = .split });
    const v1 = ws.focusedView();
    const b_id = try ws.open("b", "bbbb"); // v1 shows b
    const c_id = try ws.open("c", "cccc"); // v1 shows c; b is hidden
    try ws.run(.{ .view = .{ .focus = v0 } });
    try ws.run(.{ .buffer = .{ .switch_to = b_id } }); // v0 shows b; the order of use: a, c, b
    try ws.run(.{ .view = .{ .focus = v1 } });
    try ws.run(.{ .buffer = .{ .switch_to = b_id } }); // both panes show b; c is the most recently used of the others, then a
    try ws.run(.{ .buffer = .close });
    try testing.expectEqual(@as(usize, 2), ws.count()); // b is gone
    try testing.expectEqual(@as(usize, 2), ws.viewCount()); // no pane was lost
    try testing.expect(ws.viewBuffer(v0).? != b_id);
    try testing.expect(ws.viewBuffer(v1).? != b_id);
    try testing.expectEqual(c_id, ws.viewBuffer(v1).?);
    try testing.expectEqual(c_id, ws.currentId());
    _ = a_id;
}

test "closing the last buffer leaves its views on the empty one that replaces it" {
    var ws = try made();
    defer ws.deinit();
    try ws.run(.{ .view = .split });
    try ws.run(.{ .buffer = .close });
    try testing.expectEqual(@as(usize, 1), ws.count());
    try testing.expectEqual(@as(usize, 2), ws.viewCount());
    try expectDoc(&ws, "");
    const list = try shown(&ws);
    defer testing.allocator.free(list);
    try testing.expectEqual(list[0].buffer, list[1].buffer);
}

test "view ids are never reused" {
    var ws = try made();
    defer ws.deinit();
    try ws.run(.{ .view = .split });
    const gone = ws.focusedView();
    try ws.run(.{ .view = .close });
    try ws.run(.{ .view = .split });
    try testing.expect(ws.focusedView() != gone);
    try testing.expect(ws.viewBuffer(gone) == null);
}

test "the catalog has the view actions, and a buffer on its own ignores them" {
    inline for (.{ "view.split", "view.close", "view.next", "view.previous" }) |id| {
        try testing.expect(core.actions.byId(id) != null);
    }
    var ed = try core.Buffer.init(testing.allocator);
    defer ed.deinit();
    try ed.load("abc");
    try testing.expect(!ed.available(.{ .view = .split }));
    try ed.run(.{ .view = .split });
    try testing.expectEqual(@as(usize, 1), ed.viewCount());
}
