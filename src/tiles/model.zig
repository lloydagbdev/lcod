//! The layout model of a tiling desktop: a tree of tiled panes with draggable dividers,
//! and docks fixed against the window's
//! edges. Pure: it imports only `gfx.Rect`, so all of it (tree edits, layout, drop rules,
//! the state transitions the keys
//! and the mouse trigger) is tested without a window. The desktop and the lab apps are the glue on top.
//!
//! This is the window editor's tiling model, moved here from the gris toolkit: tiling is the desktop app's business, not the toolkit's (it imports only `gris.Rect`).
//!
//! A pane has a stable identity (`Pane`) and holds a `Content`: whatever type the app gives `State`.
//! The model only stores it, so what a content is, looks like and does is the app's business.
const std = @import("std");
const Rect = @import("gris").Rect;

/// The default gap between panes.
pub const divider: f32 = 6;
/// Around the whole tiling area; the same as the gap between panes.
pub const margin: f32 = divider;
/// The least share of a split either side keeps.
pub const min_ratio: f32 = 0.1;
/// The default title-strip height.
pub const title_h: f32 = 24;
/// The default corner radius for pane decorations.
pub const radius: f32 = 6;
/// The smallest pane width or height a split respects.
pub const min_px: f32 = 8;
/// The largest pane width or height a split respects.
pub const max_px: f32 = 48;
/// How far a titlebar press travels before it is a drag and not a click.
pub const drag_slop: f32 = 4;
/// Within this fraction of a pane's width or height, a drop splits that edge; further in, it swaps.
pub const edge_zone: f32 = 0.25;
/// How far one resize chord moves a divider.
pub const resize_step: f32 = 24;
/// The smallest a dock gets, and the share of the room it may take at most.
pub const min_dock: f32 = 80;
/// The largest share of the room a dock may take.
pub const max_dock_share: f32 = 0.6;

/// The numbers that shape the layout and its editing, as values the app can choose (the constants
/// above are their defaults). `State` carries one; none of it is part of what a layout file says.
pub const Tuning = struct {
    /// Between panes, and round the whole tiling area.
    gap: f32 = divider,
    /// Between a dock and what is beside it.
    dock_gap: f32 = divider,
    /// The least share of its room either side of a split keeps.
    min_ratio: f32 = min_ratio,
    /// The least width or height, in pixels, either side of a split keeps (0: only `min_ratio` limits).
    min_pane: f32 = 0,
    /// How far one resize chord moves a divider.
    resize_step: f32 = resize_step,
    /// Within this fraction of a pane's width or height, a drop splits that edge; further in, it swaps.
    edge_zone: f32 = edge_zone,
    min_dock: f32 = min_dock,
    max_dock_share: f32 = max_dock_share,

    /// The least share of a split's `span` (pixels) one side keeps: `min_ratio`, or `min_pane`
    /// pixels if that is more (never past half).
    pub fn minShare(t: Tuning, span: f32) f32 {
        const by_px = if (span > 0) t.min_pane / span else 0;
        return @min(0.5, @max(t.min_ratio, by_px));
    }
};

/// The most tiled panes the model holds.
pub const max_panes = 8;

/// A side of a pane, or a direction to look or move in.
pub const Side = enum {
    left,
    right,
    up,
    down,

    pub fn dir(s: Side) Dir {
        return switch (s) {
            .left, .right => .h,
            .up, .down => .v,
        };
    }

    /// Whether a pane placed on this side comes first (left or top) in its split.
    pub fn first(s: Side) bool {
        return s == .left or s == .up;
    }

    pub fn opposite(s: Side) Side {
        return switch (s) {
            .left => .right,
            .right => .left,
            .up => .down,
            .down => .up,
        };
    }
};

/// A split direction: side by side (`h`) or stacked (`v`).
pub const Dir = enum { h, v };

/// A pane's identity, stable while the tree around it changes. Tiles are `0..max_panes`; the docks follow.
pub const Pane = u8;

/// A dock: a pane fixed against one edge of the window, outside the split tree.
pub const Dock = enum {
    left,
    right,
    bottom,

    pub const all = [_]Dock{ .left, .right, .bottom };

    pub fn pane(d: Dock) Pane {
        return max_panes + @as(Pane, @backingInt(d));
    }

    pub fn of(p: Pane) ?Dock {
        if (p < max_panes or p - max_panes >= all.len) return null;
        // a number past the docks is no pane at all
        return @fromBackingInt(@intCast(p - max_panes));
    }

    pub fn dir(d: Dock) Dir {
        return if (d == .bottom) .v else .h;
    }

    /// The side of the window the dock sits against.
    pub fn edge(d: Dock) Side {
        return switch (d) {
            .left => .left,
            .right => .right,
            .bottom => .down,
        };
    }

    /// +1 when its divider moving `toward` makes the dock bigger, -1 smaller, null when that is not its axis.
    pub fn growth(d: Dock, toward: Side) ?f32 {
        const inward = d.edge().opposite();
        if (toward == inward) return 1;
        if (toward == d.edge()) return -1;
        return null;
    }
    // Mapping a key to a dock is input glue; it lives in `app.zig`.
};

/// Which docks are open and how big (width, or height for the bottom one, in logical pixels).
/// What a dock holds is the state's (`State.dock_contents`): a size belongs to the edge, a content moves
/// between docks (`State.moveDock`).
pub const Docks = struct {
    pub const Slot = struct { open: bool = false, size: f32 };

    slots: [Dock.all.len]Slot = .{ .{ .size = 220 }, .{ .size = 240 }, .{ .size = 160 } },

    pub fn get(ds: *const Docks, d: Dock) Slot {
        return ds.slots[@backingInt(d)];
    }

    /// `size` kept between `min_dock` and its share of `room` (the space it is carved from).
    pub fn clamped(d: Dock, size: f32, room: Rect) f32 {
        return clampedWith(d, size, room, .{});
    }

    pub fn clampedWith(d: Dock, size: f32, room: Rect, t: Tuning) f32 {
        const extent = if (d.dir() == .h) room.w else room.h;
        return std.math.clamp(size, t.min_dock, @max(t.min_dock, extent * t.max_dock_share - t.dock_gap));
    }

    pub fn resize(ds: *Docks, d: Dock, size: f32, room: Rect) void {
        ds.resizeWith(d, size, room, .{});
    }

    pub fn resizeWith(ds: *Docks, d: Dock, size: f32, room: Rect, t: Tuning) void {
        ds.slots[@backingInt(d)].size = clampedWith(d, size, room, t);
    }
};

/// One split node: direction, ratio and the two child node indices.
pub const Split = struct { dir: Dir, ratio: f32, a: u8, b: u8 };

/// A tree node: a pane leaf or a split.
pub const Node = union(enum) { leaf: Pane, split: Split };

/// The split tree: nodes in a fixed array, the root always at 0. Operations rewrite nodes in place,
/// so the root and every parent link stay valid without any pointer fix-ups.
pub const Tree = struct {
    const capacity = 2 * max_panes - 1;

    nodes: [capacity]Node = undefined,
    used: [capacity]bool = @splat(false),

    pub fn init(pane: Pane) Tree {
        var t: Tree = .{};
        t.nodes[0] = .{ .leaf = pane };
        t.used[0] = true;
        return t;
    }

    fn alloc(t: *Tree, node: Node) u8 {
        for (&t.used, 0..) |*u, i| if (!u.*) {
            u.* = true;
            t.nodes[i] = node;
            return @intCast(i);
        };
        unreachable; // the caller checked `count` against `max_panes`
    }

    pub fn count(t: *const Tree) usize {
        var n: usize = 0;
        for (t.used, t.nodes) |u, node| {
            if (u and node == .leaf) n += 1;
        }
        return n;
    }

    pub fn leafOf(t: *const Tree, pane: Pane) ?u8 {
        for (t.used, t.nodes, 0..) |u, node, i| {
            if (u and node == .leaf and node.leaf == pane) return @intCast(i);
        }
        return null;
    }

    pub fn parentOf(t: *const Tree, ni: u8) ?u8 {
        for (t.used, t.nodes, 0..) |u, node, i| {
            if (u and node == .split and (node.split.a == ni or node.split.b == ni)) return @intCast(i);
        }
        return null;
    }

    /// The split node nearest above `pane` that divides along `dir`:
    /// the divider that resizes it on that axis.
    pub fn dividerOf(t: *const Tree, pane: Pane, dir: Dir) ?u8 {
        var ni = t.leafOf(pane) orelse return null;
        while (t.parentOf(ni)) |pi| : (ni = pi) {
            if (t.nodes[pi].split.dir == dir) return pi;
        }
        return null;
    }

    /// Puts `new` beside `target`, on `side` of it, taking half of its room. False when the tree is full.
    pub fn split(t: *Tree, target: Pane, side: Side, new: Pane) bool {
        if (t.count() >= max_panes) return false;
        const ni = t.leafOf(target) orelse return false;
        const old = t.alloc(t.nodes[ni]);
        const added = t.alloc(.{ .leaf = new });
        t.nodes[ni] = .{ .split = .{
            .dir = side.dir(),
            .ratio = 0.5,
            .a = if (side.first()) added else old,
            .b = if (side.first()) old else added,
        } };
        return true;
    }

    /// The first pane at or below node `ni`.
    fn firstLeaf(t: *const Tree, ni: u8) Pane {
        return switch (t.nodes[ni]) {
            .leaf => |p| p,
            .split => |s| t.firstLeaf(s.a),
        };
    }

    /// Takes `pane` out of the tree; its sibling grows into the room. Returns a pane of the sibling, or null
    /// (nothing changed) for the last pane.
    pub fn remove(t: *Tree, pane: Pane) ?Pane {
        const ni = t.leafOf(pane) orelse return null;
        const pi = t.parentOf(ni) orelse return null;
        const s = t.nodes[pi].split;
        const sibling = if (s.a == ni) s.b else s.a;
        const heir = t.firstLeaf(sibling);
        t.nodes[pi] = t.nodes[sibling];
        t.used[ni] = false;
        t.used[sibling] = false;
        return heir;
    }

    pub fn swap(t: *Tree, a: Pane, b: Pane) void {
        const na = t.leafOf(a) orelse return;
        const nb = t.leafOf(b) orelse return;
        t.nodes[na].leaf = b;
        t.nodes[nb].leaf = a;
    }

    /// Moves `pane` to `side` of `target`, or swaps them when `side` is null. Nothing changes if it cannot.
    pub fn move(t: *Tree, pane: Pane, target: Pane, side: ?Side) void {
        if (pane == target) return;
        const s = side orelse return t.swap(pane, target);
        if (t.remove(pane) == null) return;
        std.debug.assert(t.split(target, s, pane)); // removing made room
    }
};

/// Every rectangle of the screen, from the tree and the body: pure, so `update` and `draw` agree.
pub const Layout = struct {
    pub const Leaf = struct { pane: Pane, rect: Rect };
    /// What a divider moves: a split's ratio or a dock's size.
    pub const Target = union(enum) { split: u8, dock: Dock };
    /// `bounds` is the room it divides; `rect` the gap between the two sides.
    pub const Divider = struct { target: Target, dir: Dir, bounds: Rect, rect: Rect };

    const capacity = max_panes + Dock.all.len;

    leaves: [capacity]Leaf = undefined,
    nleaves: usize = 0,
    dividers: [capacity]Divider = undefined,
    ndividers: usize = 0,
    /// What it was built with.
    tuning: Tuning = .{},

    /// The open docks against the edges of the padded body, then the tree in what is left.
    pub fn build(tree: *const Tree, docks: *const Docks, body: Rect) Layout {
        return buildWith(tree, docks, body, .{});
    }

    pub fn buildWith(tree: *const Tree, docks: *const Docks, body: Rect, t: Tuning) Layout {
        var l: Layout = .{ .tuning = t };
        var area = body.inset(t.gap);
        for (Dock.all) |d| {
            const slot = docks.get(d);
            if (!slot.open) continue;
            const room = area;
            const size = Docks.clampedWith(d, slot.size, room, t);
            const rect, const gap = switch (d) {
                .left => .{ area.takeLeft(size), area.takeLeft(t.dock_gap) },
                .right => .{ area.takeRight(size), area.takeRight(t.dock_gap) },
                .bottom => .{ area.takeBottom(size), area.takeBottom(t.dock_gap) },
            };
            l.leaves[l.nleaves] = .{ .pane = d.pane(), .rect = rect };
            l.nleaves += 1;
            l.dividers[l.ndividers] = .{
                .target = .{ .dock = d },
                .dir = d.dir(),
                .bounds = room,
                .rect = gap,
            };
            l.ndividers += 1;
        }
        l.place(tree, 0, area);
        return l;
    }

    fn place(l: *Layout, tree: *const Tree, ni: u8, r: Rect) void {
        switch (tree.nodes[ni]) {
            .leaf => |pane| {
                l.leaves[l.nleaves] = .{ .pane = pane, .rect = r };
                l.nleaves += 1;
            },
            .split => |s| {
                const halves = switch (s.dir) {
                    .h => r.splitH(s.ratio, l.tuning.gap),
                    .v => r.splitV(s.ratio, l.tuning.gap),
                };
                l.dividers[l.ndividers] = .{
                    .target = .{ .split = ni },
                    .dir = s.dir,
                    .bounds = r,
                    .rect = halves.gap,
                };
                l.ndividers += 1;
                l.place(tree, s.a, halves.a);
                l.place(tree, s.b, halves.b);
            },
        }
    }

    pub fn leafList(l: *const Layout) []const Leaf {
        return l.leaves[0..l.nleaves];
    }

    pub fn dividerList(l: *const Layout) []const Divider {
        return l.dividers[0..l.ndividers];
    }

    pub fn dividerFor(l: *const Layout, target: Target) ?Divider {
        for (l.dividerList()) |d| if (std.meta.eql(d.target, target)) return d;
        return null;
    }

    pub fn rectOf(l: *const Layout, pane: Pane) ?Rect {
        for (l.leafList()) |leaf| if (leaf.pane == pane) return leaf.rect;
        return null;
    }

    pub fn paneAt(l: *const Layout, x: f32, y: f32) ?Leaf {
        for (l.leafList()) |leaf| if (leaf.rect.contains(x, y)) return leaf;
        return null;
    }

    /// The pane next to `from` toward `side`: the closest one lying beyond it, preferring the aligned.
    pub fn neighbour(l: *const Layout, from: Pane, side: Side) ?Pane {
        const c = (l.rectOf(from) orelse return null).center();
        var best: ?Pane = null;
        var best_score = std.math.inf(f32);
        for (l.leafList()) |leaf| {
            if (leaf.pane == from) continue;
            const o = leaf.rect.center();
            const along, const across = switch (side) {
                .up => .{ c.y - o.y, o.x - c.x },
                .down => .{ o.y - c.y, o.x - c.x },
                .left => .{ c.x - o.x, o.y - c.y },
                .right => .{ o.x - c.x, o.y - c.y },
            };
            if (along <= 0) continue;
            const score = along + 2 * @abs(across);
            if (score < best_score) {
                best_score = score;
                best = leaf.pane;
            }
        }
        return best;
    }
};

/// Where a drop at `(x, y)` over `r` lands: the edge it is within `edge_zone` of (the nearest one),
/// or null for
/// the middle, which swaps.
pub fn dropSide(r: Rect, x: f32, y: f32) ?Side {
    return dropSideWith(r, x, y, edge_zone);
}

/// `dropSide` with an explicit edge-zone fraction.
pub fn dropSideWith(r: Rect, x: f32, y: f32, zone: f32) ?Side {
    const fx = (x - r.x) / @max(1, r.w);
    const fy = (y - r.y) / @max(1, r.h);
    const d = [_]f32{ fx, 1 - fx, fy, 1 - fy };
    const sides = [_]Side{ .left, .right, .up, .down };
    var best: usize = 0;
    for (d, 0..) |v, i| {
        if (v < d[best]) best = i;
    }
    return if (d[best] <= zone) sides[best] else null;
}

/// The part of `r` a drop at `side` would take: the half on that side, the whole for the middle.
pub fn dropRect(r: Rect, side: ?Side) Rect {
    const s = side orelse return r;
    var rest = r;
    return switch (s) {
        .left => rest.takeLeft(r.w / 2),
        .right => blk: {
            _ = rest.takeLeft(r.w / 2);
            break :blk rest;
        },
        .up => rest.takeTop(r.h / 2),
        .down => blk: {
            _ = rest.takeTop(r.h / 2);
            break :blk rest;
        },
    };
}

/// Where the pane being dragged would land: over `target`, at `side` (null: swap).
pub const Drop = struct { target: Pane, side: ?Side, rect: Rect };

/// Where the pane being dragged would land if released at `(x, y)`.
/// A dock's pane lands on another dock (they trade places); a tile
/// lands on a tile, never on a dock.
/// Takes plain numbers instead of a `Pointer`, so the model needs no input types.
pub fn dropAt(l: *const Layout, x: f32, y: f32, pane: Pane) ?Drop {
    const over = l.paneAt(x, y) orelse return null;
    if (over.pane == pane) return null;
    if (Dock.of(pane) != null) return if (Dock.of(over.pane) != null)
        .{ .target = over.pane, .side = null, .rect = over.rect }
    else
        null;
    if (Dock.of(over.pane) != null) return null;
    const side = dropSideWith(over.rect, x, y, l.tuning.edge_zone);
    return .{ .target = over.pane, .side = side, .rect = dropRect(over.rect, side) };
}

/// The title strip's height for a line of text `line` tall.
/// The number comes in (from the shell font's line height), so layout stays a pure function of its arguments.
pub fn titleHeight(line: f32) f32 {
    return @max(title_h, line + 8);
}

/// Everything about the screen that changes: the tree, what each pane holds, the docks, focus.
/// The key and mouse
/// handlers call these; none of them touch input or drawing, so each is a plain function a test can call.
pub fn State(comptime Content: type) type {
    return struct {
        const Self = @This();

        tree: Tree = .{},
        /// What each pane holds; null once closed. Indexed by `Pane`.
        contents: [max_panes]?Content = @splat(null),
        docks: Docks = .{},
        /// What each dock holds; null when empty. Indexed by `Dock`.
        dock_contents: [Dock.all.len]?Content = @splat(null),
        /// How the layout is built and edited (not part of a saved layout).
        tuning: Tuning = .{},
        focus: Pane = 1,
        /// The tile that last had focus: where focus returns when the dock holding it closes.
        last_tile: Pane = 1,

        /// Four tiles: 0 | (1 | 2) over 3, holding `contents` in that order.
        pub fn initial(contents: [4]Content) Self {
            var s: Self = .{ .tree = Tree.init(0) };
            for (contents, 0..) |k, i| s.contents[i] = k;
            // files | (editor | preview) over log
            std.debug.assert(s.tree.split(0, .right, 1));
            std.debug.assert(s.tree.split(1, .down, 3));
            std.debug.assert(s.tree.split(1, .right, 2));
            s.tree.nodes[0].split.ratio = 0.22;
            s.tree.nodes[s.tree.nodes[0].split.b].split.ratio = 0.72;
            return s;
        }

        pub fn layout(s: *const Self, body: Rect) Layout {
            return Layout.buildWith(&s.tree, &s.docks, body, s.tuning);
        }

        pub fn setFocus(s: *Self, pane: Pane) void {
            s.focus = pane;
            if (Dock.of(pane) == null) s.last_tile = pane;
        }

        pub fn contentOf(s: *const Self, pane: Pane) ?Content {
            if (Dock.of(pane)) |d| return s.dock_contents[@backingInt(d)];
            return s.contents[pane];
        }

        /// Takes the focused pane out of the tiles to live in a window of its own:
        /// its sibling grows into the room. Returns what it
        /// held; null for a dock or the last tile.
        pub fn detachFocused(s: *Self) ?Content {
            if (Dock.of(s.focus) != null) return null;
            const gone = s.focus;
            const content = s.contents[gone] orelse return null;
            const heir = s.tree.remove(gone) orelse return null;
            s.contents[gone] = null;
            s.setFocus(heir);
            return content;
        }

        /// Puts a detached pane back: beside the tile that last had focus, on its right. Focuses it.
        /// If the tiles are full it is
        /// dropped.
        pub fn attach(s: *Self, content: Content) void {
            const pane = s.newPane(content) orelse return;
            if (s.tree.split(s.last_tile, .right, pane)) {
                s.setFocus(pane);
            } else s.contents[pane] = null;
        }

        /// Replaces what `pane` holds, tile or dock. A tile that does not exist is left alone.
        pub fn setContent(s: *Self, pane: Pane, content: Content) void {
            if (Dock.of(pane)) |d| {
                s.dock_contents[@backingInt(d)] = content;
            } else if (pane < max_panes and s.contents[pane] != null) s.contents[pane] = content;
        }

        /// A free pane identity holding `content`, or null when all are in use.
        pub fn newPane(s: *Self, content: Content) ?Pane {
            for (&s.contents, 0..) |*slot, i| if (slot.* == null) {
                slot.* = content;
                return @intCast(i);
            };
            return null;
        }

        /// Closes the focused pane and focuses what took its room.
        pub fn closeFocused(s: *Self) void {
            if (Dock.of(s.focus) != null) return; // docks stay put
            const gone = s.focus;
            const heir = s.tree.remove(gone) orelse return;
            s.contents[gone] = null;
            s.setFocus(heir);
        }

        /// Opens a pane holding `content` beside the focused one, on `side`, and focuses it.
        pub fn splitFocused(s: *Self, side: Side, content: Content) void {
            if (Dock.of(s.focus) != null) return;
            const pane = s.newPane(content) orelse return;
            if (s.tree.split(s.focus, side, pane)) {
                s.setFocus(pane);
            } else s.contents[pane] = null;
        }

        /// Hops the focused pane over its neighbour toward `side`.
        pub fn hopFocused(s: *Self, l: *const Layout, side: Side) void {
            if (Dock.of(s.focus) != null) return;
            const over = l.neighbour(s.focus, side) orelse return;
            if (Dock.of(over) == null) s.tree.move(s.focus, over, side);
        }

        /// Alt+arrow: focus moves to the neighbour. With `swap`, the two tiles trade places
        /// (focus stays with the pane).
        pub fn moveFocus(s: *Self, l: *const Layout, side: Side, swap: bool) void {
            const next = l.neighbour(s.focus, side) orelse return;
            if (!swap) return s.setFocus(next);
            if (Dock.of(s.focus) == null and Dock.of(next) == null) s.tree.swap(s.focus, next);
        }

        /// Moves the divider that bounds the focused pane on `side`'s axis toward `side`, so the pane grows when
        /// the divider lies that way and shrinks when it lies the other. Nothing happens when the axis has none.
        pub fn resizeFocused(s: *Self, l: *const Layout, side: Side) void {
            if (Dock.of(s.focus)) |dock| {
                const growth = dock.growth(side) orelse return;
                const d = l.dividerFor(.{ .dock = dock }) orelse return;
                s.docks.resizeWith(
                    dock,
                    s.docks.get(dock).size + growth * s.tuning.resize_step,
                    d.bounds,
                    s.tuning,
                );
                return;
            }
            const ni = s.tree.dividerOf(s.focus, side.dir()) orelse return;
            const d = l.dividerFor(.{ .split = ni }) orelse return;
            const span = (if (d.dir == .h) d.bounds.w else d.bounds.h) - s.tuning.gap;
            const sign: f32 = if (side.first()) -1 else 1;
            const sp = &s.tree.nodes[ni].split;
            const lo = s.tuning.minShare(span);
            sp.ratio = std.math.clamp(sp.ratio + sign * s.tuning.resize_step / span, lo, 1 - lo);
        }

        /// Opens or closes a dock. Opening focuses it; closing the focused one returns focus to the last tile.
        pub fn toggleDock(s: *Self, d: Dock) void {
            const slot = &s.docks.slots[@backingInt(d)];
            slot.open = !slot.open;
            if (slot.open) {
                s.setFocus(d.pane());
            } else if (s.focus == d.pane()) s.setFocus(s.last_tile);
        }

        /// Puts `content` in dock `d` and opens it. What it held is replaced.
        pub fn setDock(s: *Self, d: Dock, content: Content) void {
            s.dock_contents[@backingInt(d)] = content;
            s.docks.slots[@backingInt(d)].open = true;
        }

        /// Empties dock `d` and closes it; a focus that was in it goes back to `last_tile`.
        pub fn clearDock(s: *Self, d: Dock) void {
            s.dock_contents[@backingInt(d)] = null;
            s.docks.slots[@backingInt(d)].open = false;
            if (s.focus == d.pane()) s.setFocus(s.last_tile);
        }

        /// Trades what the docks `from` and `to` hold, with whether each is shown:
        /// the content goes where it is sent, and a dock left with
        /// nothing is closed with it. Sizes stay with their edge. Focus follows the content.
        pub fn moveDock(s: *Self, from: Dock, to: Dock) void {
            if (from == to) return;
            const a = &s.docks.slots[@backingInt(from)];
            const b = &s.docks.slots[@backingInt(to)];
            std.mem.swap(?Content, &s.dock_contents[@backingInt(from)], &s.dock_contents[@backingInt(to)]);
            std.mem.swap(bool, &a.open, &b.open);
            if (s.focus == from.pane()) {
                s.setFocus(to.pane());
            } else if (s.focus == to.pane()) s.setFocus(from.pane());
        }

        /// Follows the pointer at `(x, y)` with the divider `d`: a split's ratio,
        /// or the size of the dock beside it.
        pub fn dragDivider(s: *Self, d: Layout.Divider, x: f32, y: f32) void {
            switch (d.target) {
                .split => |ni| {
                    const gap = s.tuning.gap;
                    const span, const at = switch (d.dir) {
                        .h => .{ d.bounds.w - gap, x - d.bounds.x - gap / 2 },
                        .v => .{ d.bounds.h - gap, y - d.bounds.y - gap / 2 },
                    };
                    const lo = s.tuning.minShare(span);
                    s.tree.nodes[ni].split.ratio = std.math.clamp(at / span, lo, 1 - lo);
                },
                .dock => |dock| {
                    const half = s.tuning.dock_gap / 2;
                    const size = switch (dock) {
                        .left => x - d.bounds.x - half,
                        .right => d.bounds.right() - x - half,
                        .bottom => d.bounds.bottom() - y - half,
                    };
                    s.docks.resizeWith(dock, size, d.bounds, s.tuning);
                },
            }
        }

        /// Lands a dragged pane where `drop` says and focuses it.
        pub fn drop(s: *Self, pane: Pane, at: Drop) void {
            if (Dock.of(pane)) |from| {
                if (Dock.of(at.target)) |to| s.moveDock(from, to);
                return;
            }
            s.tree.move(pane, at.target, at.side);
            s.setFocus(pane);
        }
    };
}

// ---- tests: the model alone, no gfx anywhere ----

/// What the tests put in panes.
const Kind = enum { files, editor, preview, log, blank, panel };
const S = State(Kind);

fn start() S {
    return S.initial(.{ .files, .editor, .preview, .log });
}

fn expectTiles(s: *const S, body: Rect, panes: usize) !void {
    const l = s.layout(body);
    const area = body.inset(margin);
    try std.testing.expectEqual(panes, l.nleaves);
    try std.testing.expectEqual(panes - 1, l.ndividers);
    var covered: f32 = 0;
    for (l.leafList()) |leaf| covered += leaf.rect.w * leaf.rect.h;
    for (l.dividerList()) |d| covered += d.rect.w * d.rect.h;
    try std.testing.expectApproxEqAbs(area.w * area.h, covered, 1);
}

/// A standard body rectangle for the tests.
pub const test_body: Rect = .{ .x = 0, .y = 30, .w = 1000, .h = 570 };

test "the leaves and dividers tile the padded body exactly" {
    const s = start();
    try expectTiles(&s, test_body, 4);
}

test "split, close and move keep the tiling whole" {
    var s = start();
    try std.testing.expect(s.tree.split(2, .up, 4));
    try expectTiles(&s, test_body, 5);

    s.tree.move(4, 3, .left);
    try expectTiles(&s, test_body, 5);

    s.tree.move(0, 3, null); // swap
    try expectTiles(&s, test_body, 5);
    try std.testing.expectEqual(@as(Pane, 0), s.layout(test_body).paneAt(900, 560).?.pane);

    try std.testing.expect(s.tree.remove(4) != null);
    try std.testing.expect(s.tree.remove(3) != null);
    try expectTiles(&s, test_body, 3);
}

test "the last pane cannot be removed, and the tree stops growing when full" {
    var s: S = .{ .tree = Tree.init(0) };
    try std.testing.expectEqual(@as(?Pane, null), s.tree.remove(0));
    var i: Pane = 1;
    while (i < max_panes) : (i += 1) try std.testing.expect(s.tree.split(0, .right, i));
    try std.testing.expect(!s.tree.split(0, .right, max_panes));
    try expectTiles(&s, test_body, max_panes);
}

test "the divider of a pane is the nearest split along the axis" {
    const s = start();
    try std.testing.expectEqual(@as(?u8, 0), s.tree.dividerOf(0, .h)); // files: the root
    try std.testing.expectEqual(@as(?u8, null), s.tree.dividerOf(0, .v));
    try std.testing.expectEqual(
        s.tree.parentOf(s.tree.parentOf(s.tree.leafOf(2).?).?),
        s.tree.dividerOf(2, .v),
    );
    try std.testing.expect(s.tree.dividerOf(2, .h).? != 0); // preview | editor, not the root
}

test "the neighbour lies toward the side asked" {
    const s = start();
    const l = s.layout(test_body);
    try std.testing.expectEqual(@as(?Pane, 1), l.neighbour(0, .right));
    try std.testing.expectEqual(@as(?Pane, 3), l.neighbour(1, .down));
    try std.testing.expectEqual(@as(?Pane, null), l.neighbour(0, .left));
}

test "a drop near an edge splits it, the middle swaps" {
    const r: Rect = .{ .x = 0, .y = 0, .w = 100, .h = 100 };
    try std.testing.expectEqual(@as(?Side, .left), dropSide(r, 10, 50));
    try std.testing.expectEqual(@as(?Side, .down), dropSide(r, 50, 90));
    try std.testing.expectEqual(@as(?Side, null), dropSide(r, 50, 50));
}

test "open docks take their edges and the tiles keep the rest" {
    var s = start();
    for (&s.docks.slots) |*slot| slot.open = true;
    try expectTiles(&s, test_body, 7);

    const l = s.layout(test_body);
    try std.testing.expectEqual(@as(?Pane, Dock.left.pane()), l.neighbour(0, .left));
    try std.testing.expectEqual(@as(?Pane, Dock.bottom.pane()), l.neighbour(3, .down));
    try std.testing.expectEqual(@as(?Pane, Dock.right.pane()), l.neighbour(2, .right));
    try std.testing.expectEqual(@as(?Pane, 0), l.neighbour(Dock.left.pane(), .right));
}

test "a dock grows toward the tiles and stays within its bounds" {
    var s = start();
    s.docks.slots[@backingInt(Dock.left)].open = true;
    try std.testing.expectEqual(@as(?f32, 1), Dock.left.growth(.right));
    try std.testing.expectEqual(@as(?f32, -1), Dock.left.growth(.left));
    try std.testing.expectEqual(@as(?f32, null), Dock.left.growth(.up));
    try std.testing.expectEqual(@as(?f32, 1), Dock.bottom.growth(.up));

    const room = test_body.inset(margin);
    s.docks.resize(.left, 5000, room);
    try std.testing.expect(s.docks.get(.left).size <= room.w * max_dock_share);
    s.docks.resize(.left, 1, room);
    try std.testing.expectEqual(min_dock, s.docks.get(.left).size);
}

test "a dock's content moves with whether it is shown; sizes and focus follow the rule" {
    var s = start();
    s.dock_contents[@backingInt(Dock.left)] = .panel;
    s.toggleDock(.left); // open and focused
    const left_size = s.docks.get(.left).size;

    s.moveDock(.left, .right); // into an empty, closed dock: it opens there, the one it left closes
    try std.testing.expectEqual(Kind.panel, s.contentOf(Dock.right.pane()).?);
    try std.testing.expectEqual(@as(?Kind, null), s.contentOf(Dock.left.pane()));
    try std.testing.expect(s.docks.get(.right).open and !s.docks.get(.left).open);
    try std.testing.expectEqual(Dock.right.pane(), s.focus); // focus follows the content
    try std.testing.expectEqual(left_size, s.docks.get(.left).size); // a size stays with its edge

    s.toggleDock(.bottom); // both open now: the move is a swap
    s.dock_contents[@backingInt(Dock.bottom)] = .blank;
    s.moveDock(.right, .bottom);
    try std.testing.expectEqual(Kind.panel, s.contentOf(Dock.bottom.pane()).?);
    try std.testing.expect(s.docks.get(.bottom).open and s.docks.get(.right).open);
    // the blank one it traded with was open

    s.moveDock(.bottom, .bottom); // onto itself: nothing
    try std.testing.expectEqual(Kind.panel, s.contentOf(Dock.bottom.pane()).?);
}

test "a dock is dragged onto a dock and nowhere else; a tile never lands on a dock" {
    var s = start();
    for (&s.docks.slots) |*slot| slot.open = true;
    s.dock_contents[@backingInt(Dock.left)] = .panel;
    const l = s.layout(test_body);
    const left = l.rectOf(Dock.left.pane()).?;
    const right = l.rectOf(Dock.right.pane()).?;
    const left_at = .{ left.x + left.w / 2, left.y + left.h / 2 };
    const right_at = .{ right.x + right.w / 2, right.y + right.h / 2 };

    const d = dropAt(&l, right_at[0], right_at[1], Dock.left.pane()).?;
    try std.testing.expectEqual(Dock.right.pane(), d.target);
    try std.testing.expectEqual(@as(?Side, null), d.side);
    s.drop(Dock.left.pane(), d);
    try std.testing.expectEqual(Kind.panel, s.contentOf(Dock.right.pane()).?);
    try std.testing.expectEqual(@as(?Kind, null), s.contentOf(Dock.left.pane()));

    try std.testing.expectEqual(@as(?Drop, null), dropAt(&l, left_at[0], left_at[1], Dock.left.pane()));
    // onto itself
    const tile = l.rectOf(1).?;
    try std.testing.expectEqual(
        @as(?Drop, null),
        dropAt(&l, tile.x + tile.w / 2, tile.y + tile.h / 2, Dock.left.pane()),
    ); // onto a tile
    try std.testing.expectEqual(@as(?Drop, null), dropAt(&l, left_at[0], left_at[1], 1));
    // a tile onto a dock
}

test "a pane number past the docks is neither a tile nor a dock" {
    try std.testing.expectEqual(@as(?Dock, null), Dock.of(std.math.maxInt(Pane)));
    try std.testing.expectEqual(@as(?Dock, .bottom), Dock.of(Dock.bottom.pane()));
}

test "setContent replaces what a tile or a dock holds, and leaves a closed tile closed" {
    var s = start();
    s.setContent(1, .log);
    try std.testing.expectEqual(@as(?Kind, .log), s.contentOf(1));
    s.setContent(Dock.left.pane(), .panel);
    try std.testing.expectEqual(@as(?Kind, .panel), s.contentOf(Dock.left.pane()));
    s.setContent(5, .log); // no such tile
    try std.testing.expectEqual(@as(?Kind, null), s.contentOf(5));
}

test "setDock fills and opens a dock; clearDock empties and closes it, and focus goes back to the last tile" {
    var s = start();
    try std.testing.expectEqual(@as(?Kind, null), s.contentOf(Dock.right.pane()));
    s.setDock(.right, .panel);
    try std.testing.expectEqual(@as(?Kind, .panel), s.contentOf(Dock.right.pane()));
    try std.testing.expect(s.docks.get(.right).open);
    try std.testing.expectEqual(@as(?Kind, null), s.contentOf(Dock.left.pane())); // another dock holds nothing

    s.last_tile = 2;
    s.setFocus(Dock.right.pane());
    s.clearDock(.right);
    try std.testing.expectEqual(@as(?Kind, null), s.contentOf(Dock.right.pane()));
    try std.testing.expect(!s.docks.get(.right).open);
    try std.testing.expectEqual(@as(Pane, 2), s.focus);
}

// ---- the transitions the key handler triggers, tested on their own ----

test "splitting opens a pane with the content given beside the focus and focuses it; closing returns to its sibling" {
    var s = start();
    s.setFocus(1);
    s.splitFocused(.right, .blank);
    try std.testing.expectEqual(@as(usize, 5), s.tree.count());
    try std.testing.expect(s.focus != 1);
    try std.testing.expectEqual(@as(?Kind, .blank), s.contents[s.focus]);
    s.closeFocused();
    try std.testing.expectEqual(@as(usize, 4), s.tree.count());
}

test "docks never split or close" {
    var s = start();
    s.toggleDock(.left);
    try std.testing.expectEqual(Dock.left.pane(), s.focus);
    s.splitFocused(.right, .blank);
    s.closeFocused();
    try std.testing.expectEqual(@as(usize, 4), s.tree.count());
    s.toggleDock(.left); // closing the focused dock returns focus to the last tile
    try std.testing.expectEqual(@as(Pane, 1), s.focus);
}

test "a resize chord moves the nearest divider toward the side asked" {
    var s = start();
    s.setFocus(0); // files: the root split's left child, ratio 0.22
    const before = s.tree.nodes[0].split.ratio;
    s.resizeFocused(&s.layout(test_body), .right);
    try std.testing.expect(s.tree.nodes[0].split.ratio > before);
}

test "a detached pane leaves the tiles and attach puts it back as a tile" {
    var s = start();
    const before = s.tree.count();
    s.setFocus(2); // preview
    try std.testing.expectEqual(Kind.preview, s.detachFocused().?);
    try std.testing.expectEqual(before - 1, s.tree.count());
    try std.testing.expect(s.tree.leafOf(2) == null);
    s.attach(.preview);
    try std.testing.expectEqual(before, s.tree.count());
    try std.testing.expectEqual(Kind.preview, s.contentOf(s.focus).?);
    // a dock never detaches
    s.setFocus(Dock.left.pane());
    try std.testing.expect(s.detachFocused() == null);
}

// ---- the tuning: the same model, with the numbers the app chose ----

test "the gap is the margin and divider width; the panes still tile the area" {
    var s = start();
    s.tuning.gap = 20;
    const l = s.layout(test_body);
    const area = test_body.inset(20);
    var covered: f32 = 0;
    for (l.leafList()) |leaf| covered += leaf.rect.w * leaf.rect.h;
    for (l.dividerList()) |d| {
        covered += d.rect.w * d.rect.h;
        try std.testing.expect(@min(d.rect.w, d.rect.h) == 20); // as wide as the gap
    }
    try std.testing.expectApproxEqAbs(area.w * area.h, covered, 1);
    const files = l.rectOf(0).?;
    try std.testing.expectEqual(area.x, files.x); // the margin
    try std.testing.expectEqual(area.y, files.y);
    // the default is the constant
    var d: S = start();
    try std.testing.expectEqual(test_body.inset(margin).x, d.layout(test_body).rectOf(0).?.x);
    d.tuning.gap = 0;
    try std.testing.expectEqual(test_body.x, d.layout(test_body).rectOf(0).?.x);
}

test "a dock's gap is its own: it is not the gap between panes" {
    var s = start();
    s.docks.slots[@backingInt(Dock.left)].open = true;
    s.tuning.gap = 12;
    s.tuning.dock_gap = 2;
    const l = s.layout(test_body);
    const dock_div = l.dividerFor(.{ .dock = .left }).?;
    try std.testing.expectEqual(@as(f32, 2), dock_div.rect.w);
    const split_div = l.dividerFor(.{ .split = 0 }).?;
    try std.testing.expectEqual(@as(f32, 12), split_div.rect.w);
}

test "min_pane keeps both sides of a split that many pixels wide when a divider is dragged" {
    var s = start();
    s.tuning.min_pane = 200;
    const l = s.layout(test_body);
    const d = l.dividerFor(.{ .split = 0 }).?;
    s.dragDivider(d, d.bounds.x - 500, 0); // far to the left
    const left = s.layout(test_body).rectOf(0).?;
    try std.testing.expect(left.w >= 200 - 1e-3);
    s.dragDivider(d, d.bounds.right() + 500, 0); // far to the right
    const right_side = s.layout(test_body).rectOf(1).?; // the editor's column is inside the right child
    _ = right_side;
    const root = s.tree.nodes[0].split;
    try std.testing.expect((1 - root.ratio) * (d.bounds.w - s.tuning.gap) >= 200 - 1e-3);
    // without it, only the share limits
    var plain = start();
    plain.dragDivider(d, d.bounds.x - 500, 0);
    try std.testing.expectEqual(min_ratio, plain.tree.nodes[0].split.ratio);
}

test "minShare is the larger of the share and the pixels, never past half" {
    const t: Tuning = .{ .min_ratio = 0.1, .min_pane = 100 };
    try std.testing.expectEqual(@as(f32, 0.1), t.minShare(2000)); // 100px is 5%
    try std.testing.expectEqual(@as(f32, 0.25), t.minShare(400));
    try std.testing.expectEqual(@as(f32, 0.5), t.minShare(100)); // a pane cannot ask for more than half
    try std.testing.expectEqual(@as(f32, 0.1), t.minShare(0));
}

test "resize_step is how far a chord moves a divider" {
    var a = start();
    var b = start();
    b.tuning.resize_step = 96;
    a.setFocus(0);
    b.setFocus(0);
    const ra = a.tree.nodes[0].split.ratio;
    a.resizeFocused(&a.layout(test_body), .right);
    b.resizeFocused(&b.layout(test_body), .right);
    const da = a.tree.nodes[0].split.ratio - ra;
    const db = b.tree.nodes[0].split.ratio - ra;
    try std.testing.expect(da > 0 and db > da * 3.9 and db < da * 4.1); // 96 is four times 24
}

test "edge_zone is how near an edge a drop splits instead of swapping" {
    const r: Rect = .{ .x = 0, .y = 0, .w = 100, .h = 100 };
    try std.testing.expectEqual(@as(?Side, null), dropSideWith(r, 30, 50, 0.25));
    try std.testing.expectEqual(@as(?Side, .left), dropSideWith(r, 30, 50, 0.4));
    try std.testing.expectEqual(@as(?Side, null), dropSideWith(r, 10, 50, 0.05)); // too thin a zone
    // the layout carries it to `dropAt`
    var s = start();
    const l = s.layout(test_body);
    const preview = l.rectOf(2).?;
    const x = preview.x + preview.w * 0.3;
    const y = preview.y + preview.h / 2;
    try std.testing.expect(dropAt(&l, x, y, 0).?.side == null);
    s.tuning.edge_zone = 0.45;
    const wide = s.layout(test_body);
    try std.testing.expect(dropAt(&wide, x, y, 0).?.side == .left);
}

test "max_dock_share and min_dock bound a dock's size" {
    var s = start();
    s.tuning.max_dock_share = 0.3;
    s.tuning.min_dock = 120;
    const room = test_body.inset(s.tuning.gap);
    s.docks.resizeWith(.left, 5000, room, s.tuning);
    try std.testing.expect(s.docks.get(.left).size <= room.w * 0.3);
    s.docks.resizeWith(.left, 1, room, s.tuning);
    try std.testing.expectEqual(@as(f32, 120), s.docks.get(.left).size);
}
