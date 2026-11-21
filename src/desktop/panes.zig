//! The window editor's panes: `tiles` (the split tree and its pixel layout, the app's own module) holding a `ViewId` per pane, behind `keymap.panes.Backend` so the shared UI (`keymap.Ui`) runs the
//! same pane commands here as in the terminal: the key meanings, the `Alt+W` mode, the chords, and the tree following the core's views are the shared code's;
//! this file is only where a pane is, in pixels. A pane holds the `ViewId`; nothing here knows a buffer.
//!
//! The window has at most `tiles.max_panes` panes (the terminal has 16): the backend says so and the shared UI refuses a split past it.
const std = @import("std");
const gris = @import("gris");
const editor = @import("editor");
const keymap = @import("keymap");

const tiles = @import("tiles");
const State = tiles.State(editor.ViewId);
const Dir = keymap.panes.Dir;
const Error = keymap.panes.Error;

pub const Tiles = struct {
    state: State,
    /// The room the panes are laid out in (the window without its own chrome), set by the host each frame (`setBody`).
    body: gris.Rect,

    /// One pane, showing `first`, in `body`.
    pub fn init(first: editor.ViewId, body: gris.Rect, tuning: tiles.Tuning) Tiles {
        var s: State = .{ .tree = tiles.Tree.init(0), .tuning = tuning, .focus = 0, .last_tile = 0 };
        s.contents[0] = first;
        return .{ .state = s, .body = body };
    }

    pub fn setBody(t: *Tiles, body: gris.Rect) void {
        t.body = body;
    }

    /// The layout of every pane for the current body: pure, so a frame and an operation agree.
    pub fn layout(t: *const Tiles) tiles.Layout {
        return t.state.layout(t.body);
    }

    pub fn paneOf(t: *const Tiles, view: editor.ViewId) ?tiles.Pane {
        for (t.state.contents, 0..) |c, i| if (c) |v| {
            if (v == view and t.state.tree.leafOf(@intCast(i)) != null) return @intCast(i);
        };
        return null;
    }

    pub fn viewOf(t: *const Tiles, pane: tiles.Pane) ?editor.ViewId {
        return t.state.contentOf(pane);
    }

    /// The focus follows the core's (the focused view owns the keyboard): tiles keeps one for its own edits.
    pub fn follow(t: *Tiles, focused: editor.ViewId) void {
        if (t.paneOf(focused)) |p| t.state.setFocus(p);
    }

    pub fn backend(t: *Tiles) keymap.panes.Backend {
        return .{ .ctx = t, .vt = &vtable };
    }

    fn of(ctx: *anyopaque) *Tiles {
        return @ptrCast(@alignCast(ctx));
    }

    fn side(dir: Dir) tiles.Side {
        return switch (dir) {
            .left => .left,
            .right => .right,
            .up => .up,
            .down => .down,
        };
    }

    fn limit(ctx: *anyopaque) usize {
        _ = ctx;
        return tiles.max_panes;
    }

    fn list(ctx: *anyopaque, out: *[keymap.panes.max_panes]editor.ViewId) []const editor.ViewId {
        const t = of(ctx);
        const l = t.layout();
        var n: usize = 0;
        for (l.leafList()) |leaf| {
            const v = t.viewOf(leaf.pane) orelse continue;
            if (n >= out.len) break;
            out[n] = v;
            n += 1;
        }
        return out[0..n];
    }

    fn split(ctx: *anyopaque, target: editor.ViewId, dir: Dir, new: editor.ViewId) Error!void {
        const t = of(ctx);
        const at = t.paneOf(target) orelse return error.UnknownView;
        if (t.paneOf(new) != null) return error.DuplicateView;
        if (t.state.tree.count() >= tiles.max_panes) return error.TooManyPanes;
        const pane = t.state.newPane(new) orelse return error.TooManyPanes;
        if (!t.state.tree.split(at, side(dir), pane)) {
            t.state.contents[pane] = null;
            return error.TooManyPanes;
        }
    }

    fn close(ctx: *anyopaque, view: editor.ViewId) Error!void {
        const t = of(ctx);
        const pane = t.paneOf(view) orelse return error.UnknownView;
        const heir = t.state.tree.remove(pane) orelse return error.LastPane;
        t.state.contents[pane] = null;
        if (t.state.focus == pane) t.state.setFocus(heir);
        if (t.state.last_tile == pane) t.state.last_tile = heir;
    }

    fn neighbour(ctx: *anyopaque, view: editor.ViewId, dir: Dir) ?editor.ViewId {
        const t = of(ctx);
        const pane = t.paneOf(view) orelse return null;
        const l = t.layout();
        const next = l.neighbour(pane, side(dir)) orelse return null;
        return t.viewOf(next);
    }

    fn exchange(ctx: *anyopaque, view: editor.ViewId, dir: Dir) bool {
        const t = of(ctx);
        const pane = t.paneOf(view) orelse return false;
        const l = t.layout();
        const next = l.neighbour(pane, side(dir)) orelse return false;
        t.state.tree.swap(pane, next);
        return true;
    }

    /// The split whose divider is the edge of `pane` on side `dir`: the nearest ancestor along that axis that has the pane on the side away from `dir` (the first
    /// half for right and down, the second for left and up).
    fn edgeOf(t: *const Tiles, pane: tiles.Pane, dir: Dir) ?u8 {
        const tree = &t.state.tree;
        var ni = tree.leafOf(pane) orelse return null;
        const axis = side(dir).dir();
        while (tree.parentOf(ni)) |pi| : (ni = pi) {
            const sp = tree.nodes[pi].split;
            if (sp.dir != axis) continue;
            const in_first = sp.a == ni;
            if (in_first == !side(dir).first()) return pi;
        }
        return null;
    }

    fn resize(ctx: *anyopaque, view: editor.ViewId, dir: Dir, grow: bool) bool {
        const t = of(ctx);
        const pane = t.paneOf(view) orelse return false;
        const ni = t.edgeOf(pane, dir) orelse return false;
        const l = t.layout();
        const d = l.dividerFor(.{ .split = ni }) orelse return false;
        const step = t.state.tuning.resize_step * (if (grow) @as(f32, 1) else -1);
        const c = d.rect.center();
        // outward moves the divider toward `dir`: right and down are positive
        const toward: f32 = if (side(dir) == .right or side(dir) == .down) step else -step;
        switch (d.dir) {
            .h => t.state.dragDivider(d, c.x + toward, c.y),
            .v => t.state.dragDivider(d, c.x, c.y + toward),
        }
        return true;
    }

    const vtable: keymap.panes.Backend.VTable = .{
        .limit = limit,
        .list = list,
        .split = split,
        .close = close,
        .neighbour = neighbour,
        .exchange = exchange,
        .resize = resize,
    };
};

fn vw(n: u32) editor.ViewId {
    return @fromBackingInt(@intCast(n));
}

const test_body: gris.Rect = .{ .x = 0, .y = 0, .w = 1000, .h = 600 };

fn rectOf(t: *const Tiles, view: editor.ViewId) gris.Rect {
    const l = t.layout();
    return l.rectOf(t.paneOf(view).?).?;
}

test "a pane per view: split, list in the tree's order, close, and the limit of the tiles" {
    var t = Tiles.init(vw(1), test_body, .{});
    const b = t.backend();
    try std.testing.expectEqual(@as(usize, tiles.max_panes), b.limit());
    try std.testing.expectEqual(@as(usize, 1), b.count());
    try b.split(vw(1), .right, vw(2));
    try b.split(vw(2), .down, vw(3));
    try std.testing.expectEqual(@as(usize, 3), b.count());
    try std.testing.expect(b.contains(vw(3)));
    try std.testing.expect(rectOf(&t, vw(2)).x > rectOf(&t, vw(1)).x); // on its right
    try std.testing.expect(rectOf(&t, vw(3)).y > rectOf(&t, vw(2)).y); // under it
    try std.testing.expectError(error.UnknownView, b.split(vw(9), .right, vw(4)));
    try std.testing.expectError(error.DuplicateView, b.split(vw(1), .right, vw(2)));
    try b.close(vw(2));
    try std.testing.expectEqual(@as(usize, 2), b.count());
    try std.testing.expect(!b.contains(vw(2)));
    try b.close(vw(3));
    try std.testing.expectError(error.LastPane, b.close(vw(1)));
    try std.testing.expectError(error.UnknownView, b.close(vw(3)));
}

test "the tiles' own limit stops a split, and nothing changes" {
    var t = Tiles.init(vw(0), test_body, .{});
    const b = t.backend();
    var n: u32 = 1;
    while (b.count() < b.limit()) : (n += 1) try b.split(vw(0), .right, vw(n));
    try std.testing.expectError(error.TooManyPanes, b.split(vw(0), .down, vw(100)));
    try std.testing.expectEqual(b.limit(), b.count());
    try std.testing.expect(!b.contains(vw(100)));
}

test "neighbour and exchange go by the pixel layout" {
    var t = Tiles.init(vw(1), test_body, .{});
    const b = t.backend();
    try b.split(vw(1), .right, vw(2));
    try b.split(vw(2), .down, vw(3)); // 1 | (2 over 3)
    try std.testing.expectEqual(@as(?editor.ViewId, vw(1)), b.neighbour(vw(2), .left));
    try std.testing.expectEqual(@as(?editor.ViewId, vw(3)), b.neighbour(vw(2), .down));
    try std.testing.expectEqual(@as(?editor.ViewId, vw(2)), b.neighbour(vw(3), .up));
    try std.testing.expectEqual(@as(?editor.ViewId, null), b.neighbour(vw(1), .left));
    try std.testing.expectEqual(@as(?editor.ViewId, null), b.neighbour(vw(3), .right));
    try std.testing.expect(b.exchange(vw(2), .down)); // 2 goes down, 3 comes up
    try std.testing.expect(rectOf(&t, vw(3)).y < rectOf(&t, vw(2)).y);
    try std.testing.expect(!b.exchange(vw(1), .left));
}

test "resize moves the edge on the side asked: outward grows, and a pane at the border has none" {
    var t = Tiles.init(vw(1), test_body, .{});
    const b = t.backend();
    try b.split(vw(1), .right, vw(2));
    const first_w = rectOf(&t, vw(1)).w;
    try std.testing.expect(b.resize(vw(1), .right, true)); // the divider on its right moves right: it grows
    try std.testing.expect(rectOf(&t, vw(1)).w > first_w);
    try std.testing.expect(b.resize(vw(1), .right, false)); // inward: back
    try std.testing.expectApproxEqAbs(first_w, rectOf(&t, vw(1)).w, 0.01);
    try std.testing.expect(!b.resize(vw(1), .left, true)); // the window's border
    try std.testing.expect(!b.resize(vw(1), .up, true)); // no split above
    try std.testing.expect(b.resize(vw(2), .left, true)); // 2's left edge is the same divider: 2 grows, 1 shrinks
    try std.testing.expect(rectOf(&t, vw(1)).w < first_w);
    try std.testing.expect(!b.resize(vw(9), .left, true));
}

test "the tree follows the core's focus, and a closed pane gives its focus to its heir" {
    var t = Tiles.init(vw(1), test_body, .{});
    const b = t.backend();
    try b.split(vw(1), .right, vw(2));
    t.follow(vw(2));
    try std.testing.expectEqual(t.paneOf(vw(2)).?, t.state.focus);
    try b.close(vw(2));
    try std.testing.expectEqual(t.paneOf(vw(1)).?, t.state.focus);
}
