//! `Canvas`: 2D drawing on a GPU surface: rectangles and shapes with soft edges, lines, polygons and
//! paths, clipping, a transform, and text. Coordinates are logical pixels; `begin` takes the device
//! pixels per logical pixel and everything after is scaled by it, so a rectangle, a border and a glyph
//! are sharp at any scale.
//!
//! One vocabulary: `rect`, `line`, `fillCircle`, `fillPolygon`, `fillPath` / `strokePath`, `textAt` /
//! `textIn`, `pushClip` / `popClip`, and `save` / `restore` / `translate` / `scale`. There is no second
//! set of names on a wrapper type. Fonts are never null: they are loaded here (`loadFont`,
//! `loadSystemFont`) or borrowed from the context.
//!
//! The transform is a translate and a scale (no rotation); `save` / `restore` keep it with the clip.
//! Shapes and glyphs go through the surface's renderer; paths and polygons are made into coverage on
//! the CPU (`raster.zig`) and drawn as a quad, so their edges are as soft as the text's.
const std = @import("std");
const gpu = @import("../gpu.zig");
const rasterizer = @import("../font/rasterizer.zig");
const atlas = @import("../font/atlas.zig");
const geom = @import("../../geom.zig");
const raster = @import("raster.zig");
const clip_mod = @import("clip.zig");
const font_mod = @import("font.zig");
const path_mod = @import("path.zig");
const color_mod = @import("color.zig");

/// A rectangle in logical pixels.
pub const Rect = geom.Rect;
/// A point in logical pixels.
pub const Point = geom.Point;
/// Start, centre or end alignment.
pub const Align = geom.Align;
/// An 8-bit RGBA colour.
pub const Color = color_mod.Color;
/// A loaded face: glyphs, metrics and fallbacks, borrowed from the canvas that loaded it.
pub const Font = font_mod.Font;
/// A glyph id: the font slot above the 16-bit glyph index.
pub const GlyphId = font_mod.GlyphId;
/// A vector path that can be filled or stroked.
pub const Path = path_mod.Path;
/// The surface this canvas draws on.
pub const Surface = gpu.Surface;

/// How `rect` paints: a fill, an outline, or both. A `stroke` is drawn along the inside edge,
/// `stroke_width` thick.
pub const RectStyle = struct {
    fill: ?Color = null,
    stroke: ?Color = null,
    radius: f32 = 0,
    stroke_width: f32 = 1,
};

/// Where a line of text sits inside a rectangle.
pub const TextPlace = struct { h: Align = .start, v: Align = .center };

/// Translate and scale: a device point is `t + p * s`.
const Transform = struct { tx: f32 = 0, ty: f32 = 0, sx: f32 = 1, sy: f32 = 1 };

/// What `save` keeps and `restore` brings back.
const Saved = struct { t: Transform, clip: ?clip_mod.Clip };

const stack_depth = 64;

/// Text up to this size (device pixels per em) is snapped to whole pixels; larger text keeps
/// fractional positions.
const small_text_px: f32 = 40.0;

/// @hide-fields
/// 2D drawing on a GPU surface: shapes, paths, clipping, a translate-and-scale transform, and text.
/// Coordinates are logical pixels; `begin` sets the device scale for the frame.
pub const Canvas = struct {
    alloc: std.mem.Allocator,
    surface: *Surface,
    fonts: font_mod.Shared,
    open_fonts: std.ArrayList(*Font) = .empty,
    t: Transform = .{},
    /// The clip in force, in device pixels, or none (the whole surface).
    clip: ?clip_mod.Clip = null,
    stack: [stack_depth]Saved = undefined,
    sp: usize = 0,
    /// Memory for turning paths into coverage, reused across paths and frames.
    flat: raster.Flat = .{},
    scratch: raster.Scratch = .{},
    /// The path `fillPolygon` builds, reused so a polygon call needs no allocator from the caller.
    poly: Path = .{},

    /// Heap-allocated: fonts keep a pointer into it. The surface must outlive the canvas.
    pub fn create(alloc: std.mem.Allocator, surface: *Surface) !*Canvas {
        const c = try alloc.create(Canvas);
        errdefer alloc.destroy(c);
        const rast = try rasterizer.Rasterizer.init();
        c.* = .{
            .alloc = alloc,
            .surface = surface,
            .fonts = .{
                .alloc = alloc,
                .rast = rast,
                .atlas = atlas.Atlas.init(
                    &surface.renderer,
                    atlas.page_size,
                    atlas.default_max_pages,
                ),
            },
        };
        return c;
    }

    /// Frees the fonts still open, the scratch memory and the canvas itself; the surface must outlive it.
    pub fn destroy(self: *Canvas) void {
        // `unloadFont` swap-removes from the list: always take the first
        while (self.open_fonts.items.len > 0) self.unloadFont(self.open_fonts.items[0]);
        self.open_fonts.deinit(self.alloc);
        self.flat.deinit(self.alloc);
        self.scratch.deinit(self.alloc);
        self.poly.deinit(self.alloc);
        self.fonts.atlas.deinit(self.alloc);
        self.fonts.rast.deinit();
        self.alloc.destroy(self);
    }

    // ---- frame ----

    /// Starts a frame. `ratio` is device pixels per logical pixel (the window's scale). Returns false for a
    /// zero-sized window, which has nothing to draw on.
    pub fn begin(self: *Canvas, ratio: f32) bool {
        if (!self.surface.begin()) return false;
        const r = if (ratio > 0) ratio else 1;
        self.t = .{ .sx = r, .sy = r };
        self.sp = 0;
        self.clip = null; // a frame starts unclipped, whatever the last one left
        self.surface.corner_radius = 0; // rounded window corners are asked for again by whoever draws them
        self.fonts.atlas.beginFrame(); // pages nobody drew from for a long time go back
        return true;
    }

    /// Finishes the frame and presents it.
    pub fn end(self: *Canvas) void {
        self.surface.end();
    }

    /// Whole-window opacity, applied to each finished frame (1.0 = opaque).
    pub fn setOpacity(self: *Canvas, opacity: f32) void {
        self.surface.opacity = opacity;
    }

    /// Rounds the window's corners (logical pixels; 0 is square): at the end of every frame they are cut to
    /// transparent with an anti-aliased edge. For a window without a system frame.
    pub fn setWindowCorners(self: *Canvas, radius: f32) void {
        self.surface.corner_radius = if (radius > 0) radius * self.t.sx else 0;
    }

    // ---- transform and clip ----

    /// Pushes the transform and the clip; `restore` brings them back. Does nothing past the stack's depth.
    pub fn save(self: *Canvas) void {
        if (self.sp >= self.stack.len) return;
        self.stack[self.sp] = .{ .t = self.t, .clip = self.clip };
        self.sp += 1;
    }

    /// Restores the transform and clip from the matching `save`; does nothing when none is saved.
    pub fn restore(self: *Canvas) void {
        if (self.sp == 0) return;
        self.sp -= 1;
        self.t = self.stack[self.sp].t;
        const was = self.clip;
        self.clip = self.stack[self.sp].clip;
        if (!clipEql(was, self.clip)) self.applyClip();
    }

    /// Moves the origin by `(dx, dy)` logical pixels, in the current scale.
    pub fn translate(self: *Canvas, dx: f32, dy: f32) void {
        self.t.tx += dx * self.t.sx;
        self.t.ty += dy * self.t.sy;
    }

    /// Multiplies the scale by `(sx, sy)`; sizes and distances drawn after this are multiplied too.
    pub fn scale(self: *Canvas, sx: f32, sy: f32) void {
        self.t.sx *= sx;
        self.t.sy *= sy;
    }

    /// What is drawn until `popClip` shows only inside `r` (and any clip already in force).
    pub fn pushClip(self: *Canvas, r: Rect) void {
        self.save();
        self.clipRect(r);
    }

    /// Lifts the clip and transform pushed by the matching `pushClip`.
    pub fn popClip(self: *Canvas) void {
        self.restore();
    }

    /// Narrows the clip to `r` (under the transform): what is drawn afterwards shows only inside it and
    /// inside any clip already in force. `restore` brings back the clip from the matching `save`.
    pub fn clipRect(self: *Canvas, r: Rect) void {
        const p = self.xf(r.x, r.y);
        const c = clip_mod.Clip.fromRect(p.x, p.y, r.w * self.t.sx, r.h * self.t.sy);
        self.clip = if (self.clip) |old| old.intersect(c) else c;
        self.applyClip();
    }

    fn clipEql(a: ?clip_mod.Clip, b: ?clip_mod.Clip) bool {
        if (a == null or b == null) return a == null and b == null;
        return std.meta.eql(a.?, b.?);
    }

    fn applyClip(self: *Canvas) void {
        const r = &self.surface.renderer;
        if (self.clip) |c| {
            r.setClip(
                @floatFromInt(c.x0),
                @floatFromInt(c.y0),
                @floatFromInt(c.width()),
                @floatFromInt(c.height()),
            );
        } else r.clearClip();
    }

    fn xf(self: *const Canvas, x: f32, y: f32) Point {
        return .{ .x = self.t.tx + x * self.t.sx, .y = self.t.ty + y * self.t.sy };
    }

    // ---- shapes ----

    /// A rectangle: filled, outlined, or both (the outline is drawn over the fill). `radius` rounds the
    /// corners.
    pub fn rect(self: *Canvas, r: Rect, style: RectStyle) void {
        if (style.fill) |f| self.fillRect(r, style.radius, f);
        if (style.stroke) |s| self.strokeRect(r, style.radius, style.stroke_width, s);
    }

    fn fillRect(self: *Canvas, r: Rect, radius: f32, color: Color) void {
        const gl = &self.surface.renderer;
        const p = self.xf(r.x, r.y);
        const w = r.w * self.t.sx;
        const h = r.h * self.t.sy;
        const rr = @min(radius * self.t.sx, @min(w, h) / 2);
        if (rr <= 0.5 or w <= 0 or h <= 0) {
            gl.fillRect(p.x, p.y, w, h, toGpu(color));
        } else gl.drawRoundRect(p.x, p.y, w, h, rr, 0, toGpu(color));
    }

    fn strokeRect(self: *Canvas, r: Rect, radius: f32, width: f32, color: Color) void {
        if (width <= 0) return; // the renderer reads a ring of width 0 as a filled shape
        const gl = &self.surface.renderer;
        const p = self.xf(r.x, r.y);
        const w = r.w * self.t.sx;
        const h = r.h * self.t.sy;
        const t = width * self.t.sx;
        const c = toGpu(color);
        const rr = @min(radius * self.t.sx, @min(w, h) / 2);
        if (rr > 0.5) {
            gl.drawRoundRect(p.x, p.y, w, h, rr, t, c);
            return;
        }
        // square corners: four crisp edges
        gl.fillRect(p.x, p.y, w, t, c);
        gl.fillRect(p.x, p.y + h - t, w, t, c);
        gl.fillRect(p.x, p.y, t, h, c);
        gl.fillRect(p.x + w - t, p.y, t, h, c);
    }

    /// Fills a circle of `radius` logical pixels around `center`, with soft edges.
    pub fn fillCircle(self: *Canvas, center: Point, radius: f32, color: Color) void {
        self.fillRect(
            .{ .x = center.x - radius, .y = center.y - radius, .w = radius * 2, .h = radius * 2 },
            radius,
            color,
        );
    }

    /// A line with round caps, at least one device pixel wide.
    pub fn line(self: *Canvas, from: Point, to: Point, width: f32, color: Color) void {
        const a = self.xf(from.x, from.y);
        const b = self.xf(to.x, to.y);
        self.surface.renderer.drawSegment(
            a.x,
            a.y,
            b.x,
            b.y,
            @max(width * self.t.sx, 1.0),
            true,
            toGpu(color),
        );
    }

    /// A filled polygon through `points` (a triangle is three of them). Needs no allocator from the
    /// caller; if the canvas cannot grow its scratch path, nothing is drawn.
    pub fn fillPolygon(self: *Canvas, points: []const Point, color: Color) void {
        self.poly.clear();
        self.poly.polygon(self.alloc, @ptrCast(points)) catch return;
        self.fillPath(&self.poly, color);
    }

    // ---- paths ----

    /// Fills `path` in `color`; draws nothing when its scratch memory cannot grow.
    pub fn fillPath(self: *Canvas, path: *const Path, color: Color) void {
        self.paintPath(path, color, null);
    }

    /// Outlines `path` with `width` logical pixels (at least one device pixel) in `color`; draws nothing
    /// when its scratch memory cannot grow.
    pub fn strokePath(self: *Canvas, path: *const Path, width: f32, color: Color) void {
        self.paintPath(path, color, @max(width * self.t.sx, 1.0));
    }

    /// Flattens `path` under the transform and draws its fill (`width` null) or its outline, in bands the
    /// renderer's coverage texture can hold.
    fn paintPath(self: *Canvas, path: *const Path, color: Color, width: ?f32) void {
        raster.flatten(
            self.alloc,
            &self.flat,
            path.cmds.items,
            self.t.sx,
            self.t.sy,
            self.t.tx,
            self.t.ty,
        ) catch return;
        const b = self.flat.bounds() orelse return;
        // the coverage falloff reaches past the geometry
        const margin = (if (width) |wd| wd / 2 else 0) + 1.5;
        // only the part on the surface is made
        const x0: i32 = @intFromFloat(@max(0, @floor(b.x0 - margin)));
        const y0: i32 = @intFromFloat(@max(0, @floor(b.y0 - margin)));
        const x1: i32 = @intFromFloat(@min(@as(f32, @floatFromInt(self.surface.w)), @ceil(b.x1 + margin)));
        const y1: i32 = @intFromFloat(@min(@as(f32, @floatFromInt(self.surface.h)), @ceil(b.y1 + margin)));
        if (x1 <= x0 or y1 <= y0) return;

        const max_w: i32 = @intCast(gpu.Renderer.coverage_max_w);
        const max_h: i32 = @intCast(gpu.Renderer.coverage_max_h);
        var by = y0;
        while (by < y1) : (by += max_h) {
            var bx = x0;
            while (bx < x1) : (bx += max_w) {
                const r: raster.Rect = .{
                    .x = bx,
                    .y = by,
                    .w = @intCast(@min(x1 - bx, max_w)),
                    .h = @intCast(@min(y1 - by, max_h)),
                };
                const mask = (if (width) |wd|
                    raster.stroke(self.alloc, &self.scratch, &self.flat, wd, r)
                else
                    raster.fill(self.alloc, &self.scratch, &self.flat, r)) catch return;
                self.surface.renderer.drawCoverage(r.x, r.y, r.w, r.h, mask, toGpu(color));
            }
        }
    }

    // ---- fonts and text ----

    /// Loads the font at `path` at `size` pixels. Owned by the canvas: freed with `unloadFont` or `destroy`.
    pub fn loadFont(self: *Canvas, path: [:0]const u8, size: f32) !*Font {
        return self.track(try Font.load(&self.fonts, path, 0, size));
    }

    /// Loads the installed font that best matches a family name ("monospace", "Noto Sans"). Fails where there
    /// is no lookup (Windows, today): give a file there.
    pub fn loadSystemFont(self: *Canvas, family: [:0]const u8, bold: bool, italic: bool, size: f32) !*Font {
        var buf: [1024]u8 = undefined;
        const found = rasterizer.findFamily(&buf, family, bold, italic) orelse return error.FontNotFound;
        return self.track(try Font.load(&self.fonts, found.path, found.index, size));
    }

    fn track(self: *Canvas, f: *Font) !*Font {
        self.open_fonts.append(self.alloc, f) catch |e| {
            f.destroy(); // untracked it could never be freed with the canvas
            return e;
        };
        return f;
    }

    /// Frees a font loaded by this canvas and drops it from the fallbacks of the others.
    pub fn unloadFont(self: *Canvas, font: *Font) void {
        for (self.open_fonts.items, 0..) |x, i| {
            if (x == font) {
                _ = self.open_fonts.swapRemove(i);
                break;
            }
        }
        for (self.open_fonts.items) |x| x.dropFallback(font);
        font.destroy();
    }

    /// One glyph with its pen at `(x, baseline)`. A codepoint the font lacks is skipped.
    pub fn glyphAt(self: *Canvas, font: *Font, cp: u21, x: f32, baseline: f32, color: Color) void {
        if (font.glyphFor(cp)) |gid| self.drawGlyphId(font, gid, x, baseline, color);
    }

    /// `x` moved to the nearest whole device pixel, in logical pixels. Text laid out glyph by glyph (cells of a
    /// grid) starts from a snapped origin, so that which glyph rounds up does not change as the origin moves.
    pub fn snapX(self: *const Canvas, x: f32) f32 {
        return (@round(self.t.tx + x * self.t.sx) - self.t.tx) / self.t.sx;
    }

    /// `y` moved to the nearest whole device pixel, in logical pixels.
    pub fn snapY(self: *const Canvas, y: f32) f32 {
        return (@round(self.t.ty + y * self.t.sy) - self.t.ty) / self.t.sy;
    }

    /// A line of UTF-8 text with the first pen at `(x, baseline)`; each glyph advances by the font.
    pub fn textAt(self: *Canvas, font: *Font, text: []const u8, x_: f32, baseline: f32, color: Color) void {
        var x = x_;
        // Small text is placed glyph by glyph on whole pixels. If the line's origin were fractional, which
        // glyph rounds up would change as the line moves (a pane being resized) and the gaps would crawl. A
        // whole-pixel origin keeps the pattern fixed: the line moves as one piece, in whole-pixel steps.
        if (font.em * self.t.sx <= small_text_px)
            x = self.snapX(x);
        var pen: f32 = 0;
        var view = std.unicode.Utf8View.init(text) catch return;
        var it = view.iterator();
        while (it.nextCodepoint()) |cp| {
            self.glyphAt(font, cp, x + pen, baseline, color);
            pen += font.advanceOf(cp);
        }
    }

    /// One line of text placed inside `r`: `place.h` across, `place.v` down.
    pub fn textIn(
        self: *Canvas,
        font: *Font,
        text: []const u8,
        r: Rect,
        place: TextPlace,
        color: Color,
    ) void {
        const w = font.measure(text);
        self.textAt(font, text, place_x(place.h, r, w), font.baselineIn(r, place.v), color);
    }

    fn place_x(a: Align, r: Rect, w: f32) f32 {
        return a.pos(r.x, r.w, w);
    }

    fn drawGlyphId(self: *Canvas, font: *Font, gid: GlyphId, x: f32, baseline: f32, color: Color) void {
        const slot: usize = @intCast(gid >> 16);
        const ff = if (slot == 0) font else (font.fallbacks[slot - 1] orelse return).font;
        // Rasterized at the size it is drawn, so a scale or a zoom keeps text sharp (the bitmap is never
        // stretched). `g` is in those pixels.
        const em = ff.em * self.t.sx;
        const g = ff.cache.get(@intCast(gid & 0xffff), em);
        if (g.blank or g.w <= 0) return;
        const o = self.xf(x, baseline);
        const px = o.x + g.left;
        const py = o.y + g.top;
        // Small text is snapped to whole pixels: subpixel coverage is only valid at the pixel phase it was
        // rasterized for. Large (smooth grayscale) text keeps its fractional position so curves stay smooth.
        const snap = em <= small_text_px;
        self.surface.renderer.drawLcd(
            ff.cache.textureOf(g),
            if (snap) @round(px) else px,
            if (snap) @round(py) else py,
            g.w,
            g.h,
            g.uv,
            toGpu(color),
        );
    }
};

fn toGpu(c: Color) gpu.Color {
    return .{
        .r = @as(f32, @floatFromInt(c.r)) / 255.0,
        .g = @as(f32, @floatFromInt(c.g)) / 255.0,
        .b = @as(f32, @floatFromInt(c.b)) / 255.0,
        .a = @as(f32, @floatFromInt(c.a)) / 255.0,
    };
}

// ---- tests ---------------------------------------------------------------------------------------
// These draw on a headless surface and read the pixels back; they skip where there is no EGL.

fn pixel(px: []const u8, w: usize, x: usize, y: usize) [4]u8 {
    return px[(y * w + x) * 4 ..][0..4].*;
}

const white: Color = .{ .r = 255, .g = 255, .b = 255 };
const on = [4]u8{ 255, 255, 255, 255 };
const off = [4]u8{ 0, 0, 0, 255 };

fn headless(w: c_int, h: c_int) !struct { s: *Surface, c: *Canvas } {
    const s = Surface.create(std.testing.allocator, .headless, w, h) catch return error.SkipZigTest;
    errdefer s.destroy();
    const c = try Canvas.create(std.testing.allocator, s);
    return .{ .s = s, .c = c };
}

test "shapes, borders and the transform land where they are told" {
    const h = try headless(64, 64);
    defer h.s.destroy();
    defer h.c.destroy();
    const c = h.c;

    try std.testing.expect(c.begin(1));
    c.rect(.{ .x = 2, .y = 2, .w = 10, .h = 10 }, .{ .fill = white });
    c.rect(
        .{ .x = 20, .y = 2, .w = 12, .h = 12 },
        .{ .stroke = white, .stroke_width = 2 },
    ); // a frame: the middle stays empty
    c.save();
    c.translate(40, 40);
    c.rect(.{ .x = 0, .y = 0, .w = 6, .h = 6 }, .{ .fill = white }); // at (40, 40) after the translate
    c.restore();
    c.rect(.{ .x = 0, .y = 50, .w = 4, .h = 4 }, .{ .fill = white }); // the transform is back to the identity
    c.end();

    var px: [64 * 64 * 4]u8 = undefined;
    try h.s.readPixels(&px);
    try std.testing.expectEqual(on, pixel(&px, 64, 5, 5));
    try std.testing.expectEqual(off, pixel(&px, 64, 15, 5));
    try std.testing.expectEqual(on, pixel(&px, 64, 21, 8)); // the frame's left edge
    try std.testing.expectEqual(off, pixel(&px, 64, 26, 8)); // inside the frame
    try std.testing.expectEqual(on, pixel(&px, 64, 42, 42));
    try std.testing.expectEqual(off, pixel(&px, 64, 5, 45)); // not where the translated rect would be at 0
    try std.testing.expectEqual(on, pixel(&px, 64, 1, 51));
}

test "a stroke of width 0 draws nothing, and no style draws nothing" {
    const h = try headless(32, 32);
    defer h.s.destroy();
    defer h.c.destroy();
    try std.testing.expect(h.c.begin(1));
    h.c.rect(
        .{ .x = 4, .y = 4, .w = 20, .h = 20 },
        .{ .stroke = white, .stroke_width = 0, .radius = 6 },
    ); // the old trap
    h.c.rect(.{ .x = 4, .y = 4, .w = 20, .h = 20 }, .{});
    h.c.end();
    var px: [32 * 32 * 4]u8 = undefined;
    try h.s.readPixels(&px);
    try std.testing.expectEqual(off, pixel(&px, 32, 14, 14));
    try std.testing.expectEqual(off, pixel(&px, 32, 5, 14));
}

test "a device scale multiplies positions and sizes" {
    const h = try headless(32, 32);
    defer h.s.destroy();
    defer h.c.destroy();
    try std.testing.expect(h.c.begin(2));
    h.c.rect(.{ .x = 2, .y = 2, .w = 4, .h = 4 }, .{ .fill = white }); // 8 x 8 device pixels at (4, 4)
    h.c.end();
    var px: [32 * 32 * 4]u8 = undefined;
    try h.s.readPixels(&px);
    try std.testing.expectEqual(on, pixel(&px, 32, 10, 10));
    try std.testing.expectEqual(off, pixel(&px, 32, 13, 13));
    try std.testing.expectEqual(off, pixel(&px, 32, 3, 3));
}

test "the clip confines drawing and popClip lifts it" {
    const h = try headless(32, 32);
    defer h.s.destroy();
    defer h.c.destroy();
    const c = h.c;
    try std.testing.expect(c.begin(1));
    c.pushClip(.{ .x = 0, .y = 0, .w = 16, .h = 32 });
    c.rect(.{ .x = 0, .y = 0, .w = 32, .h = 8 }, .{ .fill = white }); // only its left half shows
    c.popClip();
    c.rect(.{ .x = 0, .y = 16, .w = 32, .h = 8 }, .{ .fill = white }); // unclipped again
    c.end();
    var px: [32 * 32 * 4]u8 = undefined;
    try h.s.readPixels(&px);
    try std.testing.expectEqual(on, pixel(&px, 32, 8, 4));
    try std.testing.expectEqual(off, pixel(&px, 32, 24, 4));
    try std.testing.expectEqual(on, pixel(&px, 32, 24, 20));
}

test "a polygon fills its area, and a triangle is three points" {
    const h = try headless(32, 32);
    defer h.s.destroy();
    defer h.c.destroy();
    try std.testing.expect(h.c.begin(1));
    h.c.fillPolygon(
        &.{ .{ .x = 4, .y = 4 }, .{ .x = 20, .y = 4 }, .{ .x = 20, .y = 20 }, .{ .x = 4, .y = 20 } },
        white,
    );
    h.c.end();
    var px: [32 * 32 * 4]u8 = undefined;
    try h.s.readPixels(&px);
    try std.testing.expectEqual(on, pixel(&px, 32, 12, 12));
    try std.testing.expectEqual(off, pixel(&px, 32, 25, 25));

    try std.testing.expect(h.c.begin(1));
    h.c.fillPolygon(&.{ .{ .x = 2, .y = 2 }, .{ .x = 30, .y = 2 }, .{ .x = 2, .y = 30 } }, white);
    h.c.end();
    try h.s.readPixels(&px);
    try std.testing.expectEqual(on, pixel(&px, 32, 6, 6)); // inside the triangle
    try std.testing.expectEqual(off, pixel(&px, 32, 26, 26)); // across the hypotenuse
}

test "text draws glyphs from a system font, placed by textAt and by textIn" {
    const h = try headless(96, 32);
    defer h.s.destroy();
    defer h.c.destroy();
    const c = h.c;
    const font = c.loadSystemFont("monospace", false, false, 16) catch return error.SkipZigTest;

    const w = font.measure("Hello");
    try std.testing.expect(w > 0);
    try std.testing.expectApproxEqAbs(5 * font.advanceOf('H'), w, 0.01); // monospace: five equal advances
    try std.testing.expect(font.glyphFor('H') != null);
    try std.testing.expect(font.lineHeight() > 0 and font.ascender() > 0 and font.descender() < 0);

    try std.testing.expect(c.begin(1));
    c.textAt(font, "Hello", 4, 20, white);
    c.end();

    var px: [96 * 32 * 4]u8 = undefined;
    try h.s.readPixels(&px);
    // ink inside the text's box, and none well to the right of it
    var ink: usize = 0;
    var stray: usize = 0;
    for (0..32) |y| for (0..96) |x| {
        const p = pixel(&px, 96, x, y);
        if (p[0] != 0 or p[1] != 0 or p[2] != 0) {
            if (@as(f32, @floatFromInt(x)) < 4 + w + 2) ink += 1 else stray += 1;
        }
    };
    try std.testing.expect(ink > 20);
    try std.testing.expectEqual(@as(usize, 0), stray);

    // textIn centred in a rectangle: the ink is centred horizontally (within a glyph) and vertically in
    // the rect
    try std.testing.expect(c.begin(1));
    c.textIn(font, "Hello", .{ .x = 0, .y = 0, .w = 96, .h = 32 }, .{ .h = .center, .v = .center }, white);
    c.end();
    try h.s.readPixels(&px);
    var minx: usize = 96;
    var maxx: usize = 0;
    for (0..32) |y| for (0..96) |x| {
        const p = pixel(&px, 96, x, y);
        if (p[0] != 0) {
            minx = @min(minx, x);
            maxx = @max(maxx, x);
        }
    };
    const mid = (@as(f32, @floatFromInt(minx)) + @as(f32, @floatFromInt(maxx))) / 2;
    try std.testing.expectApproxEqAbs(@as(f32, 48), mid, font.cellWidth());
}

/// Ink per pixel column of "Hello world" drawn at `x`, a frame on its own.
fn textColumns(h: anytype, font: *Font, x: f32) ![128]u32 {
    try std.testing.expect(h.c.begin(1));
    h.c.rect(.{ .x = 0, .y = 0, .w = 128, .h = 32 }, .{ .fill = .{ .r = 0, .g = 0, .b = 0 } });
    h.c.textAt(font, "Hello world", x, 20, white);
    h.c.end();
    var px: [128 * 32 * 4]u8 = undefined;
    try h.s.readPixels(&px);
    var cols: [128]u32 = @splat(0);
    for (0..32) |y| for (0..128) |cx| {
        cols[cx] += pixel(&px, 128, cx, y)[0];
    };
    return cols;
}

test "text keeps its shape when its origin moves by a fraction of a pixel" {
    const h = try headless(128, 32);
    defer h.s.destroy();
    defer h.c.destroy();
    const font = h.c.loadSystemFont("monospace", false, false, 16) catch return error.SkipZigTest;

    const base = try textColumns(h, font, 4);
    // the same line at other fractional origins is the same picture, moved by whole pixels
    for ([_]f32{ 4.2, 4.4, 4.6, 4.9 }) |x| {
        const moved = try textColumns(h, font, x);
        const shifts = [_]usize{ 0, 1 };
        var same = false;
        for (shifts) |sh| {
            var eq = true;
            for (0..127 - sh) |i| {
                if (moved[i + sh] != base[i]) eq = false;
            }
            if (eq) same = true;
        }
        try std.testing.expect(same);
    }
}

test "setSize keeps the pointer, changes the metrics, and the text still draws" {
    const h = try headless(96, 40);
    defer h.s.destroy();
    defer h.c.destroy();
    const c = h.c;
    const font = c.loadSystemFont("monospace", false, false, 12) catch return error.SkipZigTest;
    const before = font.cellWidth();
    const same = font;
    try font.setSize(24);
    try std.testing.expect(same == font);
    try std.testing.expectEqual(@as(f32, 24), font.px());
    try std.testing.expect(font.cellWidth() > before * 1.5);

    try std.testing.expect(c.begin(1));
    c.textAt(font, "Hi", 2, 28, white);
    c.end();
    var px: [96 * 40 * 4]u8 = undefined;
    try h.s.readPixels(&px);
    var ink: usize = 0;
    for (0..40) |y| for (0..96) |x| {
        if (pixel(&px, 96, x, y)[0] != 0) ink += 1;
    };
    try std.testing.expect(ink > 20);
}

test "baselineIn puts a line at the top, middle or bottom of a rect" {
    const h = try headless(8, 8);
    defer h.s.destroy();
    defer h.c.destroy();
    const font = h.c.loadSystemFont("monospace", false, false, 16) catch return error.SkipZigTest;
    const r: Rect = .{ .x = 0, .y = 10, .w = 100, .h = 40 };
    const a = font.ascender();
    const d = font.descender();
    try std.testing.expectApproxEqAbs(10 + a, font.baselineIn(r, .start), 0.001);
    try std.testing.expectApproxEqAbs(10 + (40 - (a - d)) / 2 + a, font.baselineIn(r, .center), 0.001);
    try std.testing.expectApproxEqAbs(50 + d, font.baselineIn(r, .end), 0.001);
}
