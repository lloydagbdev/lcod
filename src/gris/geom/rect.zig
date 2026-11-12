//! Rectangles and the values that go with them. Logical pixels, origin top-left, y down. Nothing here
//! knows about a window, a font or a GPU, so layout built from it is a pure function of its arguments.
const std = @import("std");

/// A position in logical pixels, origin top-left and y down.
pub const Point = struct { x: f32, y: f32 };

/// Where a smaller rectangle (or a line of text) sits along one axis of a larger one.
pub const Align = enum {
    start,
    center,
    end,

    /// Where a `size`-long item sits along a `len`-long axis starting at `start`.
    pub fn pos(a: Align, start: f32, len: f32, size: f32) f32 {
        return switch (a) {
            .start => start,
            .center => start + (len - size) / 2,
            .end => start + len - size,
        };
    }
};

/// The two halves of a split and the strip between them.
pub const Halves = struct { a: Rect, gap: Rect, b: Rect };

/// A rectangle. The `take*` methods cut a strip off one side and shrink the rectangle to what is left,
/// which is how a layout is written:
///
///     var r = body;
///     const status = r.takeBottom(30);
///     const side = r.takeLeft(200);
///
/// Everything else returns a new `Rect` and leaves `self` alone.
pub const Rect = struct {
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,

    /// Whether `(px, py)` is inside: the top and left edges count, the bottom and right do not.
    pub fn contains(self: Rect, px: f32, py: f32) bool {
        return px >= self.x and px < self.x + self.w and py >= self.y and py < self.y + self.h;
    }

    /// The x of the right edge (the first x outside the rectangle).
    pub fn right(self: Rect) f32 {
        return self.x + self.w;
    }

    /// The y of the bottom edge (the first y outside the rectangle).
    pub fn bottom(self: Rect) f32 {
        return self.y + self.h;
    }

    /// The middle point.
    pub fn center(self: Rect) Point {
        return .{ .x = self.x + self.w / 2, .y = self.y + self.h / 2 };
    }

    // ---- cutting strips off (mutates) ----

    /// Cuts `n` (clamped to the width) off the left, shrinks `self` and returns the strip.
    pub fn takeLeft(self: *Rect, n: f32) Rect {
        const k = std.math.clamp(n, 0, self.w);
        const taken: Rect = .{ .x = self.x, .y = self.y, .w = k, .h = self.h };
        self.x += k;
        self.w -= k;
        return taken;
    }

    /// Cuts `n` (clamped to the width) off the right, shrinks `self` and returns the strip.
    pub fn takeRight(self: *Rect, n: f32) Rect {
        const k = std.math.clamp(n, 0, self.w);
        self.w -= k;
        return .{ .x = self.x + self.w, .y = self.y, .w = k, .h = self.h };
    }

    /// Cuts `n` (clamped to the height) off the top, shrinks `self` and returns the strip.
    pub fn takeTop(self: *Rect, n: f32) Rect {
        const k = std.math.clamp(n, 0, self.h);
        const taken: Rect = .{ .x = self.x, .y = self.y, .w = self.w, .h = k };
        self.y += k;
        self.h -= k;
        return taken;
    }

    /// Cuts `n` (clamped to the height) off the bottom, shrinks `self` and returns the strip.
    pub fn takeBottom(self: *Rect, n: f32) Rect {
        const k = std.math.clamp(n, 0, self.h);
        self.h -= k;
        return .{ .x = self.x, .y = self.y + self.h, .w = self.w, .h = k };
    }

    /// Drops `n` from the left or top: a gap between two strips.
    pub fn skipLeft(self: *Rect, n: f32) void {
        _ = self.takeLeft(n);
    }

    /// Drops `n` from the top: a gap between two strips.
    pub fn skipTop(self: *Rect, n: f32) void {
        _ = self.takeTop(n);
    }

    // ---- new rectangles (pure) ----

    /// Shrinks by `n` on every side; the size never goes below zero.
    pub fn inset(self: Rect, n: f32) Rect {
        return .{
            .x = self.x + n,
            .y = self.y + n,
            .w = @max(self.w - 2 * n, 0),
            .h = @max(self.h - 2 * n, 0),
        };
    }

    /// Different insets for the two axes.
    pub fn insetXY(self: Rect, dx: f32, dy: f32) Rect {
        return .{
            .x = self.x + dx,
            .y = self.y + dy,
            .w = @max(self.w - 2 * dx, 0),
            .h = @max(self.h - 2 * dy, 0),
        };
    }

    /// A different inset on each side.
    pub fn pad(self: Rect, left: f32, top: f32, right_: f32, bottom_: f32) Rect {
        return .{
            .x = self.x + left,
            .y = self.y + top,
            .w = @max(self.w - left - right_, 0),
            .h = @max(self.h - top - bottom_, 0),
        };
    }

    /// Moves the rectangle by `(dx, dy)` and keeps its size.
    pub fn offset(self: Rect, dx: f32, dy: f32) Rect {
        return .{ .x = self.x + dx, .y = self.y + dy, .w = self.w, .h = self.h };
    }

    /// A `w` x `h` rectangle centred in `self` (it may be larger than `self`).
    pub fn centered(self: Rect, w: f32, h: f32) Rect {
        return self.placed(w, h, .center, .center);
    }

    /// A `w` x `h` rectangle inside `self`, placed by `ha` on the x axis and `va` on the y axis.
    pub fn placed(self: Rect, w: f32, h: f32, ha: Align, va: Align) Rect {
        return .{ .x = ha.pos(self.x, self.w, w), .y = va.pos(self.y, self.h, h), .w = w, .h = h };
    }

    /// Piece `i` of `n` equal columns, `gap` apart.
    pub fn column(self: Rect, i: usize, n: usize, gap: f32) Rect {
        const w, const x = pieces(self.x, self.w, i, n, gap);
        return .{ .x = x, .y = self.y, .w = w, .h = self.h };
    }

    /// Piece `i` of `n` equal rows, `gap` apart.
    pub fn row(self: Rect, i: usize, n: usize, gap: f32) Rect {
        const h, const y = pieces(self.y, self.h, i, n, gap);
        return .{ .x = self.x, .y = y, .w = self.w, .h = h };
    }

    /// Cell (`col`, `row_`) of a `cols` x `rows` grid with `gap` between cells.
    pub fn cell(self: Rect, col: usize, row_: usize, cols: usize, rows: usize, gap: f32) Rect {
        return self.row(row_, rows, gap).column(col, cols, gap);
    }

    /// Splits side by side: `a` takes `ratio` (0..1) of the width left after the `gap`, `b` the rest,
    /// and `gap` is the strip between them (what a divider draws and hit-tests).
    pub fn splitH(self: Rect, ratio: f32, gap: f32) Halves {
        var rest = self;
        const g = @min(@max(gap, 0), self.w);
        const a = rest.takeLeft((self.w - g) * std.math.clamp(ratio, 0, 1));
        const d = rest.takeLeft(g);
        return .{ .a = a, .gap = d, .b = rest };
    }

    /// Splits stacked: `a` on top, the same as `splitH` along y.
    pub fn splitV(self: Rect, ratio: f32, gap: f32) Halves {
        var rest = self;
        const g = @min(@max(gap, 0), self.h);
        const a = rest.takeTop((self.h - g) * std.math.clamp(ratio, 0, 1));
        const d = rest.takeTop(g);
        return .{ .a = a, .gap = d, .b = rest };
    }

    /// The overlap of two rectangles (empty, with zero size, when they do not touch).
    pub fn intersect(self: Rect, o: Rect) Rect {
        const x = @max(self.x, o.x);
        const y = @max(self.y, o.y);
        return .{
            .x = x,
            .y = y,
            .w = @max(@min(self.right(), o.right()) - x, 0),
            .h = @max(@min(self.bottom(), o.bottom()) - y, 0),
        };
    }

    /// Size and start of piece `i` of `n` along one axis.
    fn pieces(start: f32, len: f32, i: usize, n: usize, gap: f32) struct { f32, f32 } {
        const count: f32 = @floatFromInt(@max(n, 1));
        const size = @max((len - gap * (count - 1)) / count, 0);
        return .{ size, start + @as(f32, @floatFromInt(i)) * (size + gap) };
    }
};

test "take cuts a strip off one side and leaves the rest" {
    var r: Rect = .{ .x = 10, .y = 20, .w = 100, .h = 50 };
    const status = r.takeBottom(10);
    try std.testing.expectEqual(Rect{ .x = 10, .y = 60, .w = 100, .h = 10 }, status);
    const side = r.takeLeft(30);
    try std.testing.expectEqual(Rect{ .x = 10, .y = 20, .w = 30, .h = 40 }, side);
    r.skipLeft(5);
    try std.testing.expectEqual(Rect{ .x = 45, .y = 20, .w = 65, .h = 40 }, r);
    const top = r.takeTop(100); // more than is left: clamps
    try std.testing.expectEqual(@as(f32, 40), top.h);
    try std.testing.expectEqual(@as(f32, 0), r.h);
    try std.testing.expectEqual(
        Rect{ .x = 11, .y = 21, .w = 8, .h = 8 },
        (Rect{ .x = 10, .y = 20, .w = 10, .h = 10 }).inset(1),
    );
}

test "the pure helpers place and split rectangles" {
    const r: Rect = .{ .x = 10, .y = 20, .w = 100, .h = 60 };
    try std.testing.expectEqual(Rect{ .x = 40, .y = 40, .w = 40, .h = 20 }, r.centered(40, 20));
    try std.testing.expectEqual(Rect{ .x = 70, .y = 20, .w = 40, .h = 20 }, r.placed(40, 20, .end, .start));
    try std.testing.expectEqual(Rect{ .x = 15, .y = 22, .w = 80, .h = 53 }, r.pad(5, 2, 15, 5));
    try std.testing.expectEqual(Rect{ .x = 65, .y = 20, .w = 45, .h = 60 }, r.column(1, 2, 10));
    try std.testing.expectEqual(Rect{ .x = 10, .y = 55, .w = 100, .h = 25 }, r.row(1, 2, 10));
    try std.testing.expectEqual(Rect{ .x = 65, .y = 55, .w = 45, .h = 25 }, r.cell(1, 1, 2, 2, 10));
    try std.testing.expectEqual(
        Rect{ .x = 50, .y = 30, .w = 20, .h = 10 },
        r.intersect(.{ .x = 50, .y = 30, .w = 20, .h = 10 }),
    );
    try std.testing.expectEqual(@as(f32, 0), r.intersect(.{ .x = 500, .y = 0, .w = 5, .h = 5 }).w);
}

test "a split gives two halves and the divider between them" {
    const r: Rect = .{ .x = 10, .y = 20, .w = 106, .h = 60 };
    const h = r.splitH(0.5, 6);
    try std.testing.expectEqual(Rect{ .x = 10, .y = 20, .w = 50, .h = 60 }, h.a);
    try std.testing.expectEqual(Rect{ .x = 60, .y = 20, .w = 6, .h = 60 }, h.gap);
    try std.testing.expectEqual(Rect{ .x = 66, .y = 20, .w = 50, .h = 60 }, h.b);
    const v = r.splitV(0.25, 0);
    try std.testing.expectEqual(Rect{ .x = 10, .y = 20, .w = 106, .h = 15 }, v.a);
    try std.testing.expectEqual(@as(f32, 0), v.gap.h);
    try std.testing.expectEqual(Rect{ .x = 10, .y = 35, .w = 106, .h = 45 }, v.b);
}

test "contains includes the top-left edge and excludes the bottom-right" {
    const r: Rect = .{ .x = 0, .y = 0, .w = 10, .h = 10 };
    try std.testing.expect(r.contains(0, 0));
    try std.testing.expect(r.contains(9.9, 9.9));
    try std.testing.expect(!r.contains(10, 5));
    try std.testing.expect(!r.contains(5, 10));
    try std.testing.expect(!r.contains(-0.1, 5));
}
