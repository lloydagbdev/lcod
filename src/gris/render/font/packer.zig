//! A shelf (skyline) packer for the glyph atlas. Pure logic, std only, so it is
//! unit-tested without a GPU: rectangles are placed left to right in rows, each
//! row as tall as its tallest glyph.
const std = @import("std");

/// A packed rectangle in atlas pixels.
pub const Rect = struct { x: u16, y: u16, w: u16, h: u16 };

/// A shelf packer that places glyph rectangles in rows on one page.
pub const Packer = struct {
    width: u16,
    height: u16,
    x: u16 = 0,
    y: u16 = 0,
    row_h: u16 = 0,

    pub fn init(width: u16, height: u16) Packer {
        return .{ .width = width, .height = height };
    }

    pub fn reset(self: *Packer) void {
        self.x = 0;
        self.y = 0;
        self.row_h = 0;
    }

    /// Whether a w x h rectangle could ever be placed on an empty sheet of at most
    /// `max` x `max`. A glyph that cannot must not ask for a bigger sheet.
    pub fn fitsEver(w: u32, h: u32, max: u32) bool {
        return w <= max and h <= max;
    }

    /// Places a w x h rectangle, or returns null when the atlas is full.
    pub fn add(self: *Packer, w: u16, h: u16) ?Rect {
        if (w > self.width or h > self.height) return null;
        if (self.x + w > self.width) {
            self.x = 0;
            self.y += self.row_h;
            self.row_h = 0;
        }
        if (self.y + h > self.height) return null;
        const r = Rect{ .x = self.x, .y = self.y, .w = w, .h = h };
        self.x += w;
        if (h > self.row_h) self.row_h = h;
        return r;
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "shelf packer places left to right then wraps to a new row" {
    var p = Packer.init(10, 10);
    const a = p.add(4, 3).?;
    try testing.expectEqual(@as(u16, 0), a.x);
    try testing.expectEqual(@as(u16, 0), a.y);
    const b = p.add(4, 3).?;
    try testing.expectEqual(@as(u16, 4), b.x);
    const c = p.add(4, 3).?; // does not fit next to b
    try testing.expectEqual(@as(u16, 0), c.x);
    try testing.expectEqual(@as(u16, 3), c.y);
}

test "shelf packer rejects what does not fit and never overflows" {
    var p = Packer.init(8, 4);
    try testing.expect(p.add(8, 2) != null);
    try testing.expect(p.add(8, 3) == null); // would exceed height
    try testing.expect(p.add(9, 1) == null); // wider than the atlas
    _ = p.add(8, 2);
    try testing.expect(p.add(1, 1) == null); // full
}

test "every placed rect stays inside the atlas" {
    var p = Packer.init(32, 16);
    var placed: usize = 0;
    while (p.add(7, 5)) |r| {
        try testing.expect(r.x + r.w <= 32);
        try testing.expect(r.y + r.h <= 16);
        placed += 1;
    }
    try testing.expect(placed > 0);
}

test "fitsEver: a rectangle bigger than the largest sheet never fits" {
    try testing.expect(Packer.fitsEver(2046, 2046, 2048));
    try testing.expect(Packer.fitsEver(2048, 1, 2048));
    try testing.expect(!Packer.fitsEver(2049, 10, 2048));
    try testing.expect(!Packer.fitsEver(10, 3000, 2048));
}
