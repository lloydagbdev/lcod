//! A vector path: a list of move, line, quadratic and cubic segments and closes, in the
//! coordinates of the canvas it is drawn on. Build it once, draw it as often as needed with
//! `Canvas.fillPath` / `strokePath`.
const std = @import("std");
const raster = @import("raster.zig");

/// @hide-fields
/// A vector path in canvas coordinates: move, line, quadratic and cubic segments, and closes.
/// Build it once and draw it with `Canvas.fillPath` / `strokePath` as often as needed.
pub const Path = struct {
    cmds: std.ArrayList(raster.Cmd) = .empty,

    /// Frees the segment list.
    pub fn deinit(self: *Path, alloc: std.mem.Allocator) void {
        self.cmds.deinit(alloc);
    }

    /// Empties the path but keeps its capacity, so the next shape starts afresh.
    pub fn clear(self: *Path) void {
        self.cmds.clearRetainingCapacity();
    }

    /// Starts a new subpath at `(x, y)`; the previous one is left open unless it was closed.
    pub fn moveTo(self: *Path, alloc: std.mem.Allocator, x: f32, y: f32) !void {
        try self.cmds.append(alloc, .{ .move = .{ .x = x, .y = y } });
    }

    /// Adds a straight segment from the current point to `(x, y)`.
    pub fn lineTo(self: *Path, alloc: std.mem.Allocator, x: f32, y: f32) !void {
        try self.cmds.append(alloc, .{ .line = .{ .x = x, .y = y } });
    }

    /// Adds a quadratic segment with control point `(cx, cy)` ending at `(x, y)`.
    pub fn quadTo(self: *Path, alloc: std.mem.Allocator, cx: f32, cy: f32, x: f32, y: f32) !void {
        try self.cmds.append(alloc, .{ .quad = .{ .{ .x = cx, .y = cy }, .{ .x = x, .y = y } } });
    }

    /// Adds a cubic segment with the control points `(c1x, c1y)` and `(c2x, c2y)` ending at `(x, y)`.
    pub fn cubicTo(
        self: *Path,
        alloc: std.mem.Allocator,
        c1x: f32,
        c1y: f32,
        c2x: f32,
        c2y: f32,
        x: f32,
        y: f32,
    ) !void {
        try self.cmds.append(alloc, .{ .cubic = .{
            .{ .x = c1x, .y = c1y },
            .{ .x = c2x, .y = c2y },
            .{ .x = x, .y = y },
        } });
    }

    /// Closes the current subpath back to where it started.
    pub fn close(self: *Path, alloc: std.mem.Allocator) !void {
        try self.cmds.append(alloc, .close);
    }

    /// A closed polygon through `points`.
    pub fn polygon(self: *Path, alloc: std.mem.Allocator, points: []const raster.Pt) !void {
        if (points.len == 0) return;
        try self.moveTo(alloc, points[0].x, points[0].y);
        for (points[1..]) |p| try self.lineTo(alloc, p.x, p.y);
        try self.close(alloc);
    }
};

test "a polygon is a move, lines and a close" {
    var p: Path = .{};
    defer p.deinit(std.testing.allocator);
    try p.polygon(std.testing.allocator, &.{ .{ .x = 0, .y = 0 }, .{ .x = 4, .y = 0 }, .{ .x = 4, .y = 4 } });
    try std.testing.expectEqual(@as(usize, 4), p.cmds.items.len);
    try std.testing.expect(p.cmds.items[0] == .move);
    try std.testing.expect(p.cmds.items[3] == .close);
}
