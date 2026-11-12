//! Vector paths to 8-bit coverage, on the CPU. Pure Zig, std only, so it is
//! tested without a GPU. The canvas uploads the result as a mask and draws
//! it as a quad in the shape colour, the way a glyph is drawn: the edge quality
//! of a path is the edge quality of the text.
//!
//! Fill:   exact signed-area coverage (the accumulation method of font
//!         rasterizers): every pixel gets the true fraction of itself the path
//!         covers, not a sampled estimate. Non-zero-ish: `min(|winding|, 1)`.
//! Stroke: the distance to the polyline, as the renderer's own `drawSegment`
//!         shader computes it (`0.5 - (d - half_width)`), combined with `max`
//!         so the overlap of neighbouring segments never darkens an edge.
//!         Joins and caps are round.
//!
//! Coordinates are device pixels, y down. A `Rect` is the region of the
//! destination a call produces (a band of the frame), so a big path is made
//! and drawn in pieces and the scratch memory stays small.
const std = @import("std");

/// A point in path space.
pub const Pt = struct { x: f32, y: f32 };

/// One path command: move, line, quadratic, cubic or close.
pub const Cmd = union(enum) {
    move: Pt,
    line: Pt,
    quad: [2]Pt,
    cubic: [3]Pt,
    close,
};

/// An integer pixel rectangle.
pub const Rect = struct {
    x: i32,
    y: i32,
    w: u32,
    h: u32,
};

/// Flattened subpaths: all points in one list, each subpath a range of it.
pub const Flat = struct {
    pts: std.ArrayListUnmanaged(Pt) = .empty,
    subs: std.ArrayListUnmanaged(Sub) = .empty,

    pub const Sub = struct { start: u32, end: u32, closed: bool };

    pub fn deinit(self: *Flat, alloc: std.mem.Allocator) void {
        self.pts.deinit(alloc);
        self.subs.deinit(alloc);
    }

    pub fn clear(self: *Flat) void {
        self.pts.clearRetainingCapacity();
        self.subs.clearRetainingCapacity();
    }

    pub fn slice(self: *const Flat, s: Sub) []const Pt {
        return self.pts.items[s.start..s.end];
    }

    /// The bounding box of every point: `null` when empty or not finite.
    pub const Bounds = struct { x0: f32, y0: f32, x1: f32, y1: f32 };

    pub fn bounds(self: *const Flat) ?Bounds {
        if (self.pts.items.len == 0) return null;
        var b = Bounds{
            .x0 = self.pts.items[0].x,
            .y0 = self.pts.items[0].y,
            .x1 = self.pts.items[0].x,
            .y1 = self.pts.items[0].y,
        };
        for (self.pts.items) |p| {
            if (!std.math.isFinite(p.x) or !std.math.isFinite(p.y)) return null;
            b.x0 = @min(b.x0, p.x);
            b.y0 = @min(b.y0, p.y);
            b.x1 = @max(b.x1, p.x);
            b.y1 = @max(b.y1, p.y);
        }
        return b;
    }
};

/// How far a flattened curve may stray from the true one, in pixels. Well under
/// what the eye can see at the coverage precision of 8 bits.
pub const flatten_tolerance: f32 = 0.05;

/// Turns commands into polylines. `tx`, `ty`, `sx`, `sy` map the command space
/// to device pixels (the canvas transform is a translate and a scale).
pub fn flatten(
    alloc: std.mem.Allocator,
    out: *Flat,
    cmds: []const Cmd,
    sx: f32,
    sy: f32,
    tx: f32,
    ty: f32,
) !void {
    out.clear();
    var start: u32 = 0;
    var open = false;
    var cur: Pt = .{ .x = 0, .y = 0 };

    const T = struct {
        fn map(p: Pt, sx_: f32, sy_: f32, tx_: f32, ty_: f32) Pt {
            return .{ .x = tx_ + p.x * sx_, .y = ty_ + p.y * sy_ };
        }
    };

    for (cmds) |cmd| switch (cmd) {
        .move => |p| {
            if (open) try endSub(alloc, out, start, false);
            cur = T.map(p, sx, sy, tx, ty);
            start = @intCast(out.pts.items.len);
            try out.pts.append(alloc, cur);
            open = true;
        },
        .line => |p| {
            if (!open) {
                start = @intCast(out.pts.items.len);
                try out.pts.append(alloc, cur);
                open = true;
            }
            cur = T.map(p, sx, sy, tx, ty);
            try out.pts.append(alloc, cur);
        },
        .quad => |q| {
            if (!open) {
                start = @intCast(out.pts.items.len);
                try out.pts.append(alloc, cur);
                open = true;
            }
            const c = T.map(q[0], sx, sy, tx, ty);
            const e = T.map(q[1], sx, sy, tx, ty);
            try flattenQuad(alloc, out, cur, c, e);
            cur = e;
        },
        .cubic => |q| {
            if (!open) {
                start = @intCast(out.pts.items.len);
                try out.pts.append(alloc, cur);
                open = true;
            }
            const c1 = T.map(q[0], sx, sy, tx, ty);
            const c2 = T.map(q[1], sx, sy, tx, ty);
            const e = T.map(q[2], sx, sy, tx, ty);
            try flattenCubic(alloc, out, cur, c1, c2, e);
            cur = e;
        },
        .close => {
            if (open) {
                try endSub(alloc, out, start, true);
                cur = out.pts.items[start];
                open = false;
            }
        },
    };
    if (open) try endSub(alloc, out, start, false);
}

fn endSub(alloc: std.mem.Allocator, out: *Flat, start: u32, closed: bool) !void {
    try out.subs.append(alloc, .{ .start = start, .end = @intCast(out.pts.items.len), .closed = closed });
}

/// Wang's bound on the segments a Bezier of this flatness needs.
fn segmentsFor(second_diff: f32, degree_factor: f32) u32 {
    const n = @ceil(@sqrt(degree_factor * second_diff / flatten_tolerance));
    if (!(n >= 1)) return 1;
    return @intFromFloat(@min(n, 256));
}

fn flattenQuad(alloc: std.mem.Allocator, out: *Flat, p0: Pt, p1: Pt, p2: Pt) !void {
    const dd = std.math.hypot(p0.x - 2 * p1.x + p2.x, p0.y - 2 * p1.y + p2.y);
    const n = segmentsFor(dd, 0.25);
    var i: u32 = 1;
    while (i <= n) : (i += 1) {
        const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
        const u = 1 - t;
        try out.pts.append(alloc, .{
            .x = u * u * p0.x + 2 * u * t * p1.x + t * t * p2.x,
            .y = u * u * p0.y + 2 * u * t * p1.y + t * t * p2.y,
        });
    }
}

fn flattenCubic(alloc: std.mem.Allocator, out: *Flat, p0: Pt, p1: Pt, p2: Pt, p3: Pt) !void {
    const d1 = std.math.hypot(p0.x - 2 * p1.x + p2.x, p0.y - 2 * p1.y + p2.y);
    const d2 = std.math.hypot(p1.x - 2 * p2.x + p3.x, p1.y - 2 * p2.y + p3.y);
    const n = segmentsFor(@max(d1, d2), 0.75);
    var i: u32 = 1;
    while (i <= n) : (i += 1) {
        const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
        const u = 1 - t;
        const a = u * u * u;
        const b = 3 * u * u * t;
        const c = 3 * u * t * t;
        const d = t * t * t;
        try out.pts.append(alloc, .{
            .x = a * p0.x + b * p1.x + c * p2.x + d * p3.x,
            .y = a * p0.y + b * p1.y + c * p2.y + d * p3.y,
        });
    }
}

/// Reusable memory for `fill` and `stroke`, so a frame of paths allocates once.
pub const Scratch = struct {
    acc: std.ArrayListUnmanaged(f32) = .empty,
    out: std.ArrayListUnmanaged(u8) = .empty,

    pub fn deinit(self: *Scratch, alloc: std.mem.Allocator) void {
        self.acc.deinit(alloc);
        self.out.deinit(alloc);
    }
};

/// The coverage of `flat` filled, over `r`. Row-major, `r.w` bytes per row, in
/// `scratch.out`. Every subpath is filled as if closed.
pub fn fill(alloc: std.mem.Allocator, scratch: *Scratch, flat: *const Flat, r: Rect) ![]const u8 {
    const w: usize = r.w;
    const h: usize = r.h;
    const stride = w + 2; // a spare column takes what leaves on the right
    try scratch.acc.resize(alloc, stride * h);
    @memset(scratch.acc.items, 0);
    try scratch.out.resize(alloc, w * h);

    const ox: f32 = @floatFromInt(r.x);
    const oy: f32 = @floatFromInt(r.y);
    for (flat.subs.items) |s| {
        const pts = flat.slice(s);
        if (pts.len < 2) continue;
        var prev = pts[pts.len - 1]; // the closing edge
        for (pts) |p| {
            addLine(
                scratch.acc.items,
                stride,
                w,
                h,
                .{ .x = prev.x - ox, .y = prev.y - oy },
                .{ .x = p.x - ox, .y = p.y - oy },
            );
            prev = p;
        }
    }

    for (0..h) |y| {
        var sum: f32 = 0;
        const row = scratch.acc.items[y * stride ..][0..w];
        const dst = scratch.out.items[y * w ..][0..w];
        for (row, dst) |a, *d| {
            sum += a;
            d.* = toByte(@min(@abs(sum), 1.0));
        }
    }
    return scratch.out.items;
}

fn toByte(c: f32) u8 {
    return @intFromFloat(@floor(c * 255.0 + 0.5));
}

/// One edge into the accumulation buffer, split where it crosses the left and
/// right sides of the region (outside parts become vertical edges on the side,
/// which carry their winding to the pixels they lie beside).
fn addLine(acc: []f32, stride: usize, w: usize, h: usize, p0: Pt, p1: Pt) void {
    if (!std.math.isFinite(p0.x) or
        !std.math.isFinite(p0.y) or
        !std.math.isFinite(p1.x) or
        !std.math.isFinite(p1.y)) return;
    if (p0.y == p1.y) return;
    const fw: f32 = @floatFromInt(w);
    // Split at x = 0 and x = w, in order along the edge.
    var a = p0;
    var b = p1;
    var ts: [2]f32 = undefined;
    var n: usize = 0;
    const dx = b.x - a.x;
    if (dx != 0) {
        const t0 = (0 - a.x) / dx;
        const t1 = (fw - a.x) / dx;
        const lo = @min(t0, t1);
        const hi = @max(t0, t1);
        if (lo > 0 and lo < 1) {
            ts[n] = lo;
            n += 1;
        }
        if (hi > 0 and hi < 1) {
            ts[n] = hi;
            n += 1;
        }
    }
    var t_prev: f32 = 0;
    var i: usize = 0;
    while (i <= n) : (i += 1) {
        const t_next: f32 = if (i < n) ts[i] else 1;
        a = .{ .x = p0.x + dx * t_prev, .y = p0.y + (p1.y - p0.y) * t_prev };
        b = .{ .x = p0.x + dx * t_next, .y = p0.y + (p1.y - p0.y) * t_next };
        // The middle of the piece says which side of the region it is on.
        const mx = (a.x + b.x) / 2;
        if (mx < 0) {
            a.x = 0;
            b.x = 0;
        } else if (mx > fw) {
            a.x = fw;
            b.x = fw;
        } else {
            a.x = std.math.clamp(a.x, 0, fw);
            b.x = std.math.clamp(b.x, 0, fw);
        }
        accumulate(acc, stride, h, a, b);
        t_prev = t_next;
    }
}

/// font-rs's exact-area accumulation of one edge lying within `0 <= x <= w`.
fn accumulate(acc: []f32, stride: usize, h: usize, p0: Pt, p1: Pt) void {
    if (p0.y == p1.y) return;
    const dir: f32 = if (p0.y < p1.y) 1 else -1;
    const top = if (p0.y < p1.y) p0 else p1;
    const bot = if (p0.y < p1.y) p1 else p0;
    if (bot.y <= 0 or top.y >= @as(f32, @floatFromInt(h))) return; // wholly above or below the region
    const dxdy = (bot.x - top.x) / (bot.y - top.y);
    var x = top.x;
    if (top.y < 0) x -= top.y * dxdy;
    const y_start: usize = @intFromFloat(@max(0, @floor(top.y)));
    const y_end: usize = @intFromFloat(@min(@as(f32, @floatFromInt(h)), @ceil(bot.y)));
    var y = y_start;
    while (y < y_end) : (y += 1) {
        const fy: f32 = @floatFromInt(y);
        const dy = @min(fy + 1, bot.y) - @max(fy, top.y);
        const xnext = x + dxdy * dy;
        const d = dy * dir;
        // Rounding can leave a hair outside the region: pin to it.
        const fw: f32 = @floatFromInt(stride - 2);
        const x0 = std.math.clamp(@min(x, xnext), 0, fw);
        const x1 = std.math.clamp(@max(x, xnext), 0, fw);
        const x0floor = @floor(x0);
        const x0i: usize = @intFromFloat(x0floor);
        const x1ceil = @ceil(x1);
        const x1i: usize = @intFromFloat(x1ceil);
        const row = acc[y * stride ..][0..stride];
        if (x1i <= x0i + 1) {
            const xmf = 0.5 * (x0 + x1) - x0floor;
            row[x0i] += d - d * xmf;
            row[x0i + 1] += d * xmf;
        } else {
            const s = 1.0 / (x1 - x0);
            const x0f = x0 - x0floor;
            const a0 = 0.5 * s * (1.0 - x0f) * (1.0 - x0f);
            const x1f = x1 - x1ceil + 1.0;
            const am = 0.5 * s * x1f * x1f;
            row[x0i] += d * a0;
            if (x1i == x0i + 2) {
                row[x0i + 1] += d * (1.0 - a0 - am);
            } else {
                const a1 = s * (1.5 - x0f);
                row[x0i + 1] += d * (a1 - a0);
                var xi = x0i + 2;
                while (xi < x1i - 1) : (xi += 1) row[xi] += d * s;
                const a2 = a1 + @as(f32, @floatFromInt(x1i - x0i - 3)) * s;
                row[x1i - 1] += d * (1.0 - a2 - am);
            }
            row[x1i] += d * am;
        }
        x = xnext;
    }
}

/// The coverage of `flat` stroked `width` pixels wide, over `r` (round joins
/// and caps). A subpath of one point is a dot.
pub fn stroke(
    alloc: std.mem.Allocator,
    scratch: *Scratch,
    flat: *const Flat,
    width: f32,
    r: Rect,
) ![]const u8 {
    const w: usize = r.w;
    const h: usize = r.h;
    try scratch.out.resize(alloc, w * h);
    @memset(scratch.out.items, 0);
    const hw = @max(width, 1.0) / 2;
    const ox: f32 = @floatFromInt(r.x);
    const oy: f32 = @floatFromInt(r.y);

    for (flat.subs.items) |s| {
        const pts = flat.slice(s);
        if (pts.len == 0) continue;
        if (pts.len == 1) {
            capsule(
                scratch.out.items,
                w,
                h,
                .{ .x = pts[0].x - ox, .y = pts[0].y - oy },
                .{ .x = pts[0].x - ox, .y = pts[0].y - oy },
                hw,
            );
            continue;
        }
        var i: usize = 1;
        while (i < pts.len) : (i += 1) {
            capsule(
                scratch.out.items,
                w,
                h,
                .{ .x = pts[i - 1].x - ox, .y = pts[i - 1].y - oy },
                .{ .x = pts[i].x - ox, .y = pts[i].y - oy },
                hw,
            );
        }
        if (s.closed and pts.len > 2) {
            capsule(
                scratch.out.items,
                w,
                h,
                .{ .x = pts[pts.len - 1].x - ox, .y = pts[pts.len - 1].y - oy },
                .{ .x = pts[0].x - ox, .y = pts[0].y - oy },
                hw,
            );
        }
    }
    return scratch.out.items;
}

/// One capsule (a segment with round ends) into `buf` with `max`.
fn capsule(buf: []u8, w: usize, h: usize, a: Pt, b: Pt, hw: f32) void {
    if (!std.math.isFinite(a.x) or
        !std.math.isFinite(a.y) or
        !std.math.isFinite(b.x) or
        !std.math.isFinite(b.y)) return;
    const reach = hw + 1.0; // beyond this the coverage is zero
    const y_lo: i64 = @intFromFloat(@max(0, @floor(@min(a.y, b.y) - reach)));
    const y_hi: i64 = @intFromFloat(@min(@as(f32, @floatFromInt(h)), @ceil(@max(a.y, b.y) + reach)));
    const bax = b.x - a.x;
    const bay = b.y - a.y;
    const len2 = bax * bax + bay * bay;
    var y = y_lo;
    while (y < y_hi) : (y += 1) {
        const py = @as(f32, @floatFromInt(y)) + 0.5;
        // The x extent of the segment within this row's band, widened by reach.
        var xa = @min(a.x, b.x);
        var xb = @max(a.x, b.x);
        if (bay != 0) {
            const t0 = std.math.clamp((py - reach - a.y) / bay, 0, 1);
            const t1 = std.math.clamp((py + reach - a.y) / bay, 0, 1);
            const x0 = a.x + bax * t0;
            const x1 = a.x + bax * t1;
            xa = @min(x0, x1);
            xb = @max(x0, x1);
        }
        const x_lo: i64 = @intFromFloat(@max(0, @floor(xa - reach)));
        const x_hi: i64 = @intFromFloat(@min(@as(f32, @floatFromInt(w)), @ceil(xb + reach)));
        var x = x_lo;
        while (x < x_hi) : (x += 1) {
            const px = @as(f32, @floatFromInt(x)) + 0.5;
            const pax = px - a.x;
            const pay = py - a.y;
            const t = if (len2 > 1e-12) std.math.clamp((pax * bax + pay * bay) / len2, 0, 1) else 0;
            const d = std.math.hypot(pax - bax * t, pay - bay * t);
            const cov = std.math.clamp(0.5 - (d - hw), 0, 1);
            if (cov <= 0) continue;
            const v = toByte(cov);
            const cell = &buf[@as(usize, @intCast(y)) * w + @as(usize, @intCast(x))];
            if (v > cell.*) cell.* = v;
        }
    }
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn total(px: []const u8) f64 {
    var s: f64 = 0;
    for (px) |v| s += @as(f64, @floatFromInt(v)) / 255.0;
    return s;
}

fn polyFlat(alloc: std.mem.Allocator, pts: []const Pt) !Flat {
    var f = Flat{};
    errdefer f.deinit(alloc);
    try f.pts.appendSlice(alloc, pts);
    try f.subs.append(alloc, .{ .start = 0, .end = @intCast(pts.len), .closed = true });
    return f;
}

test "a pixel-aligned rectangle is exactly covered, with nothing outside" {
    const a = testing.allocator;
    var sc = Scratch{};
    defer sc.deinit(a);
    var f = try polyFlat(a, &.{
        .{ .x = 2, .y = 1 },
        .{ .x = 6, .y = 1 },
        .{ .x = 6, .y = 4 },
        .{ .x = 2, .y = 4 },
    });
    defer f.deinit(a);
    const px = try fill(a, &sc, &f, .{ .x = 0, .y = 0, .w = 8, .h = 6 });
    for (0..6) |y| for (0..8) |x| {
        const inside = x >= 2 and x < 6 and y >= 1 and y < 4;
        try testing.expectEqual(@as(u8, if (inside) 255 else 0), px[y * 8 + x]);
    };
}

test "a half-pixel edge covers half a pixel" {
    const a = testing.allocator;
    var sc = Scratch{};
    defer sc.deinit(a);
    var f = try polyFlat(a, &.{
        .{ .x = 1.5, .y = 0 },
        .{ .x = 4, .y = 0 },
        .{ .x = 4, .y = 2 },
        .{ .x = 1.5, .y = 2 },
    });
    defer f.deinit(a);
    const px = try fill(a, &sc, &f, .{ .x = 0, .y = 0, .w = 6, .h = 2 });
    try testing.expectEqual(@as(u8, 128), px[1]);
    try testing.expectEqual(@as(u8, 255), px[2]);
}

test "winding direction does not change the coverage" {
    const a = testing.allocator;
    var sc = Scratch{};
    defer sc.deinit(a);
    const tri = [_]Pt{ .{ .x = 1.3, .y = 0.7 }, .{ .x = 9.1, .y = 2.2 }, .{ .x = 4.4, .y = 8.6 } };
    var f1 = try polyFlat(a, &tri);
    defer f1.deinit(a);
    const first = try a.dupe(u8, try fill(a, &sc, &f1, .{ .x = 0, .y = 0, .w = 12, .h = 10 }));
    defer a.free(first);
    const rev = [_]Pt{ tri[2], tri[1], tri[0] };
    var f2 = try polyFlat(a, &rev);
    defer f2.deinit(a);
    const second = try fill(a, &sc, &f2, .{ .x = 0, .y = 0, .w = 12, .h = 10 });
    try testing.expectEqualSlices(u8, first, second);
    // and the area is the triangle's: |cross| / 2
    const area = @abs(
        (tri[1].x - tri[0].x) * (tri[2].y - tri[0].y) -
            (tri[2].x - tri[0].x) * (tri[1].y - tri[0].y),
    ) / 2;
    try testing.expectApproxEqAbs(@as(f64, area), total(second), 0.05);
}

test "a circle from four cubics has the area of a circle" {
    const a = testing.allocator;
    var sc = Scratch{};
    defer sc.deinit(a);
    var f = Flat{};
    defer f.deinit(a);
    const r: f32 = 20;
    const cx: f32 = 25.3;
    const cy: f32 = 24.7;
    const k: f32 = 0.5522847;
    try flatten(a, &f, &.{
        .{ .move = .{ .x = cx + r, .y = cy } },
        .{ .cubic = .{
            .{ .x = cx + r, .y = cy + r * k },
            .{ .x = cx + r * k, .y = cy + r },
            .{ .x = cx, .y = cy + r },
        } },
        .{ .cubic = .{
            .{ .x = cx - r * k, .y = cy + r },
            .{ .x = cx - r, .y = cy + r * k },
            .{ .x = cx - r, .y = cy },
        } },
        .{ .cubic = .{
            .{ .x = cx - r, .y = cy - r * k },
            .{ .x = cx - r * k, .y = cy - r },
            .{ .x = cx, .y = cy - r },
        } },
        .{ .cubic = .{
            .{ .x = cx + r * k, .y = cy - r },
            .{ .x = cx + r, .y = cy - r * k },
            .{ .x = cx + r, .y = cy },
        } },
        .close,
    }, 1, 1, 0, 0);
    const px = try fill(a, &sc, &f, .{ .x = 0, .y = 0, .w = 50, .h = 50 });
    const want = std.math.pi * r * r;
    try testing.expectApproxEqRel(@as(f64, want), total(px), 0.003);
}

test "a region that cuts a shape sees the same pixels as the whole" {
    const a = testing.allocator;
    var sc = Scratch{};
    defer sc.deinit(a);
    var f = try polyFlat(a, &.{
        .{ .x = -5, .y = -3 },
        .{ .x = 14.5, .y = 2.5 },
        .{ .x = 9, .y = 17 },
        .{ .x = -2.5, .y = 11 },
    });
    defer f.deinit(a);
    const whole = try a.dupe(u8, try fill(a, &sc, &f, .{ .x = -6, .y = -4, .w = 24, .h = 24 }));
    defer a.free(whole);
    // the part x in [0, 10), y in [2, 12) of it, made on its own
    const part = try fill(a, &sc, &f, .{ .x = 0, .y = 2, .w = 10, .h = 10 });
    for (0..10) |y| for (0..10) |x| {
        const wi = (y + 2 + 4) * 24 + (x + 0 + 6);
        try testing.expectEqual(whole[wi], part[y * 10 + x]);
    };
}

test "a horizontal stroke has width times length, soft only at its ends" {
    const a = testing.allocator;
    var sc = Scratch{};
    defer sc.deinit(a);
    var f = Flat{};
    defer f.deinit(a);
    try flatten(a, &f, &.{ .{ .move = .{ .x = 5, .y = 5 } }, .{ .line = .{ .x = 25, .y = 5 } } }, 1, 1, 0, 0);
    const px = try stroke(a, &sc, &f, 2, .{ .x = 0, .y = 0, .w = 32, .h = 10 });
    // 2 px wide, centred on the pixel boundary y = 5: rows 4 and 5 are full
    try testing.expectEqual(@as(u8, 255), px[4 * 32 + 15]);
    try testing.expectEqual(@as(u8, 255), px[5 * 32 + 15]);
    try testing.expectEqual(@as(u8, 0), px[2 * 32 + 15]);
    // length 20 + the two round caps (a disc of radius 1)
    try testing.expectApproxEqAbs(@as(f64, 20 * 2 + std.math.pi), total(px), 0.2);
}

test "overlapping stroke segments do not darken the edge" {
    const a = testing.allocator;
    var sc = Scratch{};
    defer sc.deinit(a);
    // the same line as one segment and as many: identical coverage
    var one = Flat{};
    defer one.deinit(a);
    try flatten(a, &one, &.{
        .{ .move = .{ .x = 3.3, .y = 4.4 } },
        .{ .line = .{ .x = 28.1, .y = 9.6 } },
    }, 1, 1, 0, 0);
    const first = try a.dupe(u8, try stroke(a, &sc, &one, 1.5, .{ .x = 0, .y = 0, .w = 32, .h = 14 }));
    defer a.free(first);
    var many = Flat{};
    defer many.deinit(a);
    try many.pts.append(a, .{ .x = 3.3, .y = 4.4 });
    var i: usize = 1;
    while (i <= 20) : (i += 1) {
        const t = @as(f32, @floatFromInt(i)) / 20;
        try many.pts.append(a, .{ .x = 3.3 + (28.1 - 3.3) * t, .y = 4.4 + (9.6 - 4.4) * t });
    }
    try many.subs.append(a, .{ .start = 0, .end = 21, .closed = false });
    const second = try stroke(a, &sc, &many, 1.5, .{ .x = 0, .y = 0, .w = 32, .h = 14 });
    for (first, second) |p, q| try testing.expect(@abs(@as(i32, p) - @as(i32, q)) <= 1);
}

test "non-finite points are ignored, not drawn" {
    const a = testing.allocator;
    var sc = Scratch{};
    defer sc.deinit(a);
    var f = try polyFlat(a, &.{
        .{ .x = 0, .y = 0 },
        .{ .x = std.math.inf(f32), .y = 3 },
        .{ .x = 4, .y = 4 },
    });
    defer f.deinit(a);
    try testing.expect(f.bounds() == null);
    const px = try fill(a, &sc, &f, .{ .x = 0, .y = 0, .w = 6, .h = 6 });
    try testing.expectEqual(@as(usize, 36), px.len);
}
