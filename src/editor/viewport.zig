//! Which lines of a text a view shows, and which cells of those lines: the view scrolls both ways. Pure state and
//! arithmetic: part of the editor, which owns one (`Buffer.view`) and drives it, so no interface has to: `Buffer.run`
//! reveals the cursor after a command, the `scroll_lines` command is the wheel, and `Buffer.setViewSize` and
//! `Buffer.setViewWidth` are the layout. Logical lines only for now; soft wrap will grow here.
//!
//! A wheel scroll is not undone by the next frame: only `reveal` (or a change of size) brings the cursor back.
const std = @import("std");

/// The window onto the text: the first visible line (`top`) and the first visible display cell (`left`), the last set by
/// `setCols` and kept up to date by `update`.
pub const Viewport = struct {
    /// First visible line.
    top: usize = 0,
    /// Lines the text area shows; set by `update`.
    visible: usize = 1,
    /// The cursor moved, or the view changed size: bring the cursor into view at the next `update`.
    reveal_pending: bool = false,
    /// First visible display cell (horizontal scroll). Always 0 while `cols` is 0.
    left: usize = 0,
    /// Cells the text area is wide; 0 until a host says (`setCols`), and then the view never scrolls sideways.
    cols: usize = 0,

    /// The cells kept between the cursor and the edge of the view when it scrolls sideways (less in a narrow view: see `update`).
    pub const margin_cells = 4;

    /// The text area's width in cells, from the layout. A change brings the cursor into view at the next `update`.
    pub fn setCols(v: *Viewport, cols: usize) void {
        if (v.cols == cols) return;
        v.cols = cols;
        v.reveal_pending = true;
    }

    /// The cursor moved (after a command): show it at the next `update`.
    pub fn reveal(v: *Viewport) void {
        v.reveal_pending = true;
    }

    /// Lays the view out for a frame: `visible` text rows, the cursor on `cursor_line`, a text of `line_count`
    /// lines, and on display cell `cursor_cell` of it. Scrolls the least that puts the cursor on screen when asked to
    /// (`reveal`, or a change of size), down or up by rows and sideways by cells with `margin_cells` kept to the edge
    /// (`m = min(margin_cells, (cols - 1) / 2)`: `left` moves to `cell - m` when `cell < left + m`, and to `cell + m + 1 - cols`
    /// when `cell + m >= left + cols`). With `cols == 0` the view does not scroll sideways and `left` is 0.
    pub fn update(v: *Viewport, visible: usize, cursor_line: usize, cursor_cell: usize, line_count: usize) void {
        const rows = @max(visible, 1);
        if (rows != v.visible) v.reveal_pending = true;
        v.visible = rows;
        v.top = @min(v.top, line_count -| 1); // the text may have got shorter
        if (v.cols == 0) v.left = 0; // no width: the view cannot scroll sideways
        if (!v.reveal_pending) return;
        v.reveal_pending = false;
        if (cursor_line < v.top) v.top = cursor_line;
        if (cursor_line >= v.top + v.visible) v.top = cursor_line + 1 - v.visible;
        if (v.cols == 0) return;
        const m = @min(margin_cells, (v.cols - 1) / 2);
        if (cursor_cell < v.left +| m) v.left = cursor_cell -| m;
        if (cursor_cell +| m >= v.left +| v.cols) v.left = cursor_cell +| m +| 1 -| v.cols;
    }

    /// The wheel: `delta` lines, clamped to the text. The cursor is left where it is.
    pub fn scrollBy(v: *Viewport, delta: isize, line_count: usize) void {
        const last: isize = @intCast(line_count -| 1);
        v.top = @intCast(std.math.clamp(@as(isize, @intCast(v.top)) + delta, 0, last));
    }

    /// The lines a PageUp or PageDown moves the cursor by: a screenful.
    pub fn page(v: *const Viewport) isize {
        return @intCast(v.visible);
    }
};

test "revealing the cursor scrolls the least" {
    var v: Viewport = .{};
    v.update(3, 0, 0, 10);
    try std.testing.expectEqual(@as(usize, 0), v.top);

    v.reveal();
    v.update(3, 5, 0, 10); // below the view: the cursor ends on the last row
    try std.testing.expectEqual(@as(usize, 3), v.top);

    v.reveal();
    v.update(3, 4, 0, 10); // already inside: no change
    try std.testing.expectEqual(@as(usize, 3), v.top);

    v.reveal();
    v.update(3, 1, 0, 10); // above the view: the cursor ends on the first row
    try std.testing.expectEqual(@as(usize, 1), v.top);
}

test "the wheel scrolls within the text and the next frame leaves it alone" {
    var v: Viewport = .{};
    v.update(3, 0, 0, 10);
    v.scrollBy(100, 10);
    try std.testing.expectEqual(@as(usize, 9), v.top);
    v.scrollBy(-100, 10);
    try std.testing.expectEqual(@as(usize, 0), v.top);

    v.scrollBy(4, 10);
    v.update(3, 0, 0, 10); // the cursor is off screen, and nothing asked to bring it back
    try std.testing.expectEqual(@as(usize, 4), v.top);
    v.reveal(); // a command moved it: now it is shown
    v.update(3, 0, 0, 10);
    try std.testing.expectEqual(@as(usize, 0), v.top);
}

test "a change of size keeps the cursor in view, and a shorter text keeps the top inside it" {
    var v: Viewport = .{};
    v.update(10, 0, 0, 20);
    v.reveal();
    v.update(10, 9, 0, 20);
    try std.testing.expectEqual(@as(usize, 0), v.top);
    v.update(4, 9, 0, 20); // the window got smaller: row 9 would be off the end
    try std.testing.expectEqual(@as(usize, 6), v.top);

    v.update(4, 2, 0, 3); // and the text lost most of its lines
    try std.testing.expectEqual(@as(usize, 2), v.top);
}

test "a page is a screenful" {
    var v: Viewport = .{};
    v.update(23, 0, 0, 100);
    try std.testing.expectEqual(@as(isize, 23), v.page());
}

test "the cursor is brought into view sideways, keeping a margin" {
    var v: Viewport = .{};
    v.setCols(10); // the margin is 4
    v.reveal();
    v.update(3, 0, 5, 1); // 5 + 4 < 10: inside
    try std.testing.expectEqual(@as(usize, 0), v.left);
    v.reveal();
    v.update(3, 0, 6, 1); // 6 + 4 >= 10: the view moves the least
    try std.testing.expectEqual(@as(usize, 1), v.left);
    v.reveal();
    v.update(3, 0, 25, 1);
    try std.testing.expectEqual(@as(usize, 20), v.left);
    v.reveal();
    v.update(3, 0, 22, 1); // 22 < 20 + 4: back by the margin
    try std.testing.expectEqual(@as(usize, 18), v.left);
    v.reveal();
    v.update(3, 0, 20, 1);
    try std.testing.expectEqual(@as(usize, 16), v.left);
    v.reveal();
    v.update(3, 0, 1, 1); // near the start: no more than the start
    try std.testing.expectEqual(@as(usize, 0), v.left);
}

test "without a width there is no sideways scroll, and a narrow view has a smaller margin" {
    var v: Viewport = .{};
    v.reveal();
    v.update(3, 0, 500, 1); // cols is 0: unknown
    try std.testing.expectEqual(@as(usize, 0), v.left);

    v.setCols(3); // m = (3 - 1) / 2 = 1
    v.reveal();
    v.update(3, 0, 10, 1); // 10 + 1 >= 0 + 3: left = 10 + 1 + 1 - 3
    try std.testing.expectEqual(@as(usize, 9), v.left);
    v.setCols(1); // m = 0: the cursor's own cell
    v.reveal();
    v.update(3, 0, 10, 1);
    try std.testing.expectEqual(@as(usize, 10), v.left);
}

test "the wheel does not touch the sideways scroll, and a change of width shows the cursor again" {
    var v: Viewport = .{};
    v.setCols(10);
    v.reveal();
    v.update(3, 0, 25, 30);
    try std.testing.expectEqual(@as(usize, 20), v.left);
    v.scrollBy(2, 30);
    v.update(3, 0, 25, 30); // nothing asked for the cursor to be shown
    try std.testing.expectEqual(@as(usize, 20), v.left);
    v.setCols(4); // m = 1; 25 + 1 >= 20 + 4: left = 25 + 1 + 1 - 4
    v.update(3, 0, 25, 30);
    try std.testing.expectEqual(@as(usize, 23), v.left);
    v.setCols(4); // the same width: nothing to do
    v.scrollBy(0, 30);
    v.update(3, 0, 0, 30);
    try std.testing.expectEqual(@as(usize, 23), v.left);
}
