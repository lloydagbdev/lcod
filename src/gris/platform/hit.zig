//! What a point of a frameless window means to the system: the title bar that moves it, the
//! borders that resize it, the buttons it knows by name. Pure data and one lookup, shared by
//! every backend.

/// A part of a window, in the system's vocabulary.
pub const Hit = enum {
    /// The default: the app gets the pointer.
    client,
    /// Dragging moves the window.
    caption,
    resize_n,
    resize_s,
    resize_e,
    resize_w,
    resize_ne,
    resize_nw,
    resize_se,
    resize_sw,
    button_min,
    button_max,
    button_close,

    pub fn isResize(self: Hit) bool {
        return switch (self) {
            .resize_n,
            .resize_s,
            .resize_e,
            .resize_w,
            .resize_ne,
            .resize_nw,
            .resize_se,
            .resize_sw,
            => true,
            else => false,
        };
    }
};

/// A rectangle of the window (logical pixels, window coordinates) and what it means.
pub const Region = struct { x: f32, y: f32, w: f32, h: f32, hit: Hit };

/// The most regions a window keeps (more are ignored): a title bar is a handful.
pub const max_regions = 32;

/// What is at `(x, y)` of a `w` x `h` window: a border band (when `border > 0`) wins over every
/// region, then the first region that contains the point, else `.client`.
pub fn hitAt(regions: []const Region, border: f32, w: f32, h: f32, x: f32, y: f32) Hit {
    if (border > 0) {
        const l = x < border;
        const r = x >= w - border;
        const t = y < border;
        const b = y >= h - border;
        if (t and l) return .resize_nw;
        if (t and r) return .resize_ne;
        if (b and l) return .resize_sw;
        if (b and r) return .resize_se;
        if (t) return .resize_n;
        if (b) return .resize_s;
        if (l) return .resize_w;
        if (r) return .resize_e;
    }
    for (regions) |g| {
        if (x >= g.x and x < g.x + g.w and y >= g.y and y < g.y + g.h) return g.hit;
    }
    return .client;
}

const std = @import("std");

test "borders beat regions, the first matching region wins, everything else is client" {
    const regions = [_]Region{
        .{ .x = 700, .y = 0, .w = 60, .h = 38, .hit = .button_close },
        .{ .x = 0, .y = 0, .w = 760, .h = 38, .hit = .caption },
    };
    // inside the bar: the close button is listed first, so it wins over the caption under it
    try std.testing.expectEqual(Hit.button_close, hitAt(&regions, 6, 760, 460, 720, 20));
    try std.testing.expectEqual(Hit.caption, hitAt(&regions, 6, 760, 460, 300, 20));
    // the top band of the bar is a resize edge, not a caption
    try std.testing.expectEqual(Hit.resize_n, hitAt(&regions, 6, 760, 460, 300, 2));
    try std.testing.expectEqual(Hit.resize_nw, hitAt(&regions, 6, 760, 460, 1, 1));
    try std.testing.expectEqual(Hit.resize_se, hitAt(&regions, 6, 760, 460, 759, 459));
    try std.testing.expectEqual(Hit.resize_e, hitAt(&regions, 6, 760, 460, 755, 200));
    try std.testing.expectEqual(Hit.client, hitAt(&regions, 6, 760, 460, 300, 200));
    // no border: the same point on the edge is the caption
    try std.testing.expectEqual(Hit.caption, hitAt(&regions, 0, 760, 460, 300, 2));
}
