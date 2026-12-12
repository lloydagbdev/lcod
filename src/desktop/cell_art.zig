//! Box-drawing (U+2500-257F) and block (U+2580-259F) characters, drawn as shapes that fill their cell. A font draws them
//! to its own height, which is less than the row's, so lines broke at every row and blocks showed stripes. `shapes` is the
//! geometry (pure); `draw` paints it.

const std = @import("std");
const gris = @import("gris");

pub const Shape = union(enum) {
    /// A filled rectangle; `alpha` is below 255 only for the shades.
    fill: struct { rect: gris.Rect, alpha: u8 = 255 },
    /// A straight stroke: the diagonals, and the pieces of a rounded corner.
    line: struct { from: gris.Point, to: gris.Point, width: f32 },
};

/// Room for the busiest character: the four dashes, the eight double rails, or a rounded corner's arc and two ends.
pub const max_shapes = 12;
pub const Buffer = [max_shapes]Shape;

pub fn handles(cp: u21) bool {
    return cp >= 0x2500 and cp <= 0x259F;
}

/// Paints `cp` over the cell at `(x, y)`; false (nothing drawn) for a character that is the font's. The cell's edges are
/// moved to whole device pixels from their own positions, so two neighbours agree on the edge they share.
pub fn draw(canvas: *gris.Canvas, cp: u21, x: f32, y: f32, w: f32, h: f32, color: gris.Color) bool {
    if (!handles(cp)) return false;
    const x0 = canvas.snapX(steady(x));
    const y0 = canvas.snapY(steady(y));
    const cell: gris.Rect = .{ .x = x0, .y = y0, .w = canvas.snapX(steady(x + w)) - x0, .h = canvas.snapY(steady(y + h)) - y0 };
    var buf: Buffer = undefined;
    for (shapes(cp, cell, &buf)) |shape| switch (shape) {
        .fill => |f| canvas.rect(f.rect, .{ .fill = .{ .r = color.r, .g = color.g, .b = color.b, .a = @intCast(@as(u16, color.a) * f.alpha / 255) } }),
        .line => |l| canvas.line(l.from, l.to, l.width, color),
    };
    return true;
}

/// `y + h` of one row and `y` of the next are the same edge but can differ in the last bit; rounded to 1/64 they are equal,
/// so they snap to the same pixel.
fn steady(v: f32) f32 {
    return @round(v * 64) / 64;
}

const none = 0;
const light = 1;
const heavy = 2;
const double = 3;

/// The arms of U+2500-257F as `urdl` (up, right, down, left), each none, light, heavy or double. Zeros: not made of arms
/// (the dashes are given as the line they break up).
const arm_table = [128]*const [4]u8{
    "0101", "0202", "1010", "2020", "0101", "0202", "1010", "2020", "0101", "0202", "1010", "2020", "0110", "0210", "0120", "0220", // 2500
    "0011", "0012", "0021", "0022", "1100", "1200", "2100", "2200", "1001", "1002", "2001", "2002", "1110", "1210", "2110", "1120", // 2510
    "2120", "2210", "1220", "2220", "1011", "1012", "2011", "1021", "2021", "2012", "1022", "2022", "0111", "0112", "0211", "0212", // 2520
    "0121", "0122", "0221", "0222", "1101", "1102", "1201", "1202", "2101", "2102", "2201", "2202", "1111", "1112", "1211", "1212", // 2530
    "2111", "1121", "2121", "2112", "2211", "1122", "1221", "2212", "1222", "2122", "2221", "2222", "0101", "0202", "1010", "2020", // 2540
    "0303", "3030", "0310", "0130", "0330", "0013", "0031", "0033", "1300", "3100", "3300", "1003", "3001", "3003", "1310", "3130", // 2550
    "3330", "1013", "3031", "3033", "0313", "0131", "0333", "1303", "3101", "3303", "1313", "3131", "3333", "0000", "0000", "0000", // 2560
    "0000", "0000", "0000", "0000", "0001", "1000", "0100", "0010", "0002", "2000", "0200", "0020", "0201", "1020", "0102", "2010", // 2570
};

/// The strokes of one character over `cell`: `light` is the thin line's width, `cx`/`cy` where its left and top edges are.
const Pen = struct {
    cell: gris.Rect,
    buf: *Buffer,
    len: usize = 0,
    t: f32,
    cx: f32,
    cy: f32,

    fn init(cell: gris.Rect, buf: *Buffer) Pen {
        const t = @max(1, @round(cell.w / 8));
        return .{ .cell = cell, .buf = buf, .t = t, .cx = cell.x + @floor((cell.w - t) / 2), .cy = cell.y + @floor((cell.h - t) / 2) };
    }

    fn put(pen: *Pen, shape: Shape) void {
        pen.buf[pen.len] = shape;
        pen.len += 1;
    }

    /// The rectangle from `(x0, y0)` to `(x1, y1)`.
    fn box(pen: *Pen, x0: f32, y0: f32, x1: f32, y1: f32) void {
        if (x1 <= x0 or y1 <= y0) return;
        pen.put(.{ .fill = .{ .rect = .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 } } });
    }

    /// A part of the cell in eighths.
    fn eighths(pen: *Pen, left: f32, top: f32, right: f32, bottom: f32, alpha: u8) void {
        const c = pen.cell;
        const x0 = c.x + @round(c.w * left / 8);
        const x1 = c.x + @round(c.w * right / 8);
        const y0 = c.y + @round(c.h * top / 8);
        const y1 = c.y + @round(c.h * bottom / 8);
        pen.put(.{ .fill = .{ .rect = .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 }, .alpha = alpha } });
    }

    fn quadrants(pen: *Pen, top_left: bool, top_right: bool, bottom_left: bool, bottom_right: bool) void {
        if (top_left) pen.eighths(0, 0, 4, 4, 255);
        if (top_right) pen.eighths(4, 0, 8, 4, 255);
        if (bottom_left) pen.eighths(0, 4, 4, 8, 255);
        if (bottom_right) pen.eighths(4, 4, 8, 8, 255);
    }

    /// The arms, each from its edge of the cell to the middle.
    fn arms(pen: *Pen, urdl: [4]u2) void {
        for (urdl, 0..) |weight, dir| {
            if (weight == none) continue;
            if (weight == double) {
                pen.rail(urdl, dir, -1);
                pen.rail(urdl, dir, 1);
                continue;
            }
            const width = pen.t * @as(f32, weight);
            const mid = if (dir == 0 or dir == 2) pen.cy + pen.t / 2 else pen.cx + pen.t / 2;
            const far = dir == 0 or dir == 3; // the arm runs from the low edge, so it ends on the far side of the middle
            const before = (dir + 1) % 4;
            const after = (dir + 3) % 4;
            var cross: f32 = 0;
            var rails: u2 = 0;
            for ([_]usize{ before, after }) |d| {
                if (urdl[d] == double) rails += 1 else cross = @max(cross, pen.t * @as(f32, urdl[d]));
            }
            var to: f32 = undefined;
            if (rails > 0) {
                const through = urdl[(dir + 2) % 4] != none;
                const end = if (through) pen.t / 2 else if (rails == 2) -pen.t / 2 else pen.t * 1.5;
                to = if (far) @ceil(mid + end) else @floor(mid - end);
            } else {
                // flush with the edge of the widest stroke crossing (placed as `stroke` places it); a half line has none
                const w = if (cross > 0) cross else width;
                to = @floor(mid - w / 2) + if (far) w else 0;
            }
            pen.stroke(dir, 0, width, to);
        }
    }

    /// One of the two rails of a double arm, `side` -1 (left or top) or 1 (right or bottom).
    fn rail(pen: *Pen, urdl: [4]u2, dir: usize, side: i2) void {
        const vertical = dir == 0 or dir == 2;
        const same: usize = if (vertical) (if (side < 0) 3 else 1) else (if (side < 0) 0 else 2);
        const other = (same + 2) % 4;
        var end: f32 = pen.t / 2;
        if (urdl[same] == double) {
            end = -pen.t / 2; // the inner corner: stop at the near rail of the arm on this side
        } else if (urdl[other] == double) {
            end = pen.t * 1.5; // the outer corner: run on to the far rail
        } else {
            end = @max(pen.t, pen.t * @as(f32, @max(urdl[same], urdl[other]))) / 2;
        }
        const mid = if (vertical) pen.cy + pen.t / 2 else pen.cx + pen.t / 2;
        const to = if (dir == 0 or dir == 3) @ceil(mid + end) else @floor(mid - end);
        pen.stroke(dir, @as(f32, @floatFromInt(side)) * pen.t, pen.t, to);
    }

    /// A stroke of `width` along `dir` (0 up, 1 right, 2 down, 3 left), `offset` across from the middle, from the cell's edge
    /// to the coordinate `to` along it.
    fn stroke(pen: *Pen, dir: usize, offset: f32, width: f32, to: f32) void {
        const c = pen.cell;
        const mid_x = pen.cx + pen.t / 2;
        const mid_y = pen.cy + pen.t / 2;
        const across_x = @floor(mid_x + offset - width / 2);
        const across_y = @floor(mid_y + offset - width / 2);
        switch (dir) {
            0 => pen.box(across_x, c.y, across_x + width, to),
            1 => pen.box(to, across_y, c.x + c.w, across_y + width),
            2 => pen.box(across_x, to, across_x + width, c.y + c.h),
            3 => pen.box(c.x, across_y, to, across_y + width),
            else => unreachable,
        }
    }

    /// `count` dashes along a horizontal or a vertical line.
    fn dashes(pen: *Pen, vertical: bool, count: u3, width: f32) void {
        const c = pen.cell;
        const step = (if (vertical) c.h else c.w) / @as(f32, @floatFromInt(count));
        for (0..count) |i| {
            const a = @round(@as(f32, @floatFromInt(i)) * step);
            const b = a + @max(1, @round(step * 0.6));
            if (vertical) {
                const x = @floor(pen.cx + pen.t / 2 - width / 2);
                pen.box(x, c.y + a, x + width, c.y + b);
            } else {
                const y = @floor(pen.cy + pen.t / 2 - width / 2);
                pen.box(c.x + a, y, c.x + b, y + width);
            }
        }
    }

    /// A rounded corner whose two ends leave the cell `dx` across and `dy` down (each -1 or 1).
    fn arc(pen: *Pen, dx: f32, dy: f32) void {
        const c = pen.cell;
        const mid_x = pen.cx + pen.t / 2;
        const mid_y = pen.cy + pen.t / 2;
        const r = @floor(@min(c.w, c.h) / 2);
        const ox = mid_x + dx * r;
        const oy = mid_y + dy * r;
        // the straight ends, exact rectangles up to the cell's edges so they meet the next cell's line
        if (dx > 0) pen.box(ox, pen.cy, c.x + c.w, pen.cy + pen.t) else pen.box(c.x, pen.cy, ox, pen.cy + pen.t);
        if (dy > 0) pen.box(pen.cx, oy, pen.cx + pen.t, c.y + c.h) else pen.box(pen.cx, c.y, pen.cx + pen.t, oy);
        const pieces = 6;
        var from: gris.Point = .{ .x = mid_x, .y = oy };
        for (1..pieces + 1) |i| {
            const a = std.math.pi / 2.0 * @as(f32, @floatFromInt(i)) / pieces;
            const to: gris.Point = .{ .x = ox - dx * r * @cos(a), .y = oy - dy * r * @sin(a) };
            pen.put(.{ .line = .{ .from = from, .to = to, .width = pen.t } });
            from = to;
        }
    }

    fn diagonal(pen: *Pen, rising: bool) void {
        const c = pen.cell;
        pen.put(.{ .line = .{
            .from = .{ .x = c.x, .y = if (rising) c.y + c.h else c.y },
            .to = .{ .x = c.x + c.w, .y = if (rising) c.y else c.y + c.h },
            .width = pen.t,
        } });
    }
};

/// What `cp` (which `handles`) is made of, over `cell`.
pub fn shapes(cp: u21, cell: gris.Rect, buf: *Buffer) []const Shape {
    var pen: Pen = .init(cell, buf);
    switch (cp) {
        0x2504...0x250B => {
            const i = cp - 0x2504;
            const width = pen.t * @as(f32, if (i % 2 == 1) 2 else 1);
            pen.dashes(i % 4 >= 2, if (i < 4) 3 else 4, width);
        },
        0x254C...0x254F => pen.dashes(cp >= 0x254E, 2, pen.t * @as(f32, if (cp % 2 == 1) 2 else 1)),
        0x256D => pen.arc(1, 1),
        0x256E => pen.arc(-1, 1),
        0x256F => pen.arc(-1, -1),
        0x2570 => pen.arc(1, -1),
        0x2571 => pen.diagonal(true),
        0x2572 => pen.diagonal(false),
        0x2573 => {
            pen.diagonal(true);
            pen.diagonal(false);
        },
        0x2580 => pen.eighths(0, 0, 8, 4, 255), // upper half
        0x2581...0x2588 => pen.eighths(0, @floatFromInt(0x2588 - cp), 8, 8, 255), // from the bottom, an eighth at a time
        0x2589...0x258F => pen.eighths(0, 0, @floatFromInt(0x2590 - cp), 8, 255), // from the left
        0x2590 => pen.eighths(4, 0, 8, 8, 255), // right half
        0x2591...0x2593 => pen.eighths(0, 0, 8, 8, @intCast((cp - 0x2590) * 64)), // the shades
        0x2594 => pen.eighths(0, 0, 8, 1, 255),
        0x2595 => pen.eighths(7, 0, 8, 8, 255),
        0x2596 => pen.quadrants(false, false, true, false),
        0x2597 => pen.quadrants(false, false, false, true),
        0x2598 => pen.quadrants(true, false, false, false),
        0x2599 => pen.quadrants(true, false, true, true),
        0x259A => pen.quadrants(true, false, false, true),
        0x259B => pen.quadrants(true, true, true, false),
        0x259C => pen.quadrants(true, true, false, true),
        0x259D => pen.quadrants(false, true, false, false),
        0x259E => pen.quadrants(false, true, true, false),
        0x259F => pen.quadrants(false, true, true, true),
        else => {
            const spec = arm_table[cp - 0x2500];
            var urdl: [4]u2 = undefined;
            for (&urdl, spec) |*a, ch| a.* = @intCast(ch - '0');
            pen.arms(urdl);
        },
    }
    return buf[0..pen.len];
}

/// Whether the shapes paint the pixel whose top left corner is `(x, y)`; strokes are not counted.
fn painted(list: []const Shape, x: f32, y: f32) bool {
    for (list) |s| switch (s) {
        .fill => |f| if (x + 0.5 >= f.rect.x and x + 0.5 < f.rect.x + f.rect.w and y + 0.5 >= f.rect.y and y + 0.5 < f.rect.y + f.rect.h) return true,
        .line => {},
    };
    return false;
}

const test_cell: gris.Rect = .{ .x = 0, .y = 0, .w = 9, .h = 19 };

fn at(cp: u21, x: f32, y: f32) bool {
    var buf: Buffer = undefined;
    return painted(shapes(cp, test_cell, &buf), x, y);
}

test "every box and block character has a shape, and none leaves its cell" {
    var cp: u21 = 0x2500;
    while (cp <= 0x259F) : (cp += 1) {
        var buf: Buffer = undefined;
        const list = shapes(cp, test_cell, &buf);
        try std.testing.expect(list.len > 0);
        for (list) |s| switch (s) {
            .fill => |f| {
                try std.testing.expect(f.rect.x >= 0 and f.rect.y >= 0);
                try std.testing.expect(f.rect.x + f.rect.w <= test_cell.w and f.rect.y + f.rect.h <= test_cell.h);
            },
            .line => {},
        };
    }
    try std.testing.expect(!handles('a') and !handles(0x24FF) and !handles(0x25A0));
}

test "lines reach the cell's edges and blocks fill it" {
    // the thin line of a 9 wide cell is column 4, row 9
    var y: f32 = 0;
    while (y < 19) : (y += 1) try std.testing.expect(at(0x2502, 4, y)); // │
    var x: f32 = 0;
    while (x < 9) : (x += 1) try std.testing.expect(at(0x2500, x, 9)); // ─
    try std.testing.expect(at(0x2588, 0, 0) and at(0x2588, 8, 18)); // █
    try std.testing.expect(at(0x2580, 0, 0) and !at(0x2580, 0, 18)); // ▀
    try std.testing.expect(at(0x2590, 8, 18) and !at(0x2590, 0, 0)); // ▐
    try std.testing.expect(at(0x259B, 0, 0) and at(0x259B, 8, 0) and at(0x259B, 0, 18) and !at(0x259B, 8, 18)); // ▛
}

test "corners, tees and double lines join where they should" {
    // ┌: right and down from the middle, nothing left or up
    try std.testing.expect(at(0x250C, 4, 9) and at(0x250C, 8, 9) and at(0x250C, 4, 18));
    try std.testing.expect(!at(0x250C, 0, 9) and !at(0x250C, 4, 0));
    // ├
    try std.testing.expect(at(0x251C, 4, 0) and at(0x251C, 4, 18) and at(0x251C, 8, 9) and !at(0x251C, 0, 9));
    // heavy and mixed corners end flush with the stroke they turn into, no tick past it
    try std.testing.expect(!at(0x251B, 5, 8) and !at(0x251B, 5, 9) and !at(0x251B, 3, 10) and !at(0x251B, 4, 10)); // ┛
    try std.testing.expect(!at(0x250D, 3, 8)); // ┍
    // ║ is two columns with a gap, ═ two rows
    try std.testing.expect(at(0x2551, 3, 0) and at(0x2551, 5, 18) and !at(0x2551, 4, 9));
    try std.testing.expect(at(0x2550, 0, 8) and at(0x2550, 8, 10) and !at(0x2550, 4, 9));
    // ╔: an outer and an inner corner
    try std.testing.expect(at(0x2554, 3, 8) and at(0x2554, 5, 10) and !at(0x2554, 4, 9) and !at(0x2554, 3, 7));
    // ╬ keeps its middle open
    try std.testing.expect(!at(0x256C, 4, 9) and at(0x256C, 3, 0) and at(0x256C, 0, 8));
    // ╪: the single line crosses both rails
    var y: f32 = 0;
    while (y < 19) : (y += 1) try std.testing.expect(at(0x256A, 4, y));
    // ╤: it stops at the lower rail
    try std.testing.expect(at(0x2564, 4, 18) and !at(0x2564, 4, 9) and !at(0x2564, 4, 0));
}
