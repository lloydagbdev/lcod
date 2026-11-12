//! The glyph cache of one face: (glyph index, em size) -> a rectangle in the shared atlas, with its
//! bearings and advance. A glyph is rasterized on first use. The atlas is not owned here: one sheet
//! serves every face of a surface (regular, bold, italic, the chrome font), because a texture per face
//! cost 4 MB each. A glyph remembers which page of the atlas it lives on and that page's generation;
//! when the atlas empties the page the generation no longer matches and the glyph is rasterized again
//! on next use.
const std = @import("std");
const renderer = @import("../gpu.zig");
const rasterizer = @import("rasterizer.zig");
const atlas = @import("atlas.zig");

/// Where one glyph lives in the atlas, with its bearings and advance.
pub const Glyph = struct {
    /// The atlas page and its generation when the glyph was placed.
    page: u8 = 0,
    gen: u32 = 0,
    /// Nothing to look up in the atlas: a blank (a space, or a glyph too big).
    blank: bool = true,
    /// The glyph's rectangle in the page, as texture coordinates (u0, v0, u1, v1).
    uv: [4]f32 = .{ 0, 0, 0, 0 },
    w: f32 = 0,
    h: f32 = 0,
    /// The bearings: the bitmap's left edge from the pen, and its top edge above the baseline.
    left: f32 = 0,
    top: f32 = 0,
    advance: f32 = 0,
};

/// A glyph's key: the font's glyph index and the em size in quarter pixels.
const Key = struct { glyph: u16, em_q: u16 };

/// The glyph cache of one face, keyed by glyph index and em size.
pub const Glyphs = struct {
    alloc: std.mem.Allocator,
    rast: rasterizer.Rasterizer,
    face: rasterizer.Face,
    atlas: *atlas.Atlas,
    metrics: rasterizer.Metrics,
    /// The advance of 'M' at the face's size: the width of a character cell.
    cell_width: f32,
    em: f32,
    /// Ask for subpixel (LCD) coverage on small text.
    lcd: bool = true,
    full_logged: bool = false,
    map: std.AutoHashMapUnmanaged(Key, Glyph) = .empty,

    pub fn init(
        alloc: std.mem.Allocator,
        rast: rasterizer.Rasterizer,
        face: rasterizer.Face,
        em: f32,
        shared: *atlas.Atlas,
    ) Glyphs {
        return .{
            .alloc = alloc,
            .rast = rast,
            .face = face,
            .atlas = shared,
            .metrics = rast.metrics(face, em),
            .cell_width = rast.glyphAdvance(face, rast.glyphIndex(face, 'M'), em),
            .em = em,
        };
    }

    pub fn deinit(self: *Glyphs) void {
        self.map.deinit(self.alloc);
    }

    /// The texture holding glyph `g` (valid for a glyph from `get`, this frame).
    pub fn textureOf(self: *const Glyphs, g: Glyph) renderer.Texture {
        return self.atlas.texture(g.page);
    }

    /// Forget every cached glyph (the font was unloaded or reloaded).
    pub fn reset(self: *Glyphs) void {
        self.map.clearRetainingCapacity();
    }

    /// The glyph at this em size, rasterized and packed on first use. An empty glyph (a space, a control
    /// character, or a full atlas) is returned so layout continues.
    pub fn get(self: *Glyphs, index: u16, em: f32) Glyph {
        // a size that is not a positive number, or whose key would not fit, draws nothing rather
        // than trapping
        if (!(em > 0) or em * 4.0 + 0.5 >= 65535.0) return .{};
        const key: Key = .{ .glyph = index, .em_q = @intFromFloat(em * 4.0 + 0.5) };
        if (self.map.get(key)) |g| {
            // a blank stays blank; a placed glyph is good while its page keeps its generation
            if (g.blank or self.atlas.use(g.page, g.gen)) return g;
            _ = self.map.remove(key); // its page was emptied since: rasterize it again
        }

        var g: Glyph = .{ .advance = self.rast.glyphAdvance(self.face, index, em) };
        if (self.rast.rasterize(self.face, index, em, self.lcd)) |first| {
            var bmp = first;
            defer self.rast.freeBitmap(&bmp);
            if (bmp.width > 0 and bmp.height > 0) {
                if (!self.atlas.canEverFit(bmp.width, bmp.height)) {
                    // bigger than a page: no rebuild can make room, and asking every frame would thrash
                    if (!self.full_logged) {
                        self.full_logged = true;
                        std.log.warn(
                            "glyph {d} at {d:.0} px ({d}x{d}) is larger than the glyph atlas; not drawn",
                            .{ index, em, bmp.width, bmp.height },
                        );
                    }
                } else if (self.atlas.add(self.alloc, bmp.width, bmp.height, bmp.pixels.?)) |placed| {
                    const r = placed.rect;
                    // Boundary UVs: a quad of w px then samples texel centres at integer placement
                    // (exactly 1:1) and eases into the zero gutter at fractional placement.
                    g.uv = .{
                        self.atlas.uv(r.x),
                        self.atlas.uv(r.y),
                        self.atlas.uv(@as(u32, r.x) + r.w),
                        self.atlas.uv(@as(u32, r.y) + r.h),
                    };
                    g.w = @floatFromInt(r.w);
                    g.h = @floatFromInt(r.h);
                    g.left = @floatFromInt(bmp.left);
                    g.top = @floatFromInt(bmp.top);
                    g.page = placed.page;
                    g.gen = placed.gen;
                    g.blank = false;
                } else {
                    // every page is full and this frame draws from all of them: blank for now and not
                    // remembered, so next frame (when an older page can be emptied) it is tried again
                    if (!self.full_logged) {
                        self.full_logged = true;
                        std.log.info(
                            "glyph atlas: every page is in use this frame; some glyphs wait a frame",
                            .{},
                        );
                    }
                    return g;
                }
            }
        }
        self.map.put(self.alloc, key, g) catch {};
        return g;
    }
};
