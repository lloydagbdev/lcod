//! A loaded font: a face, its glyph cache, a per-codepoint memo, and a chain of fallback fonts for the
//! codepoints it lacks. Fonts are made and freed through the `Canvas` that owns the rasterizer and the shared
//! atlas (`Shared`); an app borrows them from the context (`cx.fonts()`) and changes a size with
//! `setSize`, which keeps the same `*Font`, so a pointer taken earlier stays valid.
const std = @import("std");
const rasterizer = @import("../font/rasterizer.zig");
const atlas = @import("../font/atlas.zig");
const glyphs = @import("../font/glyphs.zig");
const memo = @import("memo.zig");
const geom = @import("../../geom.zig");

/// What every font of a canvas shares.
pub const Shared = struct {
    alloc: std.mem.Allocator,
    rast: rasterizer.Rasterizer,
    atlas: atlas.Atlas,
};

/// A glyph id carries the font slot above the 16-bit glyph index: slot 0 is the font itself, slot n its n-th
/// fallback.
/// A glyph id: the font slot above the 16-bit glyph index.
pub const GlyphId = u32;

/// Packs a fallback slot and a glyph index into a `GlyphId`.
pub fn glyphId(slot: u8, glyph: u16) GlyphId {
    return (@as(GlyphId, slot) << 16) | glyph;
}

const max_fallbacks = 8;

/// A fallback is either owned (a system font found for a codepoint, loaded at this font's size) or borrowed
/// from the caller (`addFallback`).
const Fallback = struct { font: *Font, owned: bool };

/// A loaded face: its glyph cache, a per-codepoint memo, and the fallbacks for what it lacks.
/// Borrowed from the canvas that loaded it; `setSize` keeps the same pointer.
/// @hide-fields
pub const Font = struct {
    ctx: *Shared,
    face: rasterizer.Face,
    cache: glyphs.Glyphs,
    em: f32,
    ascent: f32,
    descent: f32,
    line_height: f32,
    /// The advance of 'M': the width of a character cell in a monospace font.
    cell_width: f32,
    /// Glyph index and advance per codepoint, looked up once.
    memo: memo.Memo = .{},
    fallbacks: [max_fallbacks]?Fallback = @splat(null),
    nfb: u8 = 0,
    /// Where the face came from: a fallback is never loaded twice from one file, and `setSize`
    /// reloads from it.
    src_path: [:0]u8,
    src_index: u32,

    /// @internal
    /// Loads face `index` of the file at `path` at `size` pixels. The atlas is shared; the font is
    /// not tracked by anything, so free it with `destroy`.
    pub fn load(ctx: *Shared, path: [:0]const u8, index: u32, size: f32) !*Font {
        const face = try ctx.rast.loadFace(path, index);
        errdefer ctx.rast.releaseFace(face);
        const src = try ctx.alloc.dupeSentinel(u8, path, 0);
        errdefer ctx.alloc.free(src);
        const f = try ctx.alloc.create(Font);
        const m = ctx.rast.metrics(face, size);
        f.* = .{
            .ctx = ctx,
            .face = face,
            .cache = glyphs.Glyphs.init(ctx.alloc, ctx.rast, face, size, &ctx.atlas),
            .em = size,
            .ascent = m.ascent,
            .descent = m.descent,
            .line_height = m.line_height,
            .cell_width = 0,
            .src_path = src,
            .src_index = index,
        };
        f.cell_width = f.cache.cell_width;
        return f;
    }

    /// @internal
    /// Frees the font and the fallbacks it owns. Glyphs stay in the atlas until their page is recycled.
    pub fn destroy(self: *Font) void {
        const ctx = self.ctx;
        for (self.fallbacks[0..self.nfb]) |maybe| {
            const fb = maybe orelse continue;
            if (fb.owned) fb.font.destroy();
        }
        self.memo.deinit(ctx.alloc);
        self.cache.deinit();
        ctx.rast.releaseFace(self.face);
        ctx.alloc.free(self.src_path);
        ctx.alloc.destroy(self);
    }

    /// The size the font was loaded at, in logical pixels.
    pub fn px(self: *const Font) f32 {
        return self.em;
    }

    /// How far the baseline sits below the top of a line (positive).
    pub fn ascender(self: *const Font) f32 {
        return self.ascent;
    }

    /// How far the bottom of a line sits below the baseline (negative).
    pub fn descender(self: *const Font) f32 {
        return -self.descent;
    }

    /// The distance between baselines.
    pub fn lineHeight(self: *const Font) f32 {
        return self.line_height;
    }

    /// The width of a character cell: the advance of 'M', which every glyph shares in a monospace font.
    pub fn cellWidth(self: *const Font) f32 {
        return self.cell_width;
    }

    /// The baseline that puts one line of this font at the top, middle or bottom of `r`.
    pub fn baselineIn(self: *const Font, r: geom.Rect, va: geom.Align) f32 {
        return switch (va) {
            .start => r.y + self.ascent,
            .center => r.y + (r.h - (self.ascent + self.descent)) / 2 + self.ascent,
            .end => r.bottom() - self.descent,
        };
    }

    /// Reloads the face at `new_size`, keeping this `*Font`. Fallbacks the font owns are freed (they
    /// were loaded at the old size) and found again on demand. On failure the font is unchanged.
    pub fn setSize(self: *Font, new_size: f32) !void {
        if (new_size == self.em) return;
        const ctx = self.ctx;
        const face = try ctx.rast.loadFace(self.src_path, self.src_index);
        for (self.fallbacks[0..self.nfb]) |maybe| {
            const fb = maybe orelse continue;
            if (fb.owned) fb.font.destroy();
        }
        self.fallbacks = @splat(null);
        self.nfb = 0;
        self.memo.reset();
        self.cache.deinit();
        ctx.rast.releaseFace(self.face);
        const m = ctx.rast.metrics(face, new_size);
        self.face = face;
        self.cache = glyphs.Glyphs.init(ctx.alloc, ctx.rast, face, new_size, &ctx.atlas);
        self.em = new_size;
        self.ascent = m.ascent;
        self.descent = m.descent;
        self.line_height = m.line_height;
        self.cell_width = self.cache.cell_width;
    }

    /// @internal
    /// The glyph for `cp` (from this font or a fallback), or null when none has it.
    pub fn glyphFor(self: *Font, cp: u21) ?GlyphId {
        const e = self.entry(cp);
        if (e.glyph == 0) return null;
        return glyphId(e.slot, e.glyph);
    }

    /// The advance of `cp` in pixels at the font's size.
    pub fn advanceOf(self: *Font, cp: u21) f32 {
        return self.entry(cp).advance;
    }

    /// The width of `text` (UTF-8) in pixels.
    pub fn measure(self: *Font, text: []const u8) f32 {
        var w: f32 = 0;
        var view = std.unicode.Utf8View.init(text) catch return 0;
        var it = view.iterator();
        while (it.nextCodepoint()) |cp| w += self.advanceOf(cp);
        return w;
    }

    /// @internal
    /// Adds `fallback` to this font's chain. It stays the caller's. Returns false when the chain is
    /// full or it is the same font.
    pub fn addFallback(self: *Font, fallback: *Font) bool {
        if (self == fallback or self.nfb >= max_fallbacks) return false;
        self.fallbacks[self.nfb] = .{ .font = fallback, .owned = false };
        self.nfb += 1;
        self.memo.reset(); // "missing" may be found now
        return true;
    }

    /// @internal
    /// Takes `font` out of every chain it is in (it is about to be freed). The slot stays, so glyph
    /// ids already handed out just draw nothing.
    pub fn dropFallback(self: *Font, font: *Font) void {
        for (&self.fallbacks) |*slot| {
            if (slot.*) |fb| if (fb.font == font) {
                slot.* = null;
            };
        }
    }

    // ---- lookup ----

    fn entry(self: *Font, cp: u21) memo.Entry {
        return self.memo.get(self.ctx.alloc, cp, self, lookup);
    }

    fn lookup(self: *Font, cp: u21) memo.Entry {
        const idx = self.ctx.rast.glyphIndex(self.face, cp);
        // ASCII never goes looking: a missing control or space is not worth a search
        if (idx == 0 and cp >= 0x80) {
            if (self.fallbackFor(cp)) |e| return e;
        }
        return .{ .glyph = idx, .advance = self.ctx.rast.glyphAdvance(self.face, idx, self.em) };
    }

    /// The fallback that has `cp`, loading a system font if none loaded does, or null.
    fn fallbackFor(self: *Font, cp: u21) ?memo.Entry {
        const rast = self.ctx.rast;
        for (self.fallbacks[0..self.nfb], 0..) |maybe, i| {
            const fb = (maybe orelse continue).font;
            const g = rast.glyphIndex(fb.face, cp);
            if (g != 0) return fb.entryIn(@intCast(i + 1), g);
        }
        if (self.nfb >= max_fallbacks) return null;
        var buf: [1024]u8 = undefined;
        const found = rasterizer.findFallback(&buf, cp) orelse return null;
        if (self.ownsFallback(found)) return null;
        const fb = Font.load(self.ctx, found.path, found.index, self.em) catch return null;
        self.fallbacks[self.nfb] = .{ .font = fb, .owned = true };
        self.nfb += 1;
        const g = rast.glyphIndex(fb.face, cp);
        if (g == 0) return null;
        return fb.entryIn(self.nfb, g);
    }

    fn ownsFallback(self: *const Font, found: rasterizer.Found) bool {
        for (self.fallbacks) |maybe| {
            const fb = maybe orelse continue;
            if (fb.owned and
                fb.font.src_index == found.index and
                std.mem.eql(u8, fb.font.src_path, found.path)) return true;
        }
        return false;
    }

    fn entryIn(self: *Font, slot: u8, g: u16) memo.Entry {
        return .{ .glyph = g, .slot = slot, .advance = self.ctx.rast.glyphAdvance(self.face, g, self.em) };
    }
};
