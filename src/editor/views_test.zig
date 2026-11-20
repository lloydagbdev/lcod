//! Views of one document inside a `Buffer`: the specification for `addView`, `activateView`, `dropView` and the parked views that edits, undo and redo move.
//! See `docs/design-views.md`. They run on both storages.
const std = @import("std");
const core = @import("root.zig");

const testing = std.testing;

const a_view: core.ViewId = @fromBackingInt(@intCast(1));
const b_view: core.ViewId = @fromBackingInt(@intCast(2));

fn made(comptime B: type, text: []const u8) !B {
    var ed = try B.init(testing.allocator);
    errdefer ed.deinit();
    try ed.load(text);
    return ed;
}

fn caret(ed: anytype) usize {
    return ed.sels.items[ed.primary].head;
}

fn parkedHead(ed: anytype, id: core.ViewId) usize {
    const sels = ed.parkedCarets(id).?;
    return sels[0].head;
}

fn goto(ed: anytype, at: usize) !void {
    try ed.run(.{ .move = .{ .to = at } });
}

fn copySuite(comptime B: type) !void {
    {
        // a new view is a parked copy of the focused one: carets, scroll and search
        var ed = try made(B, "one\ntwo\nthree\nfour\nfive\nsix\n");
        defer ed.deinit();
        ed.setViewSize(2);
        try goto(&ed, 10);
        try ed.run(.{ .search = .{ .query = "o" } });
        try testing.expectEqual(core.first_view, ed.activeView());
        try testing.expectEqual(@as(usize, 1), ed.viewCount());
        try ed.addView(a_view);
        try testing.expectEqual(@as(usize, 2), ed.viewCount());
        try testing.expect(ed.hasView(a_view));
        try testing.expect(!ed.hasView(b_view));
        try testing.expectEqual(core.first_view, ed.activeView()); // adding does not move the focus
        try testing.expectEqual(@as(usize, 16), parkedHead(&ed, a_view)); // the search selected its first match after 10: 15..16
        try testing.expectEqual(ed.viewport().top, ed.parkedViewport(a_view).?.top);
        try testing.expect(ed.parkedCarets(core.first_view) == null); // the focused view is not parked
        try testing.expect(ed.parkedCarets(b_view) == null);
    }
    {
        // two carets are two carets in the copy, and the copy is its own: moving the focused view does not move it
        var ed = try made(B, "abc\ndef");
        defer ed.deinit();
        try goto(&ed, 1);
        try ed.run(.add_cursor_below);
        try testing.expectEqual(@as(usize, 2), ed.sels.items.len);
        try ed.addView(a_view);
        try goto(&ed, 6);
        try testing.expectEqual(@as(usize, 1), ed.sels.items.len);
        try testing.expectEqual(@as(usize, 2), ed.parkedCarets(a_view).?.len);
        try testing.expectEqual(@as(usize, 1), parkedHead(&ed, a_view));
    }
}

fn activateSuite(comptime B: type) !void {
    {
        // activating trades the states: what was focused is parked as it was, what was parked is live
        var ed = try made(B, "0123456789");
        defer ed.deinit();
        try goto(&ed, 2);
        try ed.addView(a_view);
        try ed.activateView(a_view);
        try testing.expectEqual(a_view, ed.activeView());
        try testing.expectEqual(@as(usize, 2), caret(&ed));
        try goto(&ed, 7);
        try testing.expectEqual(@as(usize, 2), parkedHead(&ed, core.first_view)); // the first view stayed where it was
        try ed.activateView(core.first_view);
        try testing.expectEqual(@as(usize, 2), caret(&ed));
        try testing.expectEqual(@as(usize, 7), parkedHead(&ed, a_view));
        try testing.expectEqual(@as(usize, 2), ed.viewCount());
    }
    {
        // the focused view, and an unknown one, are left alone
        var ed = try made(B, "abc");
        defer ed.deinit();
        try goto(&ed, 1);
        try ed.activateView(core.first_view);
        try ed.activateView(b_view);
        try testing.expectEqual(core.first_view, ed.activeView());
        try testing.expectEqual(@as(usize, 1), caret(&ed));
    }
    {
        // the selection mode and the primary caret are the view's: they do not follow the focus
        var ed = try made(B, "ab\ncd\nef");
        defer ed.deinit();
        try goto(&ed, 0);
        try ed.addView(a_view);
        try ed.run(.toggle_selecting);
        try ed.run(.{ .move = .right });
        try testing.expect(ed.selecting);
        try ed.activateView(a_view);
        try testing.expect(!ed.selecting);
        try testing.expectEqual(@as(usize, 0), caret(&ed));
        try ed.activateView(core.first_view);
        try testing.expect(ed.selecting);
        try testing.expectEqual(@as(usize, 1), caret(&ed));
    }
    {
        // the search is the view's: the other view has none, and gets its own matches back when it has the focus
        var ed = try made(B, "xx yy xx yy xx");
        defer ed.deinit();
        try ed.addView(a_view);
        try ed.run(.{ .search = .{ .query = "xx" } });
        try testing.expectEqual(@as(usize, 3), ed.searchStatus().count);
        try ed.activateView(a_view);
        try testing.expect(!ed.searchStatus().active); // the second view never searched
        try ed.run(.{ .search = .{ .query = "yy" } });
        try testing.expectEqual(@as(usize, 2), ed.searchStatus().count);
        try ed.activateView(core.first_view);
        try testing.expect(ed.searchStatus().active);
        try testing.expectEqual(@as(usize, 3), ed.searchStatus().count); // "xx" again, found again
        try ed.run(.{ .insert = "xx xx" }); // over the selected match: the matches follow the text
        try testing.expectEqual(@as(usize, 4), ed.searchStatus().count);
    }
}

fn dropSuite(comptime B: type) !void {
    var ed = try made(B, "abc");
    defer ed.deinit();
    try ed.addView(a_view);
    try ed.addView(b_view);
    try testing.expectEqual(@as(usize, 3), ed.viewCount());
    try testing.expect(!ed.dropView(core.first_view)); // the focused view cannot be dropped
    try testing.expect(!ed.dropView(@fromBackingInt(@intCast(99)))); // nor one that is not there
    try testing.expectEqual(@as(usize, 3), ed.viewCount());
    try testing.expect(ed.dropView(a_view));
    try testing.expect(!ed.hasView(a_view));
    try testing.expect(ed.hasView(b_view));
    try testing.expectEqual(@as(usize, 2), ed.viewCount());
    try ed.activateView(b_view);
    try testing.expect(ed.dropView(core.first_view)); // not the focused one any more
    try testing.expectEqual(@as(usize, 1), ed.viewCount());
}

fn editSuite(comptime B: type) !void {
    {
        // typing in the focused view moves the parked carets that are after it, and leaves the ones before it
        var ed = try made(B, "0123456789");
        defer ed.deinit();
        try goto(&ed, 3);
        try ed.addView(a_view);
        try ed.addView(b_view);
        try goto(&ed, 6);
        try ed.activateView(b_view); // a and the first view are parked, at 3 and 6
        try goto(&ed, 0);
        try ed.run(.{ .insert = "XY" });
        try testing.expectEqual(@as(usize, 2), caret(&ed));
        try testing.expectEqual(@as(usize, 5), parkedHead(&ed, a_view));
        try testing.expectEqual(@as(usize, 8), parkedHead(&ed, core.first_view));
        // deleting before them moves them back
        try goto(&ed, 2);
        try ed.run(.delete_back);
        try testing.expectEqual(@as(usize, 4), parkedHead(&ed, a_view));
        try testing.expectEqual(@as(usize, 7), parkedHead(&ed, core.first_view));
    }
    {
        // text inserted exactly at a parked caret goes before it (the caret moves after the text), and undo puts it back
        var ed = try made(B, "abcdef");
        defer ed.deinit();
        try goto(&ed, 3);
        try ed.addView(a_view);
        try ed.run(.{ .insert = "-" }); // at 3, where the parked caret is
        try testing.expectEqual(@as(usize, 4), caret(&ed));
        try testing.expectEqual(@as(usize, 4), parkedHead(&ed, a_view)); // as a decoration at the point does: `mapStart` moves it after the text
        try ed.run(.undo);
        try testing.expectEqual(@as(usize, 3), parkedHead(&ed, a_view));
    }
    {
        // a caret inside a range that another view replaced goes to the start of it
        var ed = try made(B, "0123456789");
        defer ed.deinit();
        try goto(&ed, 5);
        try ed.addView(a_view);
        try goto(&ed, 2);
        try ed.run(.{ .extend = .{ .to = 8 } });
        try ed.run(.{ .insert = "Z" });
        try core.expectText(ed.text(), "01Z89");
        try testing.expectEqual(@as(usize, 2), parkedHead(&ed, a_view));
    }
    {
        // every parked caret of a view with several carets moves, and the parked view's selection (anchor and head) too
        var ed = try made(B, "aa\nbb\ncc\n");
        defer ed.deinit();
        try goto(&ed, 3);
        try ed.run(.{ .extend = .{ .to = 5 } }); // "bb"
        try ed.addView(a_view);
        try goto(&ed, 0);
        try ed.run(.{ .insert = ">>" });
        const sels = ed.parkedCarets(a_view).?;
        try testing.expectEqual(@as(usize, 1), sels.len);
        try testing.expectEqual(@as(usize, 5), sels[0].anchor);
        try testing.expectEqual(@as(usize, 7), sels[0].head);
    }
    {
        // a parked view's scroll stays inside the text when the text gets short
        var ed = try made(B, "1\n2\n3\n4\n5\n6\n7\n8\n9\n");
        defer ed.deinit();
        ed.setViewSize(3);
        try ed.run(.{ .scroll_lines = 6 });
        try ed.addView(a_view);
        try testing.expect(ed.parkedViewport(a_view).?.top >= 6);
        try goto(&ed, 0);
        try ed.run(.{ .extend = .{ .to = 14 } });
        try ed.run(.delete_selection);
        try testing.expect(ed.parkedViewport(a_view).?.top < ed.text().lineCount());
        try testing.expectEqual(@as(usize, 0), parkedHead(&ed, a_view) -| ed.text().len()); // inside the text
    }
}

fn undoSuite(comptime B: type) !void {
    {
        // undo and redo move the parked carets like any other edit
        var ed = try made(B, "0123456789");
        defer ed.deinit();
        try goto(&ed, 6);
        try ed.addView(a_view);
        try goto(&ed, 0);
        try ed.run(.{ .insert = "abc" });
        try testing.expectEqual(@as(usize, 9), parkedHead(&ed, a_view));
        try ed.run(.undo);
        try core.expectText(ed.text(), "0123456789");
        try testing.expectEqual(@as(usize, 6), parkedHead(&ed, a_view));
        try testing.expectEqual(@as(usize, 0), caret(&ed));
        try ed.run(.redo);
        try testing.expectEqual(@as(usize, 9), parkedHead(&ed, a_view));
        try testing.expectEqual(@as(usize, 3), caret(&ed));
    }
    {
        // the view that made an edit gets its carets back from undo even when another view has the focus then
        var ed = try made(B, "0123456789");
        defer ed.deinit();
        try goto(&ed, 4);
        try ed.run(.{ .insert = "Q" }); // made by the first view, caret at 5
        try ed.addView(a_view);
        try ed.activateView(a_view);
        try goto(&ed, 9);
        try ed.run(.undo); // text back; the first view (parked) is where it was before the edit; the focused one keeps its place
        try core.expectText(ed.text(), "0123456789");
        try testing.expectEqual(@as(usize, 4), parkedHead(&ed, core.first_view));
        try testing.expectEqual(@as(usize, 8), caret(&ed)); // 9 moved back by the one byte that went
        try ed.run(.redo);
        try core.expectText(ed.text(), "0123Q456789");
        try testing.expectEqual(@as(usize, 5), parkedHead(&ed, core.first_view));
        try testing.expectEqual(@as(usize, 9), caret(&ed));
    }
    {
        // and when the view that made the edit has the focus, as before
        var ed = try made(B, "abc");
        defer ed.deinit();
        try goto(&ed, 1);
        try ed.run(.{ .insert = "X" });
        try ed.addView(a_view);
        try ed.run(.undo);
        try testing.expectEqual(@as(usize, 1), caret(&ed));
    }
}

fn parkedSuite(comptime B: type) !void {
    // a macro belongs to the document: a recording made in one view replays in another
    var ed = try made(B, "ab ab");
    defer ed.deinit();
    try ed.addView(a_view);
    try ed.run(.record_start);
    try ed.run(.{ .insert = "-" });
    try ed.run(.record_stop);
    try ed.activateView(a_view);
    try goto(&ed, 4); // the second word, after the "-" the first view typed
    try ed.run(.replay);
    try core.expectText(ed.text(), "-ab -ab");
}

test "views: a new view is a copy, on the flat storage" {
    try copySuite(core.BufferOf(core.Text));
}

test "views: a new view is a copy, on the gap buffer" {
    try copySuite(core.BufferOf(core.GapText));
}

test "views: giving the focus trades the states, on the flat storage" {
    try activateSuite(core.BufferOf(core.Text));
}

test "views: giving the focus trades the states, on the gap buffer" {
    try activateSuite(core.BufferOf(core.GapText));
}

test "views: dropping a view, on the flat storage" {
    try dropSuite(core.BufferOf(core.Text));
}

test "views: dropping a view, on the gap buffer" {
    try dropSuite(core.BufferOf(core.GapText));
}

test "views: an edit moves the other views' carets, on the flat storage" {
    try editSuite(core.BufferOf(core.Text));
}

test "views: an edit moves the other views' carets, on the gap buffer" {
    try editSuite(core.BufferOf(core.GapText));
}

test "views: undo and redo, on the flat storage" {
    try undoSuite(core.BufferOf(core.Text));
}

test "views: undo and redo, on the gap buffer" {
    try undoSuite(core.BufferOf(core.GapText));
}

test "views: the macro is the document's, on the flat storage" {
    try parkedSuite(core.BufferOf(core.Text));
}

test "views: the macro is the document's, on the gap buffer" {
    try parkedSuite(core.BufferOf(core.GapText));
}

fn renameSuite(comptime B: type) !void {
    var ed = try made(B, "0123456789");
    defer ed.deinit();
    try goto(&ed, 3);
    try ed.addView(a_view);
    try goto(&ed, 7);
    // a parked view: same state, other id
    try testing.expect(ed.renameView(a_view, b_view));
    try testing.expect(!ed.hasView(a_view));
    try testing.expect(ed.hasView(b_view));
    try testing.expectEqual(@as(usize, 3), parkedHead(&ed, b_view));
    // the focused view: the state stays in the fields, the id changes
    try testing.expect(ed.renameView(core.first_view, a_view));
    try testing.expectEqual(a_view, ed.activeView());
    try testing.expectEqual(@as(usize, 7), caret(&ed));
    try testing.expect(ed.parkedCarets(a_view) == null);
    // an unknown id, and an id in use: nothing changes
    try testing.expect(!ed.renameView(@fromBackingInt(@intCast(99)), @fromBackingInt(@intCast(100))));
    try testing.expect(!ed.renameView(a_view, b_view));
    try testing.expectEqual(a_view, ed.activeView());
    try testing.expectEqual(@as(usize, 2), ed.viewCount());
    // an edit still moves the renamed parked view
    try goto(&ed, 0);
    try ed.run(.{ .insert = "ab" });
    try testing.expectEqual(@as(usize, 5), parkedHead(&ed, b_view));
}

test "views: renaming a view, on the flat storage" {
    try renameSuite(core.BufferOf(core.Text));
}

test "views: renaming a view, on the gap buffer" {
    try renameSuite(core.BufferOf(core.GapText));
}

fn lookSuite(comptime B: type) !void {
    const offers = [_]core.CompletionOffer{.{ .label = "print", .filter_text = "print", .new_text = "print" }};
    var ed = try made(B, "let x = pri");
    defer ed.deinit();
    try goto(&ed, 11);
    try ed.addView(a_view);
    try ed.offerCompletion(8, false, &offers);
    try testing.expect(ed.completionOpen());
    // looking at another view (drawing its pane) leaves the focused view's list, and the focus where it was
    const version = ed.version();
    try ed.activateViewQuiet(a_view);
    try testing.expectEqual(a_view, ed.activeView());
    try ed.activateViewQuiet(core.first_view);
    try testing.expectEqual(core.first_view, ed.activeView());
    try testing.expect(ed.completionOpen());
    try testing.expectEqual(version, ed.version());
    // really giving the focus away closes it: the list was about the caret of the view that had it
    try ed.activateView(a_view);
    try testing.expect(!ed.completionOpen());
}

test "views: looking at another view keeps the completion list, on the flat storage" {
    try lookSuite(core.BufferOf(core.Text));
}

test "views: looking at another view keeps the completion list, on the gap buffer" {
    try lookSuite(core.BufferOf(core.GapText));
}
