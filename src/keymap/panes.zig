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

pub const Error = error{ OutOfMemory, UnknownView, DuplicateView, TooManyPanes, LastPane };

pub const Layout = struct {
    gpa: std.mem.Allocator,
    nodes: std.ArrayList(Node) = .empty,
    root: usize = 0,

    const Node = union(enum) {
        leaf: editor.ViewId,
        /// `columns`: `a` is left of `b`; otherwise `a` is above `b`. `ratio` is a's share of the extent without the gap, in thousandths.
        split: struct { columns: bool, a: usize, b: usize, ratio: u16 },
    };

    /// One pane, showing `first`.
    pub fn init(gpa: std.mem.Allocator, first: editor.ViewId) Error!Layout {
        _ = .{ gpa, first };
        @panic("TODO");
    }

    pub fn deinit(l: *Layout) void {
        _ = l;
        @panic("TODO");
    }

    /// How many panes.
    pub fn count(l: *const Layout) usize {
        _ = l;
        @panic("TODO");
    }

    pub fn contains(l: *const Layout, view: editor.ViewId) bool {
        _ = .{ l, view };
        @panic("TODO");
    }

    /// Puts a new pane showing `new` beside `target`, on the side `dir` says, taking half of its place (a ratio of 500). `UnknownView` when `target` is not
    /// in the layout, `DuplicateView` when `new` is, `TooManyPanes` at `max_panes`; nothing changes on an error.
    pub fn split(l: *Layout, target: editor.ViewId, dir: Dir, new: editor.ViewId) Error!void {
        _ = .{ l, target, dir, new };
        @panic("TODO");
    }

    /// Takes a pane out: the one it was split from takes its place (the sibling subtree is put where the pair was). `LastPane` for the only pane.
    pub fn close(l: *Layout, view: editor.ViewId) Error!void {
        _ = .{ l, view };
        @panic("TODO");
    }

    /// Where every pane is, for a window of `area` with `gap` units between panes: in the order of the tree (left to right, top to bottom), into `out`, and
    /// the part of it that was filled. A split's `a` side gets `(extent - gap) * ratio / 1000` rounded down, `b` gets the rest, and `b` starts after `a` and the
    /// gap. Panes never overlap and always lie inside `area`; an area too small for the gaps gives panes of size 0, never a negative size or a panic.
    pub fn place(l: *const Layout, area: Rect, gap: u32, out: *[max_panes]Placed) []Placed {
        _ = .{ l, area, gap, out };
        @panic("TODO");
    }

    /// The pane next to `from` on the side `dir` says: among the panes that start beyond its edge on that side and share some of its extent along the other
    /// axis, the nearest; the one that holds the middle of `from`'s side if there is such a pane, else the one that shares most of it. Null at the edge of the
    /// window and for an unknown view.
    pub fn neighbour(l: *const Layout, from: editor.ViewId, dir: Dir, area: Rect, gap: u32) ?editor.ViewId {
        _ = .{ l, from, dir, area, gap };
        @panic("TODO");
    }

    /// Moves the edge of `view`'s pane on the side `dir` says by `delta` thousandths of the split that edge belongs to (positive: the pane grows that way,
    /// negative: it shrinks), keeping both sides at least 50 thousandths. False, and nothing changes, when the pane has no split on that side (it is at
    /// the border of the window) and for an unknown view.
    pub fn resize(l: *Layout, view: editor.ViewId, dir: Dir, delta: i32) bool {
        _ = .{ l, view, dir, delta };
        @panic("TODO");
    }

    /// Exchanges the pane with its `neighbour` on the side `dir` says: the two views trade places, and the shape of the layout stays. False when there is none.
    pub fn exchange(l: *Layout, view: editor.ViewId, dir: Dir, area: Rect, gap: u32) bool {
        _ = .{ l, view, dir, area, gap };
        @panic("TODO");
    }
};
