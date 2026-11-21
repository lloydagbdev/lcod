//! `tiles`: the tiling layout model. A split tree with draggable dividers, docks fixed against the
//! window edges, drop rules and the state transitions that keys and the mouse trigger.
//!
//! The window editor's tiling model (it was `gris.tiles`; tiling belongs to the app that uses it, so it lives here, and imports `gris.Rect` only).
//!
//! The model is pure: it imports `gris.Rect` and `std` only, so the desktop and tests can share one
//! model with no window, GPU or input in it. A pane has a stable identity and a `Content` of the app's own
//! type; what a content looks like and does belongs to the app.
//!
//! Make a state type over your content with `State(Content)`, start it from `initial`, edit it with its
//! methods, and call `layout` to turn the tree and docks into rectangles.
const model = @import("model.zig");
const shape = @import("shape.zig");

/// The default gap between panes and around the tiling area.
pub const divider = model.divider;
/// The margin around the whole tiling area; the same as the default gap.
pub const margin = model.margin;
/// The least share of a split either side keeps.
pub const min_ratio = model.min_ratio;
/// The default title-strip height.
pub const title_h = model.title_h;
/// The default corner radius for pane decorations.
pub const radius = model.radius;
/// The smallest pane width or height a split respects.
pub const min_px = model.min_px;
/// The largest pane width or height a split respects.
pub const max_px = model.max_px;
/// How far a titlebar press travels before it is a drag, not a click.
pub const drag_slop = model.drag_slop;
/// Within this fraction of a pane, a drop splits that edge; further in, it swaps.
pub const edge_zone = model.edge_zone;
/// How far one resize chord moves a divider.
pub const resize_step = model.resize_step;
/// The smallest a dock may become.
pub const min_dock = model.min_dock;
/// The largest share of the room a dock may take.
pub const max_dock_share = model.max_dock_share;
/// The most tiled panes the model holds.
pub const max_panes = model.max_panes;

/// The numbers that shape layout and editing, as values the app can choose.
pub const Tuning = model.Tuning;
/// A side of a pane, or a direction to look or move in.
pub const Side = model.Side;
/// A split direction: side by side or stacked.
pub const Dir = model.Dir;
/// A pane's stable identity.
pub const Pane = model.Pane;
/// A dock edge: left, right or bottom.
pub const Dock = model.Dock;
/// Which docks are open, their sizes and their contents.
pub const Docks = model.Docks;
/// One split node: direction, ratio and child node indices.
pub const Split = model.Split;
/// A tree node: a pane leaf or a split.
pub const Node = model.Node;
/// The split tree, stored in a fixed array with the root at 0.
pub const Tree = model.Tree;
/// The rectangles of every pane and divider for one body size.
pub const Layout = model.Layout;
/// Where a dragged pane would land: target pane, side and preview rectangle.
pub const Drop = model.Drop;
/// Everything about the screen that changes: tree, pane contents, docks and focus. `State(Content)` is
/// made over the app's own content type.
pub const State = model.State;

/// The edge a drop at `(x, y)` over `r` lands on, or null for the middle (a swap).
pub const dropSide = model.dropSide;
/// `dropSide` with an explicit edge-zone fraction.
pub const dropSideWith = model.dropSideWith;
/// The part of `r` a drop on `side` would take.
pub const dropRect = model.dropRect;
/// Where a dragged pane would land if released at `(x, y)`.
pub const dropAt = model.dropAt;
/// The title-strip height for a line of text `line` tall.
pub const titleHeight = model.titleHeight;

/// A layout as plain data: the tree in preorder, the docks, focus. `capture` reads it from a state, `apply` checks one
/// and makes it the state's; what the panes hold is the app's.
pub const Shape = shape.Shape;
/// One item of a shape's tree: a pane, or a split.
pub const ShapeItem = shape.Item;
/// Room for the items of any tree, for `capture`.
pub const ShapeBuffer = shape.Buffer;
pub const ShapeError = shape.Error;
pub const captureShape = shape.capture;
pub const applyShape = shape.apply;

test {
    _ = model;
    _ = shape;
}
