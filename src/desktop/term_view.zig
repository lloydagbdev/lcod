//! How a terminal pane looks: its cells, its cursor and the lock's dot. Draws only; the sessions are `terminals.zig`'s.
const std = @import("std");
const gris = @import("gris");

/// Where the dot of a locked terminal is, in a pane at `pane`: a small square (drawn round) in the top right corner.
pub fn lockDot(pane: gris.Rect) gris.Rect {
    return .{ .x = pane.x + pane.w - 16, .y = pane.y + 8, .w = 8, .h = 8 };
}
