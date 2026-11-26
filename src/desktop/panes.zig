//! The window editor's panes: `tiles` (the split tree and its pixel layout, the app's own module) holding a view or a terminal per pane, behind
//! `keymap.panes.Backend` so the shared UI (`keymap.Ui`) runs the same pane commands here as in the terminal: the key meanings, the `Alt+W` mode,
//! the chords, and the tree following the core's views are the shared code's; this file is only where a pane is, in pixels. A pane holds a
//! `ViewId` or a terminal id; nothing here knows a buffer.
//!
//! The window has at most `tiles.max_panes` panes (the terminal has 16): the backend says so and the shared UI refuses a split past it.
const std = @import("std");
const gris = @import("gris");
const editor = @import("editor");
const keymap = @import("keymap");
const terminals = @import("terminals.zig");

const tiles = @import("tiles");

/// What a tile holds: a view of the core, or one of the window's terminals (`docs/design-terminal.md`).
pub const Content = union(enum) { view: editor.ViewId, term: terminals.Id };
const State = tiles.State(Content);
const Dir = keymap.panes.Dir;
const Error = keymap.panes.Error;

pub const Tiles = struct {
    state: State,
    /// The room the panes are laid out in (the window without its own chrome), set by the host each frame (`setBody`).
    body: gris.Rect,
    /// The core's focused view as it was when the focus last entered a tile: a dock or a terminal keeps the focus while the core's view does not
    /// change (`follow`). `last_tile` cannot serve: it may be a terminal now.
    last_view: editor.ViewId,
    /// Asked before the pane commands close a terminal; null closes it at once.
    guard: ?Guard = null,

    /// `may_close` false: not now, and the window has said why.
    pub const Guard = struct {
        ctx: *anyopaque,
        may_close: *const fn (ctx: *anyopaque, id: terminals.Id) bool,
    };

    /// One pane, showing `first`, in `body`.
    pub fn init(first: editor.ViewId, body: gris.Rect, tuning: tiles.Tuning) Tiles {
        var s: State = .{ .tree = tiles.Tree.init(0), .tuning = tuning, .focus = 0, .last_tile = 0 };
        s.contents[0] = .{ .view = first };
        return .{ .state = s, .body = body, .last_view = first };
    }

    /// A new tile for terminal `id` on side `dir` of the focused tile (the core's focused view's tile when a dock has the focus); it takes the
    /// focus. `TooManyPanes` when the tiles are full, and nothing changes.
    pub fn openTerm(t: *Tiles, dir: Dir, id: terminals.Id) Error!void {
        if (t.paneOfTerm(id) != null) return error.DuplicateView;
        if (t.state.tree.count() >= tiles.max_panes) return error.TooManyPanes;
        // A dock has the focus: the terminal goes beside the tile the focus last came from (the core's focused view's tile).
        const target = if (tiles.Dock.of(t.state.focus) != null)
            t.paneOf(t.last_view) orelse return error.UnknownView
        else
            t.state.focus;
        const pane = t.state.newPane(.{ .term = id }) orelse return error.TooManyPanes;
        if (!t.state.tree.split(target, side(dir), pane)) {
            t.state.contents[pane] = null;
            return error.TooManyPanes;
        }
        t.state.setFocus(pane);
    }

    /// Takes terminal `id`'s tile out. A focus that was on it goes to the tile that takes its room. False when there is no such terminal.
    pub fn closeTerm(t: *Tiles, id: terminals.Id) bool {
        const pane = t.paneOfTerm(id) orelse return false;
        const heir = t.state.tree.remove(pane) orelse return false;
        t.state.contents[pane] = null;
        if (t.state.focus == pane) t.state.setFocus(heir);
        if (t.state.last_tile == pane) t.state.last_tile = heir;
        return true;
    }

    /// The terminal a tile holds; null for a view's tile and for a dock.
    pub fn termOf(t: *const Tiles, pane: tiles.Pane) ?terminals.Id {
        if (tiles.Dock.of(pane) != null) return null;
        const content = t.state.contents[pane] orelse return null;
        return switch (content) {
            .view => null,
            .term => |id| id,
        };
    }

    pub fn paneOfTerm(t: *const Tiles, id: terminals.Id) ?tiles.Pane {
        for (t.state.contents, 0..) |content, i| {
            const term = switch (content orelse continue) {
                .view => continue,
                .term => |term| term,
            };
            if (term == id and t.state.tree.leafOf(@intCast(i)) != null) return @intCast(i);
        }
        return null;
    }

    pub fn focusedTerm(t: *const Tiles) ?terminals.Id {
        return t.termOf(t.state.focus);
    }

    pub fn setBody(t: *Tiles, body: gris.Rect) void {
        t.body = body;
    }

    /// The layout of every pane for the current body: pure, so a frame and an operation agree.
    pub fn layout(t: *const Tiles) tiles.Layout {
        return t.state.layout(t.body);
    }

    pub fn paneOf(t: *const Tiles, view: editor.ViewId) ?tiles.Pane {
        for (t.state.contents, 0..) |content, i| {
            const found = switch (content orelse continue) {
                .view => |v| v == view,
                .term => false,
            };
            if (found and t.state.tree.leafOf(@intCast(i)) != null) return @intCast(i);
        }
        return null;
    }

    pub fn viewOf(t: *const Tiles, pane: tiles.Pane) ?editor.ViewId {
        const content = t.state.contentOf(pane) orelse return null;
        return switch (content) {
            .view => |view| view,
            .term => null,
        };
    }

    /// The focus follows the core's (the focused view owns the keyboard): tiles keeps one for its own edits. A dock or a terminal that has the
    /// focus keeps it while the core's focused view is still the view that had it; the focus moves into the tiles only when the core's moves to
    /// another view.
    pub fn follow(t: *Tiles, focused: editor.ViewId) void {
        const away = tiles.Dock.of(t.state.focus) != null or t.focusedTerm() != null;
        if (away and focused == t.last_view) return;
        if (t.paneOf(focused)) |p| {
            t.state.setFocus(p);
            t.last_view = focused;
        }
    }

    pub fn backend(t: *Tiles) keymap.panes.Backend {
        return .{ .ctx = t, .vt = &vtable, .docks = &dock_vtable, .mover = &mover_vtable, .host = .{ .ctx = t, .vt = &host_vtable } };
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

    /// The tiles the views can have: terminals take their share. The shared split asks this before it makes a view.
    fn limit(ctx: *anyopaque) usize {
        const t = of(ctx);
        var taken: usize = 0;
        for (t.state.contents) |content| switch (content orelse continue) {
            .term => taken += 1,
            .view => {},
        };
        return tiles.max_panes - taken;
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
        const pane = t.state.newPane(.{ .view = new }) orelse return error.TooManyPanes;
        if (!t.state.tree.split(at, side(dir), pane)) {
            t.state.contents[pane] = null;
            return error.TooManyPanes;
        }
    }

    fn close(ctx: *anyopaque, view: editor.ViewId) Error!void {
        const t = of(ctx);
        const pane = t.paneOf(view) orelse return error.UnknownView;
        // The last view's tile stays: closing it would leave the core with no file pane (a terminal's tile is not a view).
        var views: [keymap.panes.max_panes]editor.ViewId = undefined;
        if (list(ctx, &views).len <= 1) return error.LastPane;
        const heir = t.state.tree.remove(pane) orelse return error.LastPane;
        t.state.contents[pane] = null;
        if (t.state.focus == pane) t.state.setFocus(heir);
        if (t.state.last_tile == pane) t.state.last_tile = heir;
        // What the focus went to may be a terminal: the view that replaces the closed one is the next one, if any.
        if (t.last_view == view) t.last_view = t.viewOf(t.state.focus) orelse t.last_view;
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
        return t.exchangePane(pane, dir);
    }

    /// `pane`'s tile trades places with whatever lies that way (a view or a terminal): the contents stay with their pane.
    fn exchangePane(t: *Tiles, pane: tiles.Pane, dir: Dir) bool {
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
        return t.resizePane(pane, dir, grow);
    }

    fn resizePane(t: *Tiles, pane: tiles.Pane, dir: Dir, grow: bool) bool {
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

    // ---- the pane without a view: a terminal (`Backend.Host`) ----

    fn hostFocused(ctx: *anyopaque) bool {
        return of(ctx).focusedTerm() != null;
    }

    /// Ends what the focused terminal holds and takes its tile out; the window sees the id is gone and ends the program.
    fn hostClose(ctx: *anyopaque) void {
        const t = of(ctx);
        const id = t.focusedTerm() orelse return;
        if (t.guard) |g| if (!g.may_close(g.ctx, id)) return;
        _ = t.closeTerm(id);
    }

    fn hostExchange(ctx: *anyopaque, dir: Dir) bool {
        const t = of(ctx);
        if (t.focusedTerm() == null) return false;
        return t.exchangePane(t.state.focus, dir);
    }

    fn hostResize(ctx: *anyopaque, dir: Dir, grow: bool) bool {
        const t = of(ctx);
        if (t.focusedTerm() == null) return false;
        return t.resizePane(t.state.focus, dir, grow);
    }

    fn hostView(ctx: *anyopaque) ?editor.ViewId {
        const t = of(ctx);
        return t.viewOf(t.state.focus);
    }

    const host_vtable: keymap.panes.Backend.HostVTable = .{
        .view = hostView,
        .focused = hostFocused,
        .close = hostClose,
        .exchange = hostExchange,
        .resize = hostResize,
    };

    fn dockOf(d: keymap.panes.Dock) tiles.Dock {
        return switch (d) {
            .left => .left,
            .right => .right,
            .bottom => .bottom,
        };
    }

    fn dockIsOpen(ctx: *anyopaque, d: keymap.panes.Dock) bool {
        return of(ctx).state.docks.get(dockOf(d)).open;
    }

    fn dockToggle(ctx: *anyopaque, d: keymap.panes.Dock) void {
        of(ctx).state.toggleDock(dockOf(d));
    }

    fn dockFocused(ctx: *anyopaque) ?keymap.panes.Dock {
        const d = tiles.Dock.of(of(ctx).state.focus) orelse return null;
        return switch (d) {
            .left => .left,
            .right => .right,
            .bottom => .bottom,
        };
    }

    fn dockFocusToward(ctx: *anyopaque, view: editor.ViewId, dir: Dir) bool {
        const t = of(ctx);
        if (tiles.Dock.of(t.state.focus)) |from| {
            // A dock has the focus: the panes or the other dock that lies that way. The side docks touch the panes on their inner edge and
            // have nothing above or below; the bottom dock lies between the side docks.
            const toward_tiles = switch (from) {
                .left => dir == .right,
                .right => dir == .left,
                .bottom => dir == .up,
            };
            if (toward_tiles) {
                t.state.setFocus(t.state.last_tile);
                return true;
            }
            if (from == .bottom) {
                const to: tiles.Dock = switch (dir) {
                    .left => .left,
                    .right => .right,
                    else => return false,
                };
                if (!t.state.docks.get(to).open) return false;
                t.state.setFocus(to.pane());
                return true;
            }
            return false;
        }
        // In the panes: from a terminal to what lies that way (a tile, a terminal or a dock); from a view's tile into a terminal or a dock that
        // lies that way (a view neighbour is the neighbour's own: the shared focus command takes it). With no tile that way, an open dock beyond
        // the edge the movement asks for (there is no dock above).
        const pane = if (t.focusedTerm() != null) t.state.focus else t.paneOf(view) orelse return false;
        const l = t.layout();
        if (l.neighbour(pane, side(dir))) |next| {
            if (tiles.Dock.of(next) == null) {
                t.state.setFocus(next);
                return true;
            }
        }
        const to: tiles.Dock = switch (dir) {
            .left => .left,
            .right => .right,
            .down => .bottom,
            .up => return false,
        };
        if (!t.state.docks.get(to).open) return false;
        t.state.setFocus(to.pane());
        return true;
    }

    fn dockSend(ctx: *anyopaque, to: keymap.panes.Dock) bool {
        const t = of(ctx);
        const from = tiles.Dock.of(t.state.focus) orelse return false;
        if (from == dockOf(to)) return false;
        t.state.moveDock(from, dockOf(to));
        return true;
    }

    fn dockResize(ctx: *anyopaque, d: keymap.panes.Dock, grow: bool) bool {
        const t = of(ctx);
        const dock = dockOf(d);
        if (!t.state.docks.get(dock).open) return false;
        const l = t.layout();
        const div = l.dividerFor(.{ .dock = dock }) orelse return false;
        // The size it is drawn at: what the model clamps, and what is left of the room it is cut from (a body too small for the dock shows less).
        const extent = if (dock == .bottom) div.bounds.h else div.bounds.w;
        const current = @min(tiles.Docks.clampedWith(dock, t.state.docks.get(dock).size, div.bounds, t.state.tuning), extent);
        const step = t.state.tuning.resize_step;
        const wanted = current + (if (grow) step else -step);
        const shown = @min(tiles.Docks.clampedWith(dock, wanted, div.bounds, t.state.tuning), extent);
        if (shown == current) return false; // already at its smallest or largest
        t.state.docks.resizeWith(dock, wanted, div.bounds, t.state.tuning);
        return true;
    }

    const dock_vtable: keymap.panes.Backend.DockVTable = .{
        .is_open = dockIsOpen,
        .toggle = dockToggle,
        .focused = dockFocused,
        .focus_toward = dockFocusToward,
        .send = dockSend,
        .resize = dockResize,
    };

    const vtable: keymap.panes.Backend.VTable = .{
        .limit = limit,
        .list = list,
        .split = split,
        .close = close,
        .neighbour = neighbour,
        .exchange = exchange,
        .resize = resize,
    };

    // ---- moving a pane by the keyboard (`Alt+W m`, `Backend.MoverVTable`) ----

    /// A pane's key here is the tile's number (a view's or a terminal's).
    fn moverSource(ctx: *anyopaque, focused: editor.ViewId) ?u32 {
        const t = of(ctx);
        if (dockFocused(ctx) != null) return null; // a dock has the focus: it moves by Alt+Shift
        if (t.focusedTerm() != null) return t.state.focus;
        return @as(u32, t.paneOf(focused) orelse return null);
    }

    fn moverRect(ctx: *anyopaque, pane: u32) ?keymap.panes.Rect {
        const t = of(ctx);
        if (tiles.Dock.of(@intCast(pane)) != null) return null;
        const r = t.layout().rectOf(@intCast(pane)) orelse return null;
        return toRect(r);
    }

    fn moverSpots(ctx: *anyopaque, pane: u32, out: []keymap.panes.Spot) []keymap.panes.Spot {
        const t = of(ctx);
        const l = t.layout();
        const sides = [_]?Dir{ .left, null, .right, .up, .down };
        var n: usize = 0;
        for (l.leafList()) |leaf| {
            if (leaf.pane == pane) continue;
            if (tiles.Dock.of(leaf.pane) != null) continue; // a pane never lands on a dock
            for (sides) |s| {
                if (n >= out.len) return out[0..n];
                out[n] = .{
                    .target = leaf.pane,
                    .side = s,
                    .rect = toRect(tiles.dropRect(leaf.rect, if (s) |dir| side(dir) else null)),
                };
                n += 1;
            }
        }
        return out[0..n];
    }

    fn moverApply(ctx: *anyopaque, pane: u32, spot: keymap.panes.Spot) bool {
        const t = of(ctx);
        if (tiles.Dock.of(@intCast(pane)) != null or tiles.Dock.of(@intCast(spot.target)) != null) return false;
        const l = t.layout();
        const r = l.rectOf(@intCast(spot.target)) orelse return false;
        if (l.rectOf(@intCast(pane)) == null) return false;
        const side_ = if (spot.side) |s| side(s) else null;
        t.state.drop(@intCast(pane), .{ .target = @intCast(spot.target), .side = side_, .rect = tiles.dropRect(r, side_) });
        return true;
    }

    const mover_vtable: keymap.panes.Backend.MoverVTable = .{
        .source = moverSource,
        .rect = moverRect,
        .spots = moverSpots,
        .apply = moverApply,
    };

    /// A rectangle in the host's cells, from the layout's pixels (truncated, never below zero).
    fn toRect(r: gris.Rect) keymap.panes.Rect {
        return .{
            .x = @intFromFloat(@max(0, r.x)),
            .y = @intFromFloat(@max(0, r.y)),
            .w = @intFromFloat(@max(0, r.w)),
            .h = @intFromFloat(@max(0, r.h)),
        };
    }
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

const Dock = keymap.panes.Dock;

fn dockRect(t: *const Tiles, d: Dock) ?gris.Rect {
    const l = t.layout();
    return l.rectOf(Tiles.dockOf(d).pane());
}

test "toggling a dock opens it with the focus, and closing the focused one returns the focus to the tile" {
    var t = Tiles.init(vw(1), test_body, .{});
    const b = t.backend();
    const docks = b.docks.?;
    try std.testing.expect(!docks.is_open(b.ctx, .left));
    docks.toggle(b.ctx, .left);
    try std.testing.expect(docks.is_open(b.ctx, .left));
    try std.testing.expectEqual(@as(?Dock, .left), docks.focused(b.ctx));
    try std.testing.expect(dockRect(&t, .left) != null);
    docks.toggle(b.ctx, .left);
    try std.testing.expect(!docks.is_open(b.ctx, .left));
    try std.testing.expectEqual(@as(?Dock, null), docks.focused(b.ctx));
    try std.testing.expect(dockRect(&t, .left) == null);
    // the tile has its room back
    try std.testing.expect(rectOf(&t, vw(1)).w > test_body.w - 2 * tiles.margin - 1);
}

test "the tiles keep clear of the docks, and nothing overlaps" {
    var t = Tiles.init(vw(1), test_body, .{});
    const b = t.backend();
    try b.split(vw(1), .right, vw(2));
    inline for (Dock.all) |d| b.docks.?.toggle(b.ctx, d);
    const l = t.layout();
    for (l.leafList(), 0..) |a, i| {
        for (l.leafList()[i + 1 ..]) |c| {
            const r = a.rect;
            const q = c.rect;
            try std.testing.expect(r.x + r.w <= q.x + 0.01 or q.x + q.w <= r.x + 0.01 or r.y + r.h <= q.y + 0.01 or q.y + q.h <= r.y + 0.01);
        }
    }
    const left = dockRect(&t, .left).?;
    const bottom = dockRect(&t, .bottom).?;
    try std.testing.expect(rectOf(&t, vw(1)).x >= left.x + left.w);
    try std.testing.expect(rectOf(&t, vw(1)).y + rectOf(&t, vw(1)).h <= bottom.y + 0.01);
}

test "focus_toward: from a tile with no neighbour that way into a shown dock, from a dock to the tiles or the other dock" {
    var t = Tiles.init(vw(1), test_body, .{});
    const b = t.backend();
    const docks = b.docks.?;
    try std.testing.expect(!docks.focus_toward(b.ctx, vw(1), .left)); // a closed dock is nowhere to go
    docks.toggle(b.ctx, .left);
    docks.toggle(b.ctx, .bottom);
    try std.testing.expectEqual(@as(?Dock, .bottom), docks.focused(b.ctx));
    try std.testing.expect(docks.focus_toward(b.ctx, vw(1), .up)); // the bottom dock's up: the tiles
    try std.testing.expectEqual(@as(?Dock, null), docks.focused(b.ctx));
    try std.testing.expect(docks.focus_toward(b.ctx, vw(1), .left)); // the tile's left edge: the left dock
    try std.testing.expectEqual(@as(?Dock, .left), docks.focused(b.ctx));
    try std.testing.expect(!docks.focus_toward(b.ctx, vw(1), .down)); // the left dock spans the height: nothing below
    try std.testing.expect(docks.focus_toward(b.ctx, vw(1), .right)); // the tiles lie to its right, not the bottom dock
    try std.testing.expectEqual(@as(?Dock, null), docks.focused(b.ctx));
    try std.testing.expect(docks.focus_toward(b.ctx, vw(1), .down)); // the tile's bottom edge: the bottom dock
    try std.testing.expect(docks.focus_toward(b.ctx, vw(1), .left)); // the bottom dock lies between the side docks: left of it is the left dock
    try std.testing.expectEqual(@as(?Dock, .left), docks.focused(b.ctx));
}

test "send: the dock goes to the other edge open, the focus follows it, the size stays with its edge" {
    var t = Tiles.init(vw(1), test_body, .{});
    const b = t.backend();
    const docks = b.docks.?;
    try std.testing.expect(!docks.send(b.ctx, .right)); // no dock has the focus
    t.state.docks.slots[0].size = 200;
    t.state.docks.slots[1].size = 300;
    docks.toggle(b.ctx, .left);
    try std.testing.expect(docks.send(b.ctx, .right));
    try std.testing.expect(docks.is_open(b.ctx, .right) and !docks.is_open(b.ctx, .left));
    try std.testing.expectEqual(@as(?Dock, .right), docks.focused(b.ctx));
    try std.testing.expectApproxEqAbs(@as(f32, 300), dockRect(&t, .right).?.w, 0.01);
    try std.testing.expect(!docks.send(b.ctx, .right)); // to itself: nothing
}

test "resize moves a dock's inner edge by a step, within its limits" {
    var t = Tiles.init(vw(1), test_body, .{});
    const b = t.backend();
    const docks = b.docks.?;
    try std.testing.expect(!docks.resize(b.ctx, .left, true)); // closed
    docks.toggle(b.ctx, .left);
    const before = dockRect(&t, .left).?.w;
    try std.testing.expect(docks.resize(b.ctx, .left, true));
    try std.testing.expectApproxEqAbs(before + tiles.resize_step, dockRect(&t, .left).?.w, 0.01);
    try std.testing.expect(docks.resize(b.ctx, .left, false));
    try std.testing.expectApproxEqAbs(before, dockRect(&t, .left).?.w, 0.01);
    docks.toggle(b.ctx, .bottom);
    const h = dockRect(&t, .bottom).?.h;
    try std.testing.expect(docks.resize(b.ctx, .bottom, true));
    try std.testing.expect(dockRect(&t, .bottom).?.h > h); // the bottom dock grows upward
    while (docks.resize(b.ctx, .left, false)) {}
    try std.testing.expectApproxEqAbs(tiles.min_dock, dockRect(&t, .left).?.w, 0.01);
}

test "the tree's follow of the core's focus does not take the focus out of a dock" {
    var t = Tiles.init(vw(1), test_body, .{});
    const b = t.backend();
    b.docks.?.toggle(b.ctx, .left);
    t.follow(vw(1)); // every frame the host tells the tiles which view the core has focused
    try std.testing.expectEqual(@as(?Dock, .left), b.docks.?.focused(b.ctx));
}

test "the follow leaves a dock when the core's focus moves to another view" {
    var t = Tiles.init(vw(1), test_body, .{});
    const b = t.backend();
    try b.split(vw(1), .right, vw(2));
    t.follow(vw(1));
    b.docks.?.toggle(b.ctx, .left);
    t.follow(vw(2)); // the core's focused view changed: the focus leaves the dock
    try std.testing.expectEqual(@as(?Dock, null), b.docks.?.focused(b.ctx));
    try std.testing.expectEqual(t.paneOf(vw(2)).?, t.state.focus);
}

test "docks in a body smaller than their minimum stay harmless, and a resize stops at the limit" {
    var t = Tiles.init(vw(1), test_body, .{});
    const b = t.backend();
    inline for (Dock.all) |d| b.docks.?.toggle(b.ctx, d);
    t.setBody(.{ .x = 0, .y = 0, .w = 40, .h = 30 });
    const l = t.layout();
    inline for (Dock.all) |d| try std.testing.expect(l.rectOf(Tiles.dockOf(d).pane()) != null);
    // every open dock is still there, and a resize of one is bounded: the room is already the limit, so it says it cannot move rather than panic
    try std.testing.expect(!b.docks.?.resize(b.ctx, .left, true));
    try std.testing.expect(!b.docks.?.resize(b.ctx, .bottom, false));
}

test "a terminal tile is beside the views, has the focus, and is not a view" {
    var t = Tiles.init(vw(1), test_body, .{});
    const b = t.backend();
    const a: terminals.Id = @fromBackingInt(7);
    try t.openTerm(.down, a);
    try std.testing.expectEqual(@as(?terminals.Id, a), t.focusedTerm());
    try std.testing.expectEqual(@as(usize, 1), b.count()); // views only: the shared sync never sees it
    try std.testing.expectEqual(@as(usize, 2), t.state.tree.count());
    const pane = t.paneOfTerm(a).?;
    try std.testing.expect(t.viewOf(pane) == null);
    try std.testing.expectEqual(@as(?terminals.Id, a), t.termOf(pane));
    try std.testing.expect(t.termOf(t.paneOf(vw(1)).?) == null);
    try std.testing.expect(t.layout().rectOf(pane).?.y > rectOf(&t, vw(1)).y);
    try std.testing.expect(b.host.?.vt.focused(b.host.?.ctx));
    // the core's focused view has not moved, and following it leaves the focus on the terminal
    t.follow(vw(1));
    try std.testing.expectEqual(@as(?terminals.Id, a), t.focusedTerm());
}

test "focus moves into and out of a terminal tile, and follows a view the core focuses" {
    var t = Tiles.init(vw(1), test_body, .{});
    const b = t.backend();
    try b.split(vw(1), .right, vw(2));
    t.follow(vw(1));
    try t.openTerm(.down, @fromBackingInt(1)); // (1 over terminal) | 2
    const docks = b.docks.?;
    try std.testing.expect(docks.focus_toward(b.ctx, vw(1), .up));
    try std.testing.expect(t.focusedTerm() == null);
    // a view's neighbour is a view or nothing; the terminal is reached through `focus_toward`
    try std.testing.expect(b.neighbour(vw(1), .down) == null);
    try std.testing.expect(docks.focus_toward(b.ctx, vw(1), .down));
    try std.testing.expect(t.focusedTerm() != null);
    // sideways from the terminal to the other view: the host makes it the core's focus through `follow`
    t.follow(vw(2));
    try std.testing.expect(t.focusedTerm() == null);
}

test "closing a terminal tile, and the views' close, leave the other kind alone" {
    var t = Tiles.init(vw(1), test_body, .{});
    const b = t.backend();
    const a: terminals.Id = @fromBackingInt(1);
    try t.openTerm(.right, a);
    try std.testing.expectError(error.LastPane, b.close(vw(1))); // the last view stays, terminal or not
    const host = b.host.?;
    host.vt.close(host.ctx);
    // `close` only takes the tile out; the window sees the id is gone and ends the program
    try std.testing.expect(t.paneOfTerm(a) == null);
    try std.testing.expectEqual(@as(usize, 1), t.state.tree.count());
    try std.testing.expect(t.focusedTerm() == null);
    try std.testing.expect(!t.closeTerm(a));
}

test "terminals count against the tiles' limit, and exchange moves a terminal" {
    var t = Tiles.init(vw(0), test_body, .{});
    const b = t.backend();
    try t.openTerm(.right, @fromBackingInt(1));
    const x = t.layout().rectOf(t.paneOfTerm(@fromBackingInt(1)).?).?.x;
    const host = b.host.?;
    try std.testing.expect(host.vt.exchange(host.ctx, .left));
    try std.testing.expect(t.layout().rectOf(t.paneOfTerm(@fromBackingInt(1)).?).?.x < x);
    var n: u32 = 2;
    while (t.state.tree.count() < tiles.max_panes) : (n += 1) try t.openTerm(.right, @fromBackingInt(n));
    try std.testing.expectError(error.TooManyPanes, t.openTerm(.down, @fromBackingInt(99)));
    try std.testing.expectError(error.TooManyPanes, b.split(vw(0), .down, vw(5)));
}

test "terminals take room from the views: the limit is what is left" {
    var t = Tiles.init(vw(0), test_body, .{});
    const b = t.backend();
    try t.openTerm(.right, @fromBackingInt(1));
    try t.openTerm(.right, @fromBackingInt(2));
    // the shared split asks `limit` before it makes a view: a view the tiles cannot hold would never get a pane
    try std.testing.expectEqual(@as(usize, tiles.max_panes - 2), b.limit());
    try std.testing.expect(t.closeTerm(@fromBackingInt(1)));
    try std.testing.expectEqual(@as(usize, tiles.max_panes - 1), b.limit());
}

test "after a focus move the host names the view it landed on" {
    var t = Tiles.init(vw(1), test_body, .{});
    const b = t.backend();
    try b.split(vw(1), .right, vw(2));
    t.follow(vw(1));
    try t.openTerm(.down, @fromBackingInt(1)); // (1 over terminal) | 2
    const host = b.host.?;
    try std.testing.expect(host.vt.view.?(host.ctx) == null);
    try std.testing.expect(b.docks.?.focus_toward(b.ctx, vw(1), .right));
    try std.testing.expectEqual(@as(?editor.ViewId, vw(2)), host.vt.view.?(host.ctx));
}

test "the places of a pane are five on each other pane, and applying one moves it, a terminal too" {
    var t = Tiles.init(vw(1), test_body, .{});
    const b = t.backend();
    try b.split(vw(1), .right, vw(2));
    t.follow(vw(1));
    try t.openTerm(.down, @fromBackingInt(1)); // (1 over terminal) | 2
    const mover = b.mover.?;
    const source = mover.source(b.ctx, vw(1)).?; // the terminal has the focus: it is the source
    try std.testing.expectEqual(@as(u32, t.paneOfTerm(@fromBackingInt(1)).?), source);
    var buf: [keymap.panes.max_spots]keymap.panes.Spot = undefined;
    const spots = mover.spots(b.ctx, source, &buf);
    try std.testing.expectEqual(@as(usize, 10), spots.len);
    for (spots) |spot| try std.testing.expect(spot.target != source);
    const right_of_2 = for (spots) |spot| {
        if (spot.target == t.paneOf(vw(2)).? and spot.side == .right) break spot;
    } else return error.NoSuchSpot;
    try std.testing.expect(mover.apply(b.ctx, source, right_of_2));
    try std.testing.expect(mover.rect(b.ctx, source).?.x > @as(u32, @intFromFloat(rectOf(&t, vw(2)).x)));
    try std.testing.expectEqual(@as(?terminals.Id, @fromBackingInt(1)), t.focusedTerm());
    try std.testing.expect(t.closeTerm(@fromBackingInt(1)));
    try std.testing.expect(!mover.apply(b.ctx, source, right_of_2)); // gone: nothing changes
    try std.testing.expect(mover.rect(b.ctx, source) == null);
}
