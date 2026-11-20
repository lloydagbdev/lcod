//! The pane tree: the specification of `panes.zig` (geometry, neighbours, close, resize, exchange) and a property test on random layouts.
const std = @import("std");
const editor = @import("editor");
const panes = @import("panes.zig");

const testing = std.testing;
const Layout = panes.Layout;
const Rect = panes.Rect;
const Placed = panes.Placed;

fn v(n: u32) editor.ViewId {
    return @fromBackingInt(@intCast(n));
}

const area: Rect = .{ .x = 0, .y = 0, .w = 100, .h = 40 };

fn rectOf(l: *const Layout, view: editor.ViewId, a: Rect, gap: u32) !Rect {
    var buf: [panes.max_panes]Placed = undefined;
    for (l.place(a, gap, &buf)) |p| if (p.view == view) return p.rect;
    return error.NotPlaced;
}

fn expectRect(want: Rect, got: Rect) !void {
    try testing.expectEqual(want.x, got.x);
    try testing.expectEqual(want.y, got.y);
    try testing.expectEqual(want.w, got.w);
    try testing.expectEqual(want.h, got.h);
}

test "one pane takes the whole area" {
    var l = try Layout.init(testing.allocator, v(1));
    defer l.deinit();
    try testing.expectEqual(@as(usize, 1), l.count());
    try testing.expect(l.contains(v(1)));
    try testing.expect(!l.contains(v(2)));
    try expectRect(area, try rectOf(&l, v(1), area, 1));
    try testing.expectEqual(@as(?editor.ViewId, null), l.neighbour(v(1), .right, area, 1));
    try testing.expectError(error.LastPane, l.close(v(1)));
    try testing.expect(!l.resize(v(1), .right, 100));
}

test "a split puts the new pane on the side asked and shares the place, with a gap between" {
    var l = try Layout.init(testing.allocator, v(1));
    defer l.deinit();
    try l.split(v(1), .right, v(2));
    try expectRect(.{ .x = 0, .y = 0, .w = 49, .h = 40 }, try rectOf(&l, v(1), area, 1)); // (100 - 1) * 500 / 1000 = 49
    try expectRect(.{ .x = 50, .y = 0, .w = 50, .h = 40 }, try rectOf(&l, v(2), area, 1));
    try l.split(v(2), .down, v(3));
    try expectRect(.{ .x = 50, .y = 0, .w = 50, .h = 19 }, try rectOf(&l, v(2), area, 1)); // (40 - 1) / 2 = 19
    try expectRect(.{ .x = 50, .y = 20, .w = 50, .h = 20 }, try rectOf(&l, v(3), area, 1));
    try l.split(v(1), .left, v(4)); // on the left of 1
    try testing.expect((try rectOf(&l, v(4), area, 1)).x < (try rectOf(&l, v(1), area, 1)).x);
    try l.split(v(1), .up, v(5)); // above 1
    try testing.expect((try rectOf(&l, v(5), area, 1)).y < (try rectOf(&l, v(1), area, 1)).y);
    try testing.expectEqual(@as(usize, 5), l.count());
}

test "place lists the panes in the order of the tree and no gap is also fine" {
    var l = try Layout.init(testing.allocator, v(1));
    defer l.deinit();
    try l.split(v(1), .right, v(2));
    try l.split(v(2), .right, v(3));
    var buf: [panes.max_panes]Placed = undefined;
    const placed = l.place(area, 0, &buf);
    try testing.expectEqual(@as(usize, 3), placed.len);
    try testing.expectEqual(v(1), placed[0].view);
    try testing.expectEqual(v(2), placed[1].view);
    try testing.expectEqual(v(3), placed[2].view);
    try testing.expectEqual(@as(u32, 50), placed[0].rect.w);
    try testing.expectEqual(@as(u32, 50), placed[1].rect.x);
    try testing.expectEqual(@as(u32, 100), placed[2].rect.x + placed[2].rect.w); // the right edge is the window's
}

test "a split of a place that is not zero-based keeps the offsets" {
    var l = try Layout.init(testing.allocator, v(1));
    defer l.deinit();
    try l.split(v(1), .down, v(2));
    const a: Rect = .{ .x = 10, .y = 5, .w = 80, .h = 21 };
    try expectRect(.{ .x = 10, .y = 5, .w = 80, .h = 10 }, try rectOf(&l, v(1), a, 1)); // (21 - 1) / 2
    try expectRect(.{ .x = 10, .y = 16, .w = 80, .h = 10 }, try rectOf(&l, v(2), a, 1));
}

test "errors change nothing" {
    var l = try Layout.init(testing.allocator, v(1));
    defer l.deinit();
    try testing.expectError(error.UnknownView, l.split(v(9), .right, v(2)));
    try testing.expectError(error.DuplicateView, l.split(v(1), .right, v(1)));
    try testing.expectError(error.UnknownView, l.close(v(9)));
    try testing.expectEqual(@as(usize, 1), l.count());
    var n: u32 = 2;
    while (l.count() < panes.max_panes) : (n += 1) try l.split(v(1), .right, v(n));
    try testing.expectError(error.TooManyPanes, l.split(v(1), .down, v(100)));
    try testing.expectEqual(@as(usize, panes.max_panes), l.count());
    try testing.expect(!l.contains(v(100)));
}

fn threePanes() !Layout {
    // 1 on the left, 2 on top right, 3 below it
    var l = try Layout.init(testing.allocator, v(1));
    errdefer l.deinit();
    try l.split(v(1), .right, v(2));
    try l.split(v(2), .down, v(3));
    return l;
}

test "the neighbour is the nearest pane that shares some of the side, the one holding its middle first" {
    var l = try threePanes();
    defer l.deinit();
    try testing.expectEqual(@as(?editor.ViewId, v(1)), l.neighbour(v(2), .left, area, 1));
    try testing.expectEqual(@as(?editor.ViewId, v(1)), l.neighbour(v(3), .left, area, 1));
    try testing.expectEqual(@as(?editor.ViewId, v(3)), l.neighbour(v(2), .down, area, 1));
    try testing.expectEqual(@as(?editor.ViewId, v(2)), l.neighbour(v(3), .up, area, 1));
    try testing.expectEqual(@as(?editor.ViewId, null), l.neighbour(v(2), .right, area, 1));
    try testing.expectEqual(@as(?editor.ViewId, null), l.neighbour(v(2), .up, area, 1));
    try testing.expectEqual(@as(?editor.ViewId, null), l.neighbour(v(3), .down, area, 1));
    try testing.expectEqual(@as(?editor.ViewId, null), l.neighbour(v(1), .left, area, 1));
    // pane 1 is as tall as both: the middle of its right side (row 20) is in pane 3 (rows 20 to 39)
    try testing.expectEqual(@as(?editor.ViewId, v(3)), l.neighbour(v(1), .right, area, 1));
    try testing.expectEqual(@as(?editor.ViewId, null), l.neighbour(v(9), .right, area, 1));
}

test "close gives the place to the pane it was split from" {
    var l = try threePanes();
    defer l.deinit();
    try l.close(v(2));
    try testing.expectEqual(@as(usize, 2), l.count());
    try expectRect(.{ .x = 50, .y = 0, .w = 50, .h = 40 }, try rectOf(&l, v(3), area, 1)); // the whole right side
    try l.close(v(1));
    try expectRect(area, try rectOf(&l, v(3), area, 1));
    try testing.expectError(error.LastPane, l.close(v(3)));
}

test "close of a pane in the middle of a row keeps the others in order" {
    var l = try Layout.init(testing.allocator, v(1));
    defer l.deinit();
    try l.split(v(1), .right, v(2));
    try l.split(v(2), .right, v(3));
    try l.close(v(2));
    var buf: [panes.max_panes]Placed = undefined;
    const placed = l.place(area, 1, &buf);
    try testing.expectEqual(@as(usize, 2), placed.len);
    try testing.expectEqual(v(1), placed[0].view);
    try testing.expectEqual(v(3), placed[1].view);
    try testing.expectEqual(@as(u32, 100), placed[1].rect.x + placed[1].rect.w);
}

test "resize moves the edge of a pane on the side asked" {
    var l = try Layout.init(testing.allocator, v(1));
    defer l.deinit();
    try l.split(v(1), .right, v(2));
    try testing.expect(l.resize(v(1), .right, 100)); // the seam moves right: pane 1 grows
    try testing.expectEqual(@as(u32, 59), (try rectOf(&l, v(1), area, 1)).w); // 99 * 600 / 1000
    try testing.expect(l.resize(v(2), .left, 100)); // the same seam seen from pane 2: pane 2 grows
    try testing.expectEqual(@as(u32, 49), (try rectOf(&l, v(1), area, 1)).w);
    try testing.expect(!l.resize(v(1), .left, 100)); // the window's border
    try testing.expect(!l.resize(v(1), .up, 100)); // no split above
    try testing.expect(!l.resize(v(9), .right, 100));
    // never to nothing
    var i: usize = 0;
    while (i < 40) : (i += 1) _ = l.resize(v(1), .right, -100);
    try testing.expect((try rectOf(&l, v(1), area, 1)).w > 0);
    i = 0;
    while (i < 40) : (i += 1) _ = l.resize(v(1), .right, 100);
    try testing.expect((try rectOf(&l, v(2), area, 1)).w > 0);
}

test "exchange swaps two panes' views and keeps the shape" {
    var l = try threePanes();
    defer l.deinit();
    try testing.expect(l.exchange(v(2), .down, area, 1)); // 2 goes down, 3 comes up
    try expectRect(.{ .x = 50, .y = 0, .w = 50, .h = 19 }, try rectOf(&l, v(3), area, 1));
    try expectRect(.{ .x = 50, .y = 20, .w = 50, .h = 20 }, try rectOf(&l, v(2), area, 1));
    try testing.expect(!l.exchange(v(2), .down, area, 1)); // nothing below it now
    try testing.expect(l.exchange(v(2), .left, area, 1));
    try expectRect(.{ .x = 0, .y = 0, .w = 49, .h = 40 }, try rectOf(&l, v(2), area, 1));
}

test "an area too small for the gaps gives panes of size 0, never a crash" {
    var l = try Layout.init(testing.allocator, v(1));
    defer l.deinit();
    var n: u32 = 2;
    while (l.count() < 8) : (n += 1) try l.split(v(n - 1), if (n % 2 == 0) Dir.right else Dir.down, v(n));
    const tiny: Rect = .{ .x = 3, .y = 3, .w = 2, .h = 1 };
    var buf: [panes.max_panes]Placed = undefined;
    for (l.place(tiny, 1, &buf)) |p| {
        try testing.expect(p.rect.x >= tiny.x and p.rect.x + p.rect.w <= tiny.x + tiny.w);
        try testing.expect(p.rect.y >= tiny.y and p.rect.y + p.rect.h <= tiny.y + tiny.h);
    }
    for (l.place(.{}, 0, &buf)) |p| try testing.expectEqual(@as(u32, 0), p.rect.w * p.rect.h);
}

const Dir = panes.Dir;

fn overlap(a: Rect, b: Rect) bool {
    return a.w > 0 and a.h > 0 and b.w > 0 and b.h > 0 and a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h;
}

test "random layouts: panes lie inside the area, never overlap, and every neighbour is another pane" {
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const rnd = prng.random();
    for (0..300) |round| {
        var l = try Layout.init(testing.allocator, v(1));
        defer l.deinit();
        var next: u32 = 2;
        var ids: std.ArrayList(u32) = .empty;
        defer ids.deinit(testing.allocator);
        try ids.append(testing.allocator, 1);
        for (0..40) |_| {
            switch (rnd.uintLessThan(u8, 6)) {
                0, 1, 2 => {
                    const target = ids.items[rnd.uintLessThan(usize, ids.items.len)];
                    const dir = rnd.enumValue(Dir);
                    if (l.split(v(target), dir, v(next))) {
                        try ids.append(testing.allocator, next);
                        next += 1;
                    } else |err| try testing.expect(err == error.TooManyPanes);
                },
                3 => if (ids.items.len > 1) {
                    const at = rnd.uintLessThan(usize, ids.items.len);
                    try l.close(v(ids.items[at]));
                    _ = ids.swapRemove(at);
                },
                4 => _ = l.resize(v(ids.items[rnd.uintLessThan(usize, ids.items.len)]), rnd.enumValue(Dir), rnd.intRangeAtMost(i32, -300, 300)),
                else => _ = l.exchange(v(ids.items[rnd.uintLessThan(usize, ids.items.len)]), rnd.enumValue(Dir), area, 1),
            }
            try testing.expectEqual(ids.items.len, l.count());
            const a: Rect = .{ .x = rnd.uintAtMost(u32, 5), .y = rnd.uintAtMost(u32, 5), .w = rnd.uintAtMost(u32, 150), .h = rnd.uintAtMost(u32, 60) };
            const gap = rnd.uintAtMost(u32, 2);
            var buf: [panes.max_panes]Placed = undefined;
            const placed = l.place(a, gap, &buf);
            try testing.expectEqual(ids.items.len, placed.len);
            for (placed, 0..) |p, i| {
                testing.expect(p.rect.x >= a.x and p.rect.x + p.rect.w <= a.x + a.w) catch |e| {
                    std.debug.print("round {d}\n", .{round});
                    return e;
                };
                try testing.expect(p.rect.y >= a.y and p.rect.y + p.rect.h <= a.y + a.h);
                for (placed[0..i]) |q| try testing.expect(!overlap(p.rect, q.rect));
                if (l.neighbour(p.view, rnd.enumValue(Dir), a, gap)) |n| try testing.expect(n != p.view and l.contains(n));
            }
        }
    }
}

test "a seam is found on a gap cell between two halves, and nowhere else" {
    var l = try Layout.init(testing.allocator, v(1));
    defer l.deinit();
    try testing.expect(l.seamAt(area, 1, 5, 5) == null); // one pane: no seam
    try l.split(v(1), .right, v(2)); // panes 0..48 and 50..99, the gap at x = 49
    const seam = l.seamAt(area, 1, 49, 0).?;
    try testing.expectEqual(seam, l.seamAt(area, 1, 49, 39).?); // the same seam all the way down
    try testing.expect(l.seamAt(area, 1, 48, 5) == null);
    try testing.expect(l.seamAt(area, 1, 50, 5) == null);
    try testing.expect(l.seamAt(area, 1, 49, 40) == null); // below the area
    try testing.expect(l.seamAt(area, 1, 200, 5) == null);
    try testing.expect(l.seamAt(area, 0, 49, 5) == null); // no gap, no seam
}

test "dragging a seam moves the edge to the pointer, within limits" {
    var l = try Layout.init(testing.allocator, v(1));
    defer l.deinit();
    try l.split(v(1), .right, v(2));
    const seam = l.seamAt(area, 1, 49, 5).?;
    l.dragSeam(seam, area, 1, 70, 5);
    try expectRect(.{ .x = 0, .y = 0, .w = 70, .h = 40 }, try rectOf(&l, v(1), area, 1));
    try expectRect(.{ .x = 71, .y = 0, .w = 29, .h = 40 }, try rectOf(&l, v(2), area, 1));
    try testing.expectEqual(seam, l.seamAt(area, 1, 70, 5).?); // it is where the pointer is, and still the same seam
    l.dragSeam(seam, area, 1, 0, 5); // never to nothing
    try testing.expectEqual(@as(u32, 4), (try rectOf(&l, v(1), area, 1)).w); // 50 thousandths of 99
    l.dragSeam(seam, area, 1, 99, 5);
    try testing.expectEqual(@as(u32, 94), (try rectOf(&l, v(1), area, 1)).w); // 950 thousandths
    l.dragSeam(seam, area, 1, 30, 39); // only the axis counts: y does nothing here
    try testing.expectEqual(@as(u32, 30), (try rectOf(&l, v(1), area, 1)).w);
}

test "a seam inside a column moves with y, and the other seam stays" {
    var l = try threePanes(); // 1 | (2 above 3)
    defer l.deinit();
    const across = l.seamAt(area, 1, 49, 5).?;
    const between = l.seamAt(area, 1, 60, 19).?; // the gap row between 2 and 3
    try testing.expect(across != between);
    l.dragSeam(between, area, 1, 60, 30);
    try expectRect(.{ .x = 50, .y = 0, .w = 50, .h = 30 }, try rectOf(&l, v(2), area, 1));
    try expectRect(.{ .x = 50, .y = 31, .w = 50, .h = 9 }, try rectOf(&l, v(3), area, 1));
    try expectRect(.{ .x = 0, .y = 0, .w = 49, .h = 40 }, try rectOf(&l, v(1), area, 1)); // the left pane is as it was
    try testing.expectEqual(between, l.seamAt(area, 1, 60, 30).?);
}
