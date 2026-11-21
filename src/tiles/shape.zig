//! The shape of a layout as plain data: the split tree, the docks, and where focus is. It is what a saved layout says
//! about the tiling, and nothing else: what each pane holds is the app's (it knows its own content), and the numbers that
//! shape editing (`Tuning`) are not part of it.
//!
//! The tree is written in preorder, so the order alone says who is whose child: a `split` is followed by its first child's
//! items, then its second's. A shape from a file is not trusted: `apply` checks it whole and changes nothing when it is
//! wrong.
const std = @import("std");
const model = @import("model.zig");

const Pane = model.Pane;
const Dock = model.Dock;
const Dir = model.Dir;

/// One item of the tree in preorder.
pub const Item = union(enum) {
    leaf: Pane,
    split: struct { dir: Dir, ratio: f32 },
};

pub const Shape = struct {
    /// The tree in preorder; a lone `leaf` is a single pane.
    tree: []const Item,
    /// Open and size of each dock, in `Dock.all` order.
    docks: [Dock.all.len]model.Docks.Slot,
    focus: Pane,
    /// The tile that last had focus.
    last_tile: Pane,
};

/// Room for the items of any tree.
pub const Buffer = [2 * model.max_panes - 1]Item;

pub const Error = error{
    /// The tree is not a well-formed preorder, or names a pane twice or one that cannot exist.
    BadTree,
    /// A dock size is not a number.
    BadDock,
};

/// The shape of `s` (a `State(Content)`), its tree written into `buf`.
pub fn capture(s: anytype, buf: *Buffer) Shape {
    var n: usize = 0;
    walk(&s.tree, 0, buf, &n);
    var docks: [Dock.all.len]model.Docks.Slot = undefined;
    for (Dock.all) |d| docks[@backingInt(d)] = s.docks.get(d);
    return .{ .tree = buf[0..n], .docks = docks, .focus = s.focus, .last_tile = s.last_tile };
}

fn walk(t: *const model.Tree, ni: u8, buf: *Buffer, n: *usize) void {
    switch (t.nodes[ni]) {
        .leaf => |p| {
            buf[n.*] = .{ .leaf = p };
            n.* += 1;
        },
        .split => |sp| {
            buf[n.*] = .{ .split = .{ .dir = sp.dir, .ratio = sp.ratio } };
            n.* += 1;
            walk(t, sp.a, buf, n);
            walk(t, sp.b, buf, n);
        },
    }
}

/// Makes `shape` the tree, docks and focus of `s`, and empties every pane's content (the caller fills the panes the tree
/// has). On error `s` is untouched. A ratio is kept in range; a focus that names no pane moves to the lowest tile.
pub fn apply(s: anytype, shape: Shape) Error!void {
    for (shape.docks) |d| if (!std.math.isFinite(d.size)) return error.BadDock;

    var tree: model.Tree = .{};
    var used_panes: [model.max_panes]bool = @splat(false);
    var next: u8 = 0; // the node index the next item takes
    var pos: usize = 0; // the next item
    try build(shape.tree, &pos, &tree, &next, &used_panes);
    if (pos != shape.tree.len) return error.BadTree;

    var first: Pane = 0;
    for (used_panes, 0..) |u, i| if (u) {
        first = @intCast(i);
        break;
    };
    const focus_ok = if (Dock.of(shape.focus) != null) true else tree.leafOf(shape.focus) != null;
    const last_ok = tree.leafOf(shape.last_tile) != null;

    s.tree = tree;
    s.contents = @splat(null);
    s.dock_contents = @splat(null);
    for (Dock.all) |d| s.docks.slots[@backingInt(d)] = shape.docks[@backingInt(d)];
    s.last_tile = if (last_ok) shape.last_tile else first;
    s.focus = if (focus_ok) shape.focus else s.last_tile;
}

fn build(items: []const Item, pos: *usize, tree: *model.Tree, next: *u8, used: *[model.max_panes]bool) Error!void {
    if (pos.* >= items.len or next.* >= tree.nodes.len) return error.BadTree;
    const ni = next.*;
    next.* += 1;
    const item = items[pos.*];
    pos.* += 1;
    switch (item) {
        .leaf => |p| {
            if (p >= model.max_panes or used[p]) return error.BadTree;
            used[p] = true;
            tree.nodes[ni] = .{ .leaf = p };
            tree.used[ni] = true;
        },
        .split => |sp| {
            if (!std.math.isFinite(sp.ratio)) return error.BadTree;
            const a = next.*;
            try build(items, pos, tree, next, used);
            const b = next.*;
            try build(items, pos, tree, next, used);
            tree.nodes[ni] = .{ .split = .{
                .dir = sp.dir,
                .ratio = std.math.clamp(sp.ratio, model.min_ratio, 1 - model.min_ratio),
                .a = a,
                .b = b,
            } };
            tree.used[ni] = true;
        },
    }
}

// ---- tests ----

const testing = std.testing;
const State = model.State(u8);

fn sample() State {
    var s = State.initial(.{ 10, 11, 12, 13 });
    s.docks.slots[1].open = true;
    s.docks.slots[1].size = 300;
    s.dock_contents[1] = 99;
    s.setFocus(2);
    return s;
}

test "a shape round-trips: the same tiles in the same places, and the same docks and focus" {
    const a = sample();
    var buf: Buffer = undefined;
    const shape = capture(&a, &buf);

    var b: State = .{};
    try apply(&b, shape);
    const la = a.layout(model.test_body);
    const lb = b.layout(model.test_body);
    try testing.expectEqual(la.nleaves, lb.nleaves);
    for (0..la.nleaves) |i| {
        try testing.expectEqual(la.leaves[i].pane, lb.leaves[i].pane);
        try testing.expectEqual(la.leaves[i].rect, lb.leaves[i].rect);
    }
    try testing.expectEqual(a.focus, b.focus);
    try testing.expectEqual(a.last_tile, b.last_tile);
    try testing.expect(b.docks.get(.right).open);
    try testing.expectEqual(@as(f32, 300), b.docks.get(.right).size);
    // contents are the app's to fill
    try testing.expect(b.contents[0] == null and b.dock_contents[1] == null);
}

test "a shape that is wrong is refused and the state is untouched" {
    var buf: Buffer = undefined;
    const good = capture(&sample(), &buf);
    var s = sample();
    const before = s.tree;

    const bad = [_][]const Item{
        &.{}, // empty
        &.{.{ .split = .{ .dir = .h, .ratio = 0.5 } }}, // a split with no children
        &.{ .{ .split = .{ .dir = .h, .ratio = 0.5 } }, .{ .leaf = 0 } }, // one child
        &.{ .{ .leaf = 0 }, .{ .leaf = 1 } }, // items left over
        &.{ .{ .split = .{ .dir = .h, .ratio = 0.5 } }, .{ .leaf = 3 }, .{ .leaf = 3 } }, // a pane twice
        &.{.{ .leaf = model.max_panes }}, // a pane that cannot exist
        &.{ .{ .split = .{ .dir = .h, .ratio = std.math.nan(f32) } }, .{ .leaf = 0 }, .{ .leaf = 1 } },
    };
    for (bad) |items| {
        var shape = good;
        shape.tree = items;
        try testing.expectError(error.BadTree, apply(&s, shape));
    }
    var shape = good;
    shape.docks[0].size = std.math.inf(f32);
    try testing.expectError(error.BadDock, apply(&s, shape));

    try testing.expectEqual(before.nodes[0], s.tree.nodes[0]);
    try testing.expectEqual(@as(?u8, 10), s.contents[0]);
}

test "a ratio is kept in range, and a focus that names no pane goes to a tile" {
    var s: State = .{};
    var shape: Shape = .{
        .tree = &.{ .{ .split = .{ .dir = .v, .ratio = 7 } }, .{ .leaf = 4 }, .{ .leaf = 2 } },
        .docks = (State{}).docks.slots,
        .focus = 6,
        .last_tile = 5,
    };
    try apply(&s, shape);
    try testing.expectEqual(1 - model.min_ratio, s.tree.nodes[0].split.ratio);
    try testing.expectEqual(@as(Pane, 2), s.last_tile); // the lowest pane there is
    try testing.expectEqual(@as(Pane, 2), s.focus);

    shape.focus = Dock.right.pane(); // a dock is a pane to focus
    try apply(&s, shape);
    try testing.expectEqual(Dock.right.pane(), s.focus);
}
