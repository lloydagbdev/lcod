//! Which lines of a text a view shows. Not the core (it is how a person sees the text, not the text) and not one
//! interface's: the TUI and the GUI both need it, so it is shared (roadmap rule 3). Logical lines only; soft wrap will
//! need to replace it, and the interface owns that decision (roadmap, decision 1).
//!
//! The interface calls `reveal` after a command moved the cursor, `scrollBy` for the wheel, and `update` when it
//! lays out a frame. A wheel scroll is not undone by the next frame: only `reveal` (or a change of size) brings the
//! cursor back into view.
const std = @import("std");

pub const Viewport = struct {
    /// First visible line.
    top: usize = 0,
    /// Lines the text area shows; set by `update`.
    visible: usize = 1,
    /// The cursor moved, or the view changed size: bring the cursor into view at the next `update`.
    reveal_pending: bool = false,

    /// The cursor moved (after a command): show it at the next `update`.
    pub fn reveal(v: *Viewport) void {
        v.reveal_pending = true;
    }

    /// Lays the view out for a frame: `visible` text rows, the cursor on `cursor_line`, a text of `line_count`
    /// lines. Scrolls the least that puts the cursor on screen when asked to (`reveal`, or a change of size).
    pub fn update(v: *Viewport, visible: usize, cursor_line: usize, line_count: usize) void {
        const rows = @max(visible, 1);
        if (rows != v.visible) v.reveal_pending = true;
        v.visible = rows;
        v.top = @min(v.top, line_count -| 1); // the text may have got shorter
        if (!v.reveal_pending) return;
        v.reveal_pending = false;
        if (cursor_line < v.top) v.top = cursor_line;
        if (cursor_line >= v.top + v.visible) v.top = cursor_line + 1 - v.visible;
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
    v.update(3, 0, 10);
    try std.testing.expectEqual(@as(usize, 0), v.top);

    v.reveal();
    v.update(3, 5, 10); // below the view: the cursor ends on the last row
    try std.testing.expectEqual(@as(usize, 3), v.top);

    v.reveal();
    v.update(3, 4, 10); // already inside: no change
    try std.testing.expectEqual(@as(usize, 3), v.top);

    v.reveal();
    v.update(3, 1, 10); // above the view: the cursor ends on the first row
    try std.testing.expectEqual(@as(usize, 1), v.top);
}

test "the wheel scrolls within the text and the next frame leaves it alone" {
    var v: Viewport = .{};
    v.update(3, 0, 10);
    v.scrollBy(100, 10);
    try std.testing.expectEqual(@as(usize, 9), v.top);
    v.scrollBy(-100, 10);
    try std.testing.expectEqual(@as(usize, 0), v.top);

    v.scrollBy(4, 10);
    v.update(3, 0, 10); // the cursor is off screen, and nothing asked to bring it back
    try std.testing.expectEqual(@as(usize, 4), v.top);
    v.reveal(); // a command moved it: now it is shown
    v.update(3, 0, 10);
    try std.testing.expectEqual(@as(usize, 0), v.top);
}

test "a change of size keeps the cursor in view, and a shorter text keeps the top inside it" {
    var v: Viewport = .{};
    v.update(10, 0, 20);
    v.reveal();
    v.update(10, 9, 20);
    try std.testing.expectEqual(@as(usize, 0), v.top);
    v.update(4, 9, 20); // the window got smaller: row 9 would be off the end
    try std.testing.expectEqual(@as(usize, 6), v.top);

    v.update(4, 2, 3); // and the text lost most of its lines
    try std.testing.expectEqual(@as(usize, 2), v.top);
}

test "a page is a screenful" {
    var v: Viewport = .{};
    v.update(23, 0, 100);
    try std.testing.expectEqual(@as(isize, 23), v.page());
}
