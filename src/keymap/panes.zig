//! The tree of panes: which view each pane shows, where each is on the screen, which one is next to which, and how they are split, closed, resized and
//! exchanged. Pure geometry and no drawing: both editors use it (the terminal in cells, the window in cells too, or pixels: the unit is the host's), and
//! the core knows nothing of it (`docs/design-views.md`: a pane is the host's, a view is the core's). It holds `ViewId`s, never anything of a buffer.
//!
//! The tree is binary: a leaf is a pane, an inner node puts two subtrees side by side (a row of columns) or one above the other, with a fixed gap between
//! them (the seam, where a host draws a border) and a ratio in thousandths of what is left of the extent. There is always one pane.
const std = @import("std");
const editor = @import("editor");

/// The most panes at once. Every pane is a view with its own state in the core and a snapshot to build each frame; more than this is not a layout anyone reads.
pub const max_panes = 16;

pub const Dir = enum { left, right, up, down };

pub const Rect = struct { x: u32 = 0, y: u32 = 0, w: u32 = 0, h: u32 = 0 };

pub const Placed = struct { view: editor.ViewId, rect: Rect };

/// One seam: the gap between the two halves of a split, as a handle that stays good until the tree changes shape (a split or a close).
pub const Seam = enum(usize) { _ };

/// A dock: an area against one edge of the window, outside the tree of panes, empty until something is put in it (`docs/ROADMAP.md`, "Next, before the debug pane:
/// docks"). The left and right docks take the whole height, the bottom one the width between them. The same three as `tiles.Dock` (the window's pixel model).
pub const Dock = enum {
    left,
    right,
    bottom,

    pub const all = [_]Dock{ .left, .right, .bottom };

    pub fn index(d: Dock) usize {
        return @backingInt(d);
    }
};

/// A placement a pane can be moved to (`Alt+W m`), the ones a drag offers: on a side of the pane `target`, or, `side` null, in its place
/// (they trade). `rect` is what is shown as the suggestion, in the host's units. `target` is the host's own key for a pane.
pub const Spot = struct { target: u32, side: ?Dir, rect: Rect };

/// Five placements on each other pane.
pub const max_spots = max_panes * 5;

/// The half of `r` on `side`; all of it for null (a trade). What a placement is shown as.
pub fn spotRect(r: Rect, side: ?Dir) Rect {
    const s = side orelse return r;
    return switch (s) {
        .left => .{ .x = r.x, .y = r.y, .w = r.w / 2, .h = r.h },
        .right => .{ .x = r.x + r.w - r.w / 2, .y = r.y, .w = r.w / 2, .h = r.h },
        .up => .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h / 2 },
        .down => .{ .x = r.x, .y = r.y + r.h - r.h / 2, .w = r.w, .h = r.h / 2 },
    };
}

/// The placement an arrow goes to: of those whose middle lies in direction `dir` from the middle of `from`, the nearest, with distance
/// across the direction counting twice (so that straight ahead wins). `from` is the pane being moved before anything is chosen, and the
/// chosen placement's rectangle after. Null when nothing lies that way. Ties go to the first in `spots`.
pub fn nextSpot(spots: []const Spot, from: Rect, dir: Dir) ?usize {
    const from_x: i64 = @as(i64, from.x) + @divTrunc(@as(i64, from.w), 2);
    const from_y: i64 = @as(i64, from.y) + @divTrunc(@as(i64, from.h), 2);
    var best: ?usize = null;
    var best_score: i64 = 0;
    for (spots, 0..) |spot, i| {
        const x: i64 = @as(i64, spot.rect.x) + @divTrunc(@as(i64, spot.rect.w), 2);
        const y: i64 = @as(i64, spot.rect.y) + @divTrunc(@as(i64, spot.rect.h), 2);
        const dx = x - from_x;
        const dy = y - from_y;
        const along: i64, const across: i64 = switch (dir) {
            .left => .{ -dx, @intCast(@abs(dy)) },
            .right => .{ dx, @intCast(@abs(dy)) },
            .up => .{ -dy, @intCast(@abs(dx)) },
            .down => .{ dy, @intCast(@abs(dx)) },
        };
        if (along <= 0) continue; // not that way
        const score = along + 2 * across; // straight ahead wins over sideways
        if (best == null or score < best_score) {
            best = i;
            best_score = score;
        }
    }
    return best;
}

/// The smallest a dock gets in the terminal's cells (columns for the sides, rows for the bottom one): a dock smaller than this has no room for its title.
pub const dock_min: u32 = 6;
/// A dock's first size in cells: columns for the left and the right dock, rows for the bottom one.
pub const dock_default: [3]u32 = .{ 28, 32, 10 };
/// The most of the room (in thousandths) a dock may take: the panes always keep the rest.
pub const dock_max_share: u32 = 600;

/// How big a dock is cut when it wants `want` cells from a room `extent` cells long: at least `dock_min`, at most its share of the room less the gap;
/// 0 when even the smallest does not fit (an area too small for a dock gives none, never a negative size or a panic).
fn dockFit(want: u32, extent: u32, gap: u32) u32 {
    if (extent == 0) return 0;
    const share: u64 = @as(u64, extent) * dock_max_share / 1000;
    const max: u32 = @intCast(@min(share, std.math.maxInt(u32)));
    const limit = max -| gap; // what is left is the panes'
    if (limit < dock_min) return 0;
    return std.math.clamp(want, dock_min, limit);
}

/// The terminal's docks: which are open, how big (cells) and which holds the focus. Pure data and geometry; the window's docks are `tiles.Docks` in pixels, behind the same
/// `Backend.DockVTable`.
pub const DockState = struct {
    open: [3]bool = @splat(false),
    size: [3]u32 = dock_default,
    /// The dock that has the focus; the core's focused view stays what it was (the focus returns to it when the dock closes or the focus leaves).
    focus: ?Dock = null,

    /// Where the open docks and what is left for the panes are, for a window of `area` with `gap` cells between a dock and what is beside it. The left dock is cut
    /// first, then the right, then the bottom one from what remains (so the bottom dock lies between the side ones). A size is kept between `dock_min` and
    /// `dock_max_share` of the room it is cut from, less the gap; an area too small for that gives a dock of size 0 and never a negative size or a panic.
    pub fn room(s: *const DockState, area: Rect, gap: u32) Room {
        var out: Room = .{ .panes = area };
        // What is left of the area: the left and right docks cut from its sides, the bottom one from its foot.
        var remaining = area;
        for (Dock.all) |d| {
            const i = d.index();
            if (!s.open[i]) continue;
            const extent: u32 = if (d == .bottom) remaining.h else remaining.w;
            const size = dockFit(s.size[i], extent, gap);
            switch (d) {
                .left => {
                    out.docks[i] = .{ .x = remaining.x, .y = remaining.y, .w = size, .h = remaining.h };
                    if (size > 0) {
                        const take = size +| gap;
                        remaining.x +|= take;
                        remaining.w -|= take;
                    }
                },
                .right => {
                    out.docks[i] = .{ .x = remaining.x + remaining.w - size, .y = remaining.y, .w = size, .h = remaining.h };
                    if (size > 0) {
                        const take = size +| gap;
                        remaining.w -|= take;
                    }
                },
                .bottom => {
                    out.docks[i] = .{ .x = remaining.x, .y = remaining.y + remaining.h - size, .w = remaining.w, .h = size };
                    if (size > 0) {
                        const take = size +| gap;
                        remaining.h -|= take;
                    }
                },
            }
        }
        out.panes = remaining;
        return out;
    }

    pub const Room = struct {
        /// Indexed by `Dock`; null for a dock that is closed.
        docks: [3]?Rect = @splat(null),
        /// What the panes share.
        panes: Rect,
    };
};

/// What the shared UI (`Ui`) needs of a layout, whoever keeps it: the terminal's cell tree (`Layout`, behind the `Ui` itself) or the window's tiles (`src/tiles`, in
/// `src/desktop`). The geometry stays in the layout: `neighbour`, `exchange` and `resize` are asked in terms of directions and views, so a pane means a pixel
/// rectangle to one host and a cell rectangle to the other. A backend holds `ViewId`s, never anything of a buffer.
pub const Backend = struct {
    ctx: *anyopaque,
    vt: *const VTable,
    /// How docks work in this layout; null when it has none (the shared UI then says so and does nothing).
    docks: ?*const DockVTable = null,
    /// Moving a pane by the keyboard (`Alt+W m`); null where the layout cannot.
    mover: ?*const MoverVTable = null,
    /// Panes that show no view (the window's terminals); null where there are none.
    host: ?Host = null,

    /// A pane without a view that can have the focus. As with a dock, the core's focused view stays the file pane it was, so the pane commands
    /// ask here first (`docs/design-terminal.md`). Moving the focus from it, and into it, is `DockVTable.focus_toward`'s.
    pub const MoverVTable = struct {
        /// The key of the pane that has the focus (`focused` is the core's focused view); null when a dock has it.
        source: *const fn (ctx: *anyopaque, focused: editor.ViewId) ?u32,
        /// Where that pane is; null when it is gone.
        rect: *const fn (ctx: *anyopaque, pane: u32) ?Rect,
        /// Every placement of `pane` on the other panes (never on a dock), five each: left, trade, right, up, down.
        spots: *const fn (ctx: *anyopaque, pane: u32, out: []Spot) []Spot,
        /// Moves `pane` there; it keeps the focus. False, and nothing changes, when the pane or the target is gone.
        apply: *const fn (ctx: *anyopaque, pane: u32, spot: Spot) bool,
    };

    pub const Host = struct {
        ctx: *anyopaque,
        vt: *const HostVTable,
    };

    pub const HostVTable = struct {
        /// One of them has the focus.
        focused: *const fn (ctx: *anyopaque) bool,
        /// Ends what the focused one holds and takes its pane out.
        close: *const fn (ctx: *anyopaque) void,
        exchange: *const fn (ctx: *anyopaque, dir: Dir) bool,
        resize: *const fn (ctx: *anyopaque, dir: Dir, grow: bool) bool,
        /// The view whose pane has the focus, null when a terminal or a dock has it: after a focus move the core is told of it.
        view: ?*const fn (ctx: *anyopaque) ?editor.ViewId = null,
    };

    /// What the shared UI needs of docks, whoever keeps them. Geometry stays in the layout, as for panes.
    pub const DockVTable = struct {
        is_open: *const fn (ctx: *anyopaque, d: Dock) bool,
        /// Opens a closed dock (and gives it the focus) or closes an open one (focus that was in it goes back to the panes).
        toggle: *const fn (ctx: *anyopaque, d: Dock) void,
        /// The dock that has the focus, if one has.
        focused: *const fn (ctx: *anyopaque) ?Dock,
        /// Moves the focus one step in `dir` between the panes and the docks: from the focused dock to the dock or the panes that lie that way, or, with the focus in the
        /// panes, from `view`'s pane (which has no neighbouring pane that way) to an open dock beyond its edge. False, and nothing changes, when nothing lies that way.
        focus_toward: *const fn (ctx: *anyopaque, view: editor.ViewId, dir: Dir) bool,
        /// The focused dock's contents go to dock `to` (they trade places with what `to` held, open or not); the focus follows them. False when no dock has the focus or `to` is it.
        send: *const fn (ctx: *anyopaque, to: Dock) bool,
        /// Moves the inner edge of dock `d` by one step of the layout's own size: bigger when `grow`. False when it is closed or already at its limit.
        resize: *const fn (ctx: *anyopaque, d: Dock, grow: bool) bool,
    };

    pub const VTable = struct {
        /// The most panes this layout holds (at most `max_panes`).
        limit: *const fn (ctx: *anyopaque) usize,
        /// The views that have a pane, in the layout's own order: what `Ui.syncPanes` compares with the core's views.
        list: *const fn (ctx: *anyopaque, out: *[max_panes]editor.ViewId) []const editor.ViewId,
        /// A new pane for `new` on the side `dir` says of the pane of `target`. The same errors as `Layout.split`; nothing changes on an error.
        split: *const fn (ctx: *anyopaque, target: editor.ViewId, dir: Dir, new: editor.ViewId) Error!void,
        /// Takes a pane out. `LastPane` for the only one.
        close: *const fn (ctx: *anyopaque, view: editor.ViewId) Error!void,
        /// The pane next to `view`'s on the side `dir` says; null at the window's edge.
        neighbour: *const fn (ctx: *anyopaque, view: editor.ViewId, dir: Dir) ?editor.ViewId,
        /// `view`'s pane trades places with its neighbour on that side; false when there is none.
        exchange: *const fn (ctx: *anyopaque, view: editor.ViewId, dir: Dir) bool,
        /// Moves the edge of `view`'s pane on the side `dir` says by one step of the layout's own size: outward when `grow`, inward otherwise. False when the pane has no
        /// edge there that can move (it is at the window's border).
        resize: *const fn (ctx: *anyopaque, view: editor.ViewId, dir: Dir, grow: bool) bool,
    };

    pub fn limit(b: Backend) usize {
        return b.vt.limit(b.ctx);
    }

    pub fn list(b: Backend, out: *[max_panes]editor.ViewId) []const editor.ViewId {
        return b.vt.list(b.ctx, out);
    }

    pub fn contains(b: Backend, view: editor.ViewId) bool {
        var buf: [max_panes]editor.ViewId = undefined;
        for (b.list(&buf)) |v| if (v == view) return true;
        return false;
    }

    pub fn count(b: Backend) usize {
        var buf: [max_panes]editor.ViewId = undefined;
        return b.list(&buf).len;
    }

    pub fn split(b: Backend, target: editor.ViewId, dir: Dir, new: editor.ViewId) Error!void {
        return b.vt.split(b.ctx, target, dir, new);
    }

    pub fn close(b: Backend, view: editor.ViewId) Error!void {
        return b.vt.close(b.ctx, view);
    }

    pub fn neighbour(b: Backend, view: editor.ViewId, dir: Dir) ?editor.ViewId {
        return b.vt.neighbour(b.ctx, view, dir);
    }

    pub fn exchange(b: Backend, view: editor.ViewId, dir: Dir) bool {
        return b.vt.exchange(b.ctx, view, dir);
    }

    pub fn resize(b: Backend, view: editor.ViewId, dir: Dir, grow: bool) bool {
        return b.vt.resize(b.ctx, view, dir, grow);
    }

    /// The other side.
    pub fn opposite(dir: Dir) Dir {
        return switch (dir) {
            .left => .right,
            .right => .left,
            .up => .down,
            .down => .up,
        };
    }
};

pub const Error = error{ OutOfMemory, UnknownView, DuplicateView, TooManyPanes, LastPane };

pub const Layout = struct {
    gpa: std.mem.Allocator,
    nodes: std.ArrayList(Node) = .empty,
    /// Slots of `nodes` no live node uses: a closed pane leaves two of them behind, and a split fills them again before growing the list.
    free: std.ArrayList(usize) = .empty,
    root: usize = 0,

    const Node = union(enum) {
        leaf: editor.ViewId,
        /// `columns`: `a` is left of `b`; otherwise `a` is above `b`. `ratio` is a's share of the extent without the gap, in thousandths.
        split: struct { columns: bool, a: usize, b: usize, ratio: u16 },
    };

    /// The deepest path has every node of a full tree on it; a slot for each node is always enough.
    const Path = [2 * max_panes]usize;

    /// One pane, showing `first`.
    pub fn init(gpa: std.mem.Allocator, first: editor.ViewId) Error!Layout {
        var l: Layout = .{ .gpa = gpa };
        errdefer l.deinit();
        try l.nodes.append(gpa, .{ .leaf = first });
        l.root = 0;
        return l;
    }

    pub fn deinit(l: *Layout) void {
        l.nodes.deinit(l.gpa);
        l.free.deinit(l.gpa);
    }

    /// How many panes.
    pub fn count(l: *const Layout) usize {
        return l.countFrom(l.root);
    }

    fn countFrom(l: *const Layout, idx: usize) usize {
        if (idx >= l.nodes.items.len) return 0;
        return switch (l.nodes.items[idx]) {
            .leaf => 1,
            .split => |s| l.countFrom(s.a) + l.countFrom(s.b),
        };
    }

    pub fn contains(l: *const Layout, view: editor.ViewId) bool {
        return l.findLeaf(view) != null;
    }

    fn findLeaf(l: *const Layout, view: editor.ViewId) ?usize {
        return l.findFrom(l.root, view);
    }

    fn findFrom(l: *const Layout, idx: usize, view: editor.ViewId) ?usize {
        if (idx >= l.nodes.items.len) return null;
        return switch (l.nodes.items[idx]) {
            .leaf => |v| if (v == view) idx else null,
            .split => |s| l.findFrom(s.a, view) orelse l.findFrom(s.b, view),
        };
    }

    /// The nodes from the root down to `view`'s leaf, into `path`; the depth, or null for an unknown view.
    fn pathTo(l: *const Layout, view: editor.ViewId, path: *Path) ?usize {
        return l.pathFrom(l.root, view, path, 0);
    }

    fn pathFrom(l: *const Layout, idx: usize, view: editor.ViewId, path: *Path, depth: usize) ?usize {
        if (idx >= l.nodes.items.len or depth >= path.len) return null;
        path[depth] = idx;
        return switch (l.nodes.items[idx]) {
            .leaf => |v| if (v == view) depth + 1 else null,
            .split => |s| l.pathFrom(s.a, view, path, depth + 1) orelse l.pathFrom(s.b, view, path, depth + 1),
        };
    }

    /// Puts a new pane showing `new` beside `target`, on the side `dir` says, taking half of its place (a ratio of 500). `UnknownView` when `target` is not
    /// in the layout, `DuplicateView` when `new` is, `TooManyPanes` at `max_panes`; nothing changes on an error.
    pub fn split(l: *Layout, target: editor.ViewId, dir: Dir, new: editor.ViewId) Error!void {
        const at = l.findLeaf(target) orelse return error.UnknownView;
        if (l.contains(new)) return error.DuplicateView;
        if (l.count() >= max_panes) return error.TooManyPanes;
        // The two leaves take free slots when there are some; else room is made first, so nothing below can fail.
        const ready = @min(l.free.items.len, 2);
        if (ready < 2) try l.nodes.ensureUnusedCapacity(l.gpa, 2 - ready);
        var kids: [2]usize = undefined;
        var k: usize = 0;
        while (k < ready) : (k += 1) kids[k] = l.free.pop().?;
        while (k < 2) : (k += 1) {
            kids[k] = l.nodes.items.len;
            l.nodes.appendAssumeCapacity(.{ .leaf = target }); // filled below
        }
        // `left` and `up` put the new pane in `a`, the other sides in `b`.
        const new_first = dir == .left or dir == .up;
        l.nodes.items[kids[0]] = .{ .leaf = if (new_first) new else target };
        l.nodes.items[kids[1]] = .{ .leaf = if (new_first) target else new };
        l.nodes.items[at] = .{ .split = .{
            .columns = dir == .left or dir == .right,
            .a = kids[0],
            .b = kids[1],
            .ratio = 500,
        } };
    }

    /// Takes a pane out: the one it was split from takes its place (the sibling subtree is put where the pair was). `LastPane` for the only pane.
    pub fn close(l: *Layout, view: editor.ViewId) Error!void {
        var path: Path = undefined;
        const depth = l.pathTo(view, &path) orelse return error.UnknownView;
        if (depth < 2) return error.LastPane;
        // The free list must take both slots; asking first keeps the error path from changing anything.
        try l.free.ensureUnusedCapacity(l.gpa, 2);
        const leaf = path[depth - 1];
        const parent = path[depth - 2];
        const s = l.nodes.items[parent].split;
        const sibling = if (s.a == leaf) s.b else s.a;
        if (depth == 2) {
            l.root = sibling;
        } else {
            const grand = path[depth - 3];
            var g = l.nodes.items[grand].split;
            if (g.a == parent) g.a = sibling else g.b = sibling;
            l.nodes.items[grand] = .{ .split = g };
        }
        l.free.appendAssumeCapacity(leaf);
        l.free.appendAssumeCapacity(parent);
    }

    /// Where every pane is, for a window of `area` with `gap` units between panes: in the order of the tree (left to right, top to bottom), into `out`, and
    /// the part of it that was filled. A split's `a` side gets `(extent - gap) * ratio / 1000` rounded down, `b` gets the rest, and `b` starts after `a` and the
    /// gap. Panes never overlap and always lie inside `area`; an area too small for the gaps gives panes of size 0, never a negative size or a panic.
    pub fn place(l: *const Layout, area: Rect, gap: u32, out: *[max_panes]Placed) []Placed {
        var n: usize = 0;
        l.placeFrom(l.root, area, gap, out, &n);
        return out[0..n];
    }

    fn placeFrom(l: *const Layout, idx: usize, r: Rect, gap: u32, out: *[max_panes]Placed, n: *usize) void {
        if (idx >= l.nodes.items.len) return;
        switch (l.nodes.items[idx]) {
            .leaf => |view| {
                if (n.* < out.len) {
                    out[n.*] = .{ .view = view, .rect = r };
                    n.* += 1;
                }
            },
            .split => |s| {
                const h = halves(r, gap, s.columns, s.ratio);
                l.placeFrom(s.a, h.a, gap, out, n);
                l.placeFrom(s.b, h.b, gap, out, n);
            },
        }
    }

    /// The two halves of a split of `r`, and the gap between them: the one arithmetic `place`, `seamAt` and `dragSeam` share.
    const Halves = struct {
        a: Rect,
        b: Rect,
        /// The first cell of the gap along the split's axis, and how many cells of it fit.
        gap_at: u32,
        gap_len: u32,
        /// The split's whole extent on the other axis, which the gap spans.
        across_at: u32,
        across_len: u32,
    };

    fn halves(r: Rect, gap: u32, columns: bool, ratio: u16) Halves {
        const extent: u32 = if (columns) r.w else r.h;
        const room: u32 = extent -| gap; // the gap may not fit at all
        const a_len: u32 = @intCast(@min(@as(u64, room) * ratio / 1000, @as(u64, extent)));
        // `b` starts after `a` and the gap, but never outside the area (when the gap does not fit, `b` is empty).
        const b_start: u32 = @intCast(@min(@as(u64, a_len) + gap, @as(u64, extent)));
        const b_len: u32 = extent - b_start;
        if (columns) {
            return .{
                .a = .{ .x = r.x, .y = r.y, .w = a_len, .h = r.h },
                .b = .{ .x = r.x +| b_start, .y = r.y, .w = b_len, .h = r.h },
                .gap_at = r.x +| a_len,
                .gap_len = b_start - a_len,
                .across_at = r.y,
                .across_len = r.h,
            };
        }
        return .{
            .a = .{ .x = r.x, .y = r.y, .w = r.w, .h = a_len },
            .b = .{ .x = r.x, .y = r.y +| b_start, .w = r.w, .h = b_len },
            .gap_at = r.y +| a_len,
            .gap_len = b_start - a_len,
            .across_at = r.x,
            .across_len = r.w,
        };
    }

    /// The pane next to `from` on the side `dir` says: among the panes that start beyond its edge on that side and share some of its extent along the other
    /// axis, the nearest; the one that holds the middle of `from`'s side if there is such a pane, else the one that shares most of it. Null at the edge of the
    /// window and for an unknown view.
    pub fn neighbour(l: *const Layout, from: editor.ViewId, dir: Dir, area: Rect, gap: u32) ?editor.ViewId {
        var buf: [max_panes]Placed = undefined;
        const placed = l.place(area, gap, &buf);
        var here: ?Rect = null;
        for (placed) |p| if (p.view == from) {
            here = p.rect;
        };
        const f = here orelse return null;
        // The coordinate of the middle of the side asked: what a pane across the seam should hold to be the natural choice.
        const mid: u32 = switch (dir) {
            .left, .right => f.y +| f.h / 2,
            .up, .down => f.x +| f.w / 2,
        };
        var best: ?editor.ViewId = null;
        var best_dist: u32 = 0;
        var best_mid = false;
        var best_share: u32 = 0;
        for (placed) |p| {
            if (p.view == from) continue;
            const pr = p.rect;
            var dist: u32 = undefined;
            var share: u32 = undefined;
            var holds_mid: bool = undefined;
            switch (dir) {
                .left => {
                    const edge = pr.x +| pr.w;
                    if (edge > f.x) continue;
                    dist = f.x - edge;
                    share = overlap(f.y, f.h, pr.y, pr.h);
                    holds_mid = mid >= pr.y and mid < pr.y +| pr.h;
                },
                .right => {
                    const edge = f.x +| f.w;
                    if (pr.x < edge) continue;
                    dist = pr.x - edge;
                    share = overlap(f.y, f.h, pr.y, pr.h);
                    holds_mid = mid >= pr.y and mid < pr.y +| pr.h;
                },
                .up => {
                    const edge = pr.y +| pr.h;
                    if (edge > f.y) continue;
                    dist = f.y - edge;
                    share = overlap(f.x, f.w, pr.x, pr.w);
                    holds_mid = mid >= pr.x and mid < pr.x +| pr.w;
                },
                .down => {
                    const edge = f.y +| f.h;
                    if (pr.y < edge) continue;
                    dist = pr.y - edge;
                    share = overlap(f.x, f.w, pr.x, pr.w);
                    holds_mid = mid >= pr.x and mid < pr.x +| pr.w;
                },
            }
            if (share == 0) continue; // it only touches a corner: not next to `from`
            const better = if (best == null)
                true
            else if (dist != best_dist)
                dist < best_dist
            else if (holds_mid != best_mid)
                holds_mid
            else
                share > best_share;
            if (better) {
                best = p.view;
                best_dist = dist;
                best_mid = holds_mid;
                best_share = share;
            }
        }
        return best;
    }

    /// How much of two spans on the same axis is shared.
    fn overlap(a_start: u32, a_len: u32, b_start: u32, b_len: u32) u32 {
        const start = @max(a_start, b_start);
        const end = @min(a_start +| a_len, b_start +| b_len);
        return if (end > start) end - start else 0;
    }

    /// Moves the edge of `view`'s pane on the side `dir` says by `delta` thousandths of the split that edge belongs to (positive: the pane grows that way,
    /// negative: it shrinks), keeping both sides at least 50 thousandths. False, and nothing changes, when the pane has no split on that side (it is at
    /// the border of the window) and for an unknown view.
    pub fn resize(l: *Layout, view: editor.ViewId, dir: Dir, delta: i32) bool {
        var path: Path = undefined;
        const depth = l.pathTo(view, &path) orelse return false;
        var child = path[depth - 1];
        var i = depth - 1;
        while (i > 0) : (i -= 1) {
            const parent = path[i - 1];
            const s = switch (l.nodes.items[parent]) {
                .split => |sp| sp,
                .leaf => continue, // an inner node is never a leaf
            };
            const columns = dir == .left or dir == .right;
            // `right` and `down` grow when the seam moves away from the pane's start: it is the `a` side of the split.
            const is_a = dir == .right or dir == .down;
            if (s.columns == columns and (if (is_a) s.a == child else s.b == child)) {
                const grown: i64 = if (is_a) @as(i64, s.ratio) + delta else @as(i64, s.ratio) - delta;
                const ratio: u16 = @intCast(@max(50, @min(950, grown)));
                var ns = s;
                ns.ratio = ratio;
                l.nodes.items[parent] = .{ .split = ns };
                return true;
            }
            child = parent;
        }
        return false;
    }

    /// Exchanges the pane with its `neighbour` on the side `dir` says: the two views trade places, and the shape of the layout stays. False when there is none.
    /// Moves `view`'s pane to the `side` of `target`'s, or, `side` null, trades the two. The pane count stays. `UnknownView` for a view
    /// without a pane, and nothing changes; moving onto itself does nothing.
    pub fn move(l: *Layout, view: editor.ViewId, target: editor.ViewId, side: ?Dir) Error!void {
        if (view == target) return; // onto itself: nothing
        const from = l.findLeaf(view) orelse return error.UnknownView;
        if (l.findLeaf(target) == null) return error.UnknownView;
        if (side) |s| {
            // The two are there, so `view` is not the only pane: the close leaves the target, and the split fills its half with `view`.
            try l.close(view);
            try l.split(target, s, view);
        } else {
            const a = from;
            const b = l.findLeaf(target).?;
            const va = l.nodes.items[a].leaf;
            const vb = l.nodes.items[b].leaf;
            l.nodes.items[a] = .{ .leaf = vb };
            l.nodes.items[b] = .{ .leaf = va };
        }
    }

    pub fn exchange(l: *Layout, view: editor.ViewId, dir: Dir, area: Rect, gap: u32) bool {
        const other = l.neighbour(view, dir, area, gap) orelse return false;
        const a = l.findLeaf(view) orelse return false;
        const b = l.findLeaf(other) orelse return false;
        const va = l.nodes.items[a].leaf;
        const vb = l.nodes.items[b].leaf;
        l.nodes.items[a] = .{ .leaf = vb };
        l.nodes.items[b] = .{ .leaf = va };
        return true;
    }

    /// The seam under (`x`, `y`), if that point is a gap cell between the two halves of a split (not inside a pane, not outside `area`).
    pub fn seamAt(l: *const Layout, area: Rect, gap: u32, x: u32, y: u32) ?Seam {
        if (x < area.x or y < area.y or x - area.x >= area.w or y - area.y >= area.h) return null;
        return l.seamFrom(l.root, area, gap, x, y);
    }

    fn seamFrom(l: *const Layout, idx: usize, r: Rect, gap: u32, x: u32, y: u32) ?Seam {
        if (idx >= l.nodes.items.len) return null;
        const s = switch (l.nodes.items[idx]) {
            .leaf => return null,
            .split => |sp| sp,
        };
        const h = halves(r, gap, s.columns, s.ratio);
        const along: u32 = if (s.columns) x else y;
        const across: u32 = if (s.columns) y else x;
        if (along >= h.gap_at and along - h.gap_at < h.gap_len and across >= h.across_at and across - h.across_at < h.across_len)
            return @fromBackingInt(@intCast(idx));
        return l.seamFrom(s.a, h.a, gap, x, y) orelse l.seamFrom(s.b, h.b, gap, x, y);
    }

    /// Moves a seam to (`x`, `y`): the split's ratio becomes the share of its room that the point is from the split's origin along its axis, rounded up (so the
    /// first half is `x - origin` cells wide when it can be), clamped to 50..950 thousandths. A seam that is not (or no longer) a split does nothing.
    pub fn dragSeam(l: *Layout, seam: Seam, area: Rect, gap: u32, x: u32, y: u32) void {
        const idx: usize = @backingInt(seam);
        if (idx >= l.nodes.items.len) return;
        const s = switch (l.nodes.items[idx]) {
            .leaf => return,
            .split => |sp| sp,
        };
        var rect: ?Rect = null;
        l.findSplitRect(l.root, area, gap, idx, &rect);
        const r = rect orelse return;
        const extent: u32 = if (s.columns) r.w else r.h;
        const room: u32 = extent -| gap; // the same room `halves` uses
        if (room == 0) return; // nothing to share: no division by zero
        const pos: u32 = if (s.columns) x else y;
        const origin: u32 = if (s.columns) r.x else r.y;
        const from: u64 = if (pos >= origin) pos - origin else 0;
        const ratio_u64 = (from * 1000 + (room - 1)) / room; // rounded up: `x - origin` cells when it can be
        const ratio: u16 = @intCast(@max(50, @min(950, ratio_u64)));
        var ns = s;
        ns.ratio = ratio;
        l.nodes.items[idx] = .{ .split = ns };
    }

    /// The rectangle of node `want`, computed from `r` the way `place` does.
    fn findSplitRect(l: *const Layout, idx: usize, r: Rect, gap: u32, want: usize, out: *?Rect) void {
        if (out.* != null or idx >= l.nodes.items.len) return;
        if (idx == want) {
            out.* = r;
            return;
        }
        const s = switch (l.nodes.items[idx]) {
            .leaf => return,
            .split => |sp| sp,
        };
        const h = halves(r, gap, s.columns, s.ratio);
        l.findSplitRect(s.a, h.a, gap, want, out);
        l.findSplitRect(s.b, h.b, gap, want, out);
    }
};
