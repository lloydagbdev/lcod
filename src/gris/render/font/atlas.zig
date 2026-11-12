//! The GPU glyph atlas: a few RGBA8 pages holding every rasterized glyph, packed by `packer.zig` and
//! tracked by `pages.zig`. One set of pages serves the whole surface (every face shares it): the driver
//! charges per texture object, and a texture per glyph was the whole reason a first cut was fat. The
//! texels are RGB coverage because small text carries subpixel coverage, three channels per pixel,
//! blended per channel by the text pass.
//!
//! Pages are opened as text needs them and, when all are full, the least recently used page this frame
//! has not drawn from is emptied: glyphs that pointed into it become stale by generation (see
//! `pages.zig`) and are rasterized again when next asked for. A long session or a zoom through many
//! sizes recycles the oldest glyphs instead of flushing everything.
const std = @import("std");
const renderer = @import("../gpu.zig");
const packer = @import("packer.zig");
const pages = @import("pages.zig");

/// The page bookkeeping this atlas draws from.
pub const Pages = pages.Pages;

/// A gap between glyphs so linear sampling at an edge does not reach into a neighbour.
const pad = 2;

/// A page is 1024 x 1024 (4 MB): one session at one size costs one page, up to `default_max_pages` when the
/// text needs many sizes at once (a zoom, a UI at several scales). A glyph bigger than a page is not drawn.
pub const page_size: u16 = 1024;
/// The default number of atlas pages before the least recently used one is recycled.
pub const default_max_pages: u8 = 6;

/// Where a glyph's pixels are: the page, the page's generation when it was placed (a stale one no longer
/// matches), and the rectangle.
pub const Placed = struct { page: u8, gen: u32, rect: packer.Rect };

/// The shared glyph atlas: a few GPU pages holding every rasterized glyph.
pub const Atlas = struct {
    pages: Pages,
    tex: [pages.max_pages_cap]renderer.Texture = @splat(0),
    gl: *renderer.Renderer,
    scratch: std.ArrayList(u8) = .empty,

    pub fn init(gl: *renderer.Renderer, size: u16, max_pages: u8) Atlas {
        return .{ .pages = Pages.init(size, max_pages), .gl = gl };
    }

    pub fn deinit(self: *Atlas, alloc: std.mem.Allocator) void {
        self.scratch.deinit(alloc);
        for (&self.tex) |*t| if (t.* != 0) {
            self.gl.freeTexture(t.*);
            t.* = 0;
        };
    }

    /// Starts a frame: pages nobody has drawn from for a long time are given back.
    pub fn beginFrame(self: *Atlas) void {
        const released = self.pages.beginFrame();
        for (0..pages.max_pages_cap) |i| {
            if (released & (@as(u8, 1) << @intCast(i)) != 0 and self.tex[i] != 0) {
                self.gl.freeTexture(self.tex[i]);
                self.tex[i] = 0;
            }
        }
    }

    /// The texture of a page a glyph was placed on.
    pub fn texture(self: *const Atlas, page: u8) renderer.Texture {
        return self.tex[page];
    }

    /// Whether the rectangle a glyph holds is still its own (its page was not emptied since). A hit
    /// also marks the page as drawn from this frame.
    pub fn use(self: *Atlas, page: u8, gen: u32) bool {
        if (!self.pages.valid(page, gen)) return false;
        self.pages.touch(page);
        return true;
    }

    /// Whether a `w` x `h` bitmap (plus its gutter) fits a page at all. When it does not, no amount of
    /// room helps.
    pub fn canEverFit(self: *const Atlas, w: u32, h: u32) bool {
        return packer.Packer.fitsEver(w + pad, h + pad, self.pages.page_size);
    }

    /// Packs a `w` x `h` bitmap of RGB coverage (`w * h * 3` bytes) and uploads it. Returns where it went
    /// (with the glyph's true size, not the padded one), or null when every page is full and in use this
    /// frame (try again next frame).
    pub fn add(self: *Atlas, alloc: std.mem.Allocator, w: u32, h: u32, rgb: [*]const u8) ?Placed {
        const pl = self.pages.place(@intCast(w + pad), @intCast(h + pad)) orelse return null;
        if (pl.fresh) {
            // A new or emptied page gets a zero-filled texture, so the gutters hold none of the glyphs
            // that lived here before (linear sampling at a glyph's edge reaches into the gutter).
            if (self.tex[pl.page] != 0) self.gl.freeTexture(self.tex[pl.page]);
            self.tex[pl.page] = self.gl.createTexture(
                self.pages.page_size,
                self.pages.page_size,
                .rgba8,
            ) catch return null;
        }
        // GL_RGB8 uploads are rejected by at least one Windows Intel driver, so the rows are widened to RGBA
        // with an opaque alpha.
        const texels = w * h;
        self.scratch.resize(alloc, texels * 4) catch return null;
        for (0..texels) |i| {
            self.scratch.items[i * 4 ..][0..4].* = .{ rgb[i * 3], rgb[i * 3 + 1], rgb[i * 3 + 2], 255 };
        }
        self.gl.updateTexture(self.tex[pl.page], pl.rect.x, pl.rect.y, w, h, .rgba8, self.scratch.items.ptr);
        return .{
            .page = pl.page,
            .gen = pl.gen,
            .rect = .{ .x = pl.rect.x, .y = pl.rect.y, .w = @intCast(w), .h = @intCast(h) },
        };
    }

    /// A page coordinate in pixels as a texture coordinate.
    pub fn uv(self: *const Atlas, px: u32) f32 {
        return @as(f32, @floatFromInt(px)) / @as(f32, @floatFromInt(self.pages.page_size));
    }
};
