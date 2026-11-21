//! The runtime's views: what a host with panes calls (`Runtime.views`, `focusedView`, `viewBuffer`, `snapshotOf`, `setViewWidthOf`). These tests are the
//! specification; the design is in `docs/design-views.md`. The files are real ones in a temporary directory.
const std = @import("std");
const core = @import("root.zig");

const testing = std.testing;

const Fx = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    rt: core.Runtime,

    fn init(fx: *Fx) !void {
        fx.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        fx.root = try fx.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(fx.root);
        fx.rt = try core.Runtime.init(testing.allocator, testing.io, fx.root, "scratch", "");
    }

    fn deinit(fx: *Fx) void {
        fx.rt.deinit();
        testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    fn open(fx: *Fx, name: []const u8, data: []const u8) !void {
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = data });
        _ = try fx.rt.open(name);
    }

    /// A file of lines "l0", "l1" ... "l29".
    fn openLines(fx: *Fx, name: []const u8) !void {
        var buf: [256]u8 = undefined;
        var n: usize = 0;
        for (0..30) |i| n += (try std.fmt.bufPrint(buf[n..], "l{d}\n", .{i})).len;
        try fx.open(name, buf[0..n]);
    }

    fn split(fx: *Fx) !core.ViewId {
        try fx.rt.run(.{ .view = .split });
        return fx.rt.focusedView();
    }

    fn focus(fx: *Fx, view: core.ViewId) !void {
        try fx.rt.run(.{ .view = .{ .focus = view } });
    }

    fn line(fx: *Fx, n: usize) !void {
        try fx.rt.run(.{ .move = .{ .to_line_col = .{ .line = n, .col = 0 } } });
    }
};

fn rowText(snap: *const core.Snapshot, i: usize) []const u8 {
    return snap.rows()[i].text;
}

test "the runtime lists the views, the focused one and what each shows" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.openLines("a.txt");
    const first = fx.rt.focusedView();
    const second = try fx.split();
    try testing.expect(first != second);
    const list = try fx.rt.views(testing.allocator);
    defer testing.allocator.free(list);
    try testing.expectEqual(@as(usize, 2), list.len);
    try testing.expectEqual(first, list[0].id);
    try testing.expectEqual(second, list[1].id);
    try testing.expect(list[1].focused and !list[0].focused);
    try testing.expectEqual(fx.rt.viewBuffer(first).?, fx.rt.viewBuffer(second).?);
    try testing.expect(fx.rt.viewBuffer(@fromBackingInt(@intCast(999))) == null);
}

test "each view is drawn with its own scroll and caret, and drawing one moves nothing" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.openLines("a.txt");
    const first = fx.rt.focusedView();
    const second = try fx.split();
    var a = core.Snapshot.init(testing.allocator);
    defer a.deinit();
    var b = core.Snapshot.init(testing.allocator);
    defer b.deinit();
    _ = try fx.rt.snapshotOf(first, &a, 5, 0);
    _ = try fx.rt.snapshotOf(second, &b, 5, 0);
    try fx.line(20); // the focused view (the second) goes down
    _ = try fx.rt.snapshotOf(first, &a, 5, 0);
    _ = try fx.rt.snapshotOf(second, &b, 5, 0);
    try testing.expectEqualStrings("l0", rowText(&a, 0));
    try testing.expectEqual(@as(?usize, 0), a.rows()[0].primary); // the first view's caret is where it was
    var seen_caret = false;
    for (b.rows()) |r| {
        if (r.primary != null) {
            try testing.expectEqualStrings("l20", r.text);
            seen_caret = true;
        }
    }
    try testing.expect(seen_caret);
    try testing.expect(!std.mem.eql(u8, "l0", rowText(&b, 0))); // scrolled
    // the focus did not move, and typing goes where the focused view's caret is
    try testing.expectEqual(second, fx.rt.focusedView());
    try fx.rt.run(.{ .insert = "X" });
    const text = try fx.rt.documentText(testing.allocator);
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "\nXl20\n") != null);
    // `snapshot` is the focused view's
    var c = core.Snapshot.init(testing.allocator);
    defer c.deinit();
    _ = try fx.rt.snapshot(&c, 5, 0);
    _ = try fx.rt.snapshotOf(second, &b, 5, 0);
    try testing.expectEqual(b.rows().len, c.rows().len);
    for (b.rows(), c.rows()) |x, y| try testing.expectEqualStrings(x.text, y.text);
}

test "an edit made through one view moves the other view's caret in its snapshot" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.txt", "hello\nworld\n");
    try fx.rt.run(.{ .move = .{ .to = 3 } });
    const first = fx.rt.focusedView();
    const second = try fx.split();
    try fx.line(0);
    try fx.rt.run(.{ .insert = "ab" });
    var a = core.Snapshot.init(testing.allocator);
    defer a.deinit();
    _ = try fx.rt.snapshotOf(first, &a, 5, 0);
    try testing.expectEqualStrings("abhello", rowText(&a, 0));
    try testing.expectEqual(@as(?usize, 5), a.rows()[0].primary);
    _ = second;
}

test "asking again with nothing changed says false for every view, in any order" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.openLines("a.txt");
    const first = fx.rt.focusedView();
    const second = try fx.split();
    try fx.line(12);
    var a = core.Snapshot.init(testing.allocator);
    defer a.deinit();
    var b = core.Snapshot.init(testing.allocator);
    defer b.deinit();
    try testing.expect(try fx.rt.snapshotOf(first, &a, 6, 1));
    try testing.expect(try fx.rt.snapshotOf(second, &b, 6, 1));
    // a frame in which nothing happened
    try testing.expect(!try fx.rt.snapshotOf(first, &a, 6, 1));
    try testing.expect(!try fx.rt.snapshotOf(second, &b, 6, 1));
    try testing.expect(!try fx.rt.snapshotOf(second, &b, 6, 1));
    try testing.expect(!try fx.rt.snapshotOf(first, &a, 6, 1));
    // a change in the focused view shows in both (the text is the same), the next frame has none again
    try fx.rt.run(.{ .insert = "z" });
    try testing.expect(try fx.rt.snapshotOf(second, &b, 6, 1));
    _ = try fx.rt.snapshotOf(first, &a, 6, 1); // whether the first view shows that line is not the point: the next frame has no change
    try testing.expect(!try fx.rt.snapshotOf(first, &a, 6, 1));
    try testing.expect(!try fx.rt.snapshotOf(second, &b, 6, 1));
}

test "a view that is not shown leaves the snapshot as it was" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.openLines("a.txt");
    var a = core.Snapshot.init(testing.allocator);
    defer a.deinit();
    try testing.expect(!try fx.rt.snapshotOf(@fromBackingInt(@intCast(999)), &a, 5, 0));
    try testing.expectEqual(@as(usize, 0), a.rows().len);
    fx.rt.setViewWidthOf(@fromBackingInt(@intCast(999)), 40); // nothing, and no crash
}

test "two panes show two files, and a pane that switches file keeps its view id" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.txt", "alpha\n");
    const left = fx.rt.focusedView();
    const right = try fx.split();
    try fx.open("b.txt", "beta\n"); // the focused pane (right) shows b now
    var a = core.Snapshot.init(testing.allocator);
    defer a.deinit();
    var b = core.Snapshot.init(testing.allocator);
    defer b.deinit();
    _ = try fx.rt.snapshotOf(left, &a, 5, 0);
    _ = try fx.rt.snapshotOf(right, &b, 5, 0);
    try testing.expectEqualStrings("alpha", rowText(&a, 0));
    try testing.expectEqualStrings("beta", rowText(&b, 0));
    try testing.expectEqual(right, fx.rt.focusedView());
    try testing.expect(fx.rt.viewBuffer(left).? != fx.rt.viewBuffer(right).?);
    // typing in the focused pane edits b; focusing the left pane edits a
    try fx.rt.run(.{ .insert = "B" });
    try fx.focus(left);
    try fx.rt.run(.{ .insert = "A" });
    _ = try fx.rt.snapshotOf(left, &a, 5, 0);
    _ = try fx.rt.snapshotOf(right, &b, 5, 0);
    try testing.expectEqualStrings("Aalpha", rowText(&a, 0));
    try testing.expectEqualStrings("Bbeta", rowText(&b, 0));
}

test "the width of a view is its own: a long line scrolls sideways in the pane that is narrow" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.txt", "0123456789abcdefghijklmnopqrstuvwxyz\n");
    const first = fx.rt.focusedView();
    const second = try fx.split();
    fx.rt.setViewWidthOf(first, 80);
    fx.rt.setViewWidthOf(second, 10);
    try fx.rt.run(.{ .move = .line_end }); // the focused (second) view, 10 cells wide, follows its caret to the end
    var a = core.Snapshot.init(testing.allocator);
    defer a.deinit();
    var b = core.Snapshot.init(testing.allocator);
    defer b.deinit();
    _ = try fx.rt.snapshotOf(first, &a, 3, 0);
    _ = try fx.rt.snapshotOf(second, &b, 3, 0);
    try testing.expectEqual(@as(usize, 0), a.rows()[0].left); // 80 cells: all of it fits
    try testing.expect(b.rows()[0].left > 0);
}

test "the selections of any view are told without moving the focus: the parked ones as they are, mapped through edits" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.txt", "hello world\nsecond line\n");
    const first = fx.rt.focusedView();
    try fx.rt.run(.{ .move = .{ .to = 3 } });
    // one view: its caret
    {
        const c = (try fx.rt.selectionsOf(testing.allocator, first)).?;
        defer c.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 1), c.carets.len);
        try testing.expectEqual(@as(usize, 3), c.carets[0].anchor);
        try testing.expectEqual(@as(usize, 3), c.carets[0].head);
        try testing.expectEqual(@as(usize, 0), c.primary);
    }
    const second = try fx.split();
    try fx.rt.run(.{ .move = .{ .to = 7 } });
    try fx.rt.run(.{ .extend = .{ .to = 9 } }); // the second view selects 7..9
    const version = fx.rt.ws.current().text_version;
    // the parked view (the first) and the focused one (the second), asked in either order
    {
        const a = (try fx.rt.selectionsOf(testing.allocator, first)).?;
        defer a.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 3), a.carets[0].head);
        const b = (try fx.rt.selectionsOf(testing.allocator, second)).?;
        defer b.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 7), b.carets[0].anchor);
        try testing.expectEqual(@as(usize, 9), b.carets[0].head);
    }
    try testing.expectEqual(second, fx.rt.focusedView()); // the focus did not move
    try testing.expectEqual(version, fx.rt.ws.current().text_version); // and nothing changed
    // an edit through the focused view moves the parked view's selections, and the answer follows
    try fx.rt.run(.{ .move = .{ .to = 0 } });
    try fx.rt.run(.{ .insert = "ab" });
    {
        const a = (try fx.rt.selectionsOf(testing.allocator, first)).?;
        defer a.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 5), a.carets[0].head);
    }
    // several carets, and which one is the primary
    try fx.rt.run(.add_cursor_below);
    {
        const b = (try fx.rt.selectionsOf(testing.allocator, second)).?;
        defer b.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 2), b.carets.len);
        try testing.expect(b.primary < b.carets.len);
        try testing.expectEqual(@as(usize, 1), b.primary); // the new caret, on the second line
        try testing.expect(b.carets[0].head < b.carets[1].head);
    }
    // and the parked view still has its one
    {
        const a = (try fx.rt.selectionsOf(testing.allocator, first)).?;
        defer a.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 1), a.carets.len);
    }
    // not a shown view: null
    try testing.expect((try fx.rt.selectionsOf(testing.allocator, @fromBackingInt(@intCast(999)))) == null);
}
