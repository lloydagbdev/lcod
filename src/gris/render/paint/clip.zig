//! The clip rectangle, in device pixels: made from a rect under the transform,
//! intersected with the clip already in force. Pure, so it is tested without a
//! GPU. (`Canvas.clipRect` intersects; `save` / `restore` bring the old one back.)
const std = @import("std");

/// A half-open pixel rectangle: points with x0 <= x < x1 and y0 <= y < y1.
pub const Clip = struct {
    x0: i32,
    y0: i32,
    x1: i32,
    y1: i32,

    /// The pixels a rect covers, to the nearest whole pixel. A negative size is taken as the
    /// same rect the other way round. Non-finite is an empty clip.
    pub fn fromRect(x: f32, y: f32, w: f32, h: f32) Clip {
        if (!std.math.isFinite(x) or
            !std.math.isFinite(y) or
            !std.math.isFinite(w) or
            !std.math.isFinite(h))
        {
            return .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 };
        }
        const xa = @min(x, x + w);
        const xb = @max(x, x + w);
        const ya = @min(y, y + h);
        const yb = @max(y, y + h);
        return .{ .x0 = toInt(xa), .y0 = toInt(ya), .x1 = toInt(xb), .y1 = toInt(yb) };
    }

    fn toInt(v: f32) i32 {
        const lim: f32 = 1 << 24; // far past any surface, and exact in an f32
        return @intFromFloat(@round(std.math.clamp(v, -lim, lim)));
    }

    pub fn intersect(a: Clip, b: Clip) Clip {
        return .{
            .x0 = @max(a.x0, b.x0),
            .y0 = @max(a.y0, b.y0),
            .x1 = @min(a.x1, b.x1),
            .y1 = @min(a.y1, b.y1),
        };
    }

    pub fn isEmpty(self: Clip) bool {
        return self.x1 <= self.x0 or self.y1 <= self.y0;
    }

    pub fn width(self: Clip) i32 {
        return @max(0, self.x1 - self.x0);
    }
    pub fn height(self: Clip) i32 {
        return @max(0, self.y1 - self.y0);
    }
};

test "a rect rounds to whole pixels and a flipped one is the same rect" {
    const c = Clip.fromRect(10.4, 20.6, 30.2, 40.2);
    try std.testing.expectEqual(Clip{ .x0 = 10, .y0 = 21, .x1 = 41, .y1 = 61 }, c);
    try std.testing.expectEqual(Clip.fromRect(0, 0, 10, 10), Clip.fromRect(10, 10, -10, -10));
}

test "intersecting nests: the inner clip can only shrink" {
    const outer = Clip.fromRect(0, 0, 100, 100);
    const inner = Clip.fromRect(50, 50, 100, 100); // sticks out of the outer
    const both = outer.intersect(inner);
    try std.testing.expectEqual(Clip{ .x0 = 50, .y0 = 50, .x1 = 100, .y1 = 100 }, both);
    try std.testing.expect(!both.isEmpty());
    // a clip that does not touch the outer one leaves nothing
    const away = outer.intersect(Clip.fromRect(200, 200, 10, 10));
    try std.testing.expect(away.isEmpty());
    try std.testing.expectEqual(@as(i32, 0), away.width());
    // and stays empty however it is intersected further
    try std.testing.expect(away.intersect(Clip.fromRect(0, 0, 1000, 1000)).isEmpty());
}

test "non-finite and huge values are safe" {
    try std.testing.expect(Clip.fromRect(std.math.nan(f32), 0, 10, 10).isEmpty());
    try std.testing.expect(Clip.fromRect(0, 0, std.math.inf(f32), 10).isEmpty());
    const big = Clip.fromRect(-1e30, -1e30, 2e30, 2e30);
    try std.testing.expect(!big.isEmpty());
}
