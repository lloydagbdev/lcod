//! The glyph rasterizer: FreeType and fontconfig on Linux, DirectWrite on Windows. Both are C or COM
//! libraries driven through a small C shim (`ft_shim.c`, `fc_shim.c`, `dwrite_shim.cpp`), so the calls are
//! plain externs and a face is an opaque handle owned by the shim.
const std = @import("std");
const builtin = @import("builtin");

const is_windows = builtin.os.tag == .windows;

/// A rasterized glyph. `pixels` is `width * height * 3` bytes of RGB coverage (subpixel coverage for small
/// text, grayscale repeated into three channels for large) and is freed with `Rasterizer.freeBitmap`.
pub const Bitmap = extern struct {
    width: u32,
    height: u32,
    /// Offset of the bitmap's left edge from the pen, and of its top edge above the baseline.
    left: i32,
    top: i32,
    advance: f32,
    pixels: ?[*]u8,
};

/// A face's vertical metrics, in pixels.
pub const Metrics = extern struct {
    ascent: f32,
    descent: f32,
    line_gap: f32,
    line_height: f32,
};

/// A loaded font face. Opaque: the shim owns it.
pub const Face = *anyopaque;

const Err = *?[*:0]const u8;

extern fn ft_create(err: Err) ?*anyopaque;
extern fn ft_destroy(f: ?*anyopaque) void;
extern fn ft_load_face(f: ?*anyopaque, path: [*:0]const u8, index: u32, err: Err) ?*anyopaque;
extern fn ft_release_face(f: ?*anyopaque, face: ?*anyopaque) void;
extern fn ft_metrics(f: ?*anyopaque, face: ?*anyopaque, em_px: f32) Metrics;
extern fn ft_glyph_index(f: ?*anyopaque, face: ?*anyopaque, codepoint: u32) u16;
extern fn ft_glyph_advance(f: ?*anyopaque, face: ?*anyopaque, glyph: u16, em_px: f32) f32;
extern fn ft_rasterize(
    f: ?*anyopaque,
    face: ?*anyopaque,
    glyph: u16,
    em_px: f32,
    lcd: c_int,
    out: *Bitmap,
    err: Err,
) c_int;
extern fn ft_free_bitmap(b: *Bitmap) void;

extern fn fc_family(
    family: [*:0]const u8,
    bold: c_int,
    italic: c_int,
    out: [*]u8,
    cap: usize,
    index: *u32,
) c_int;
extern fn fc_fallback(cp: u32, out: [*]u8, cap: usize, index: *u32) c_int;

extern fn dw_create(err: Err) ?*anyopaque;
extern fn dw_destroy(d: ?*anyopaque) void;
extern fn dw_load_face(d: ?*anyopaque, path: [*:0]const u16, index: u32, err: Err) ?*anyopaque;
extern fn dw_release_face(d: ?*anyopaque, face: ?*anyopaque) void;
extern fn dw_metrics(d: ?*anyopaque, face: ?*anyopaque, em_px: f32) Metrics;
extern fn dw_glyph_index(d: ?*anyopaque, face: ?*anyopaque, codepoint: u32) u16;
extern fn dw_glyph_advance(d: ?*anyopaque, face: ?*anyopaque, glyph: u16, em_px: f32) f32;
extern fn dw_rasterize(
    d: ?*anyopaque,
    face: ?*anyopaque,
    glyph: u16,
    em_px: f32,
    lcd: c_int,
    out: *Bitmap,
    err: Err,
) c_int;
extern fn dw_free_bitmap(b: *Bitmap) void;

/// A font file found by name or by coverage: `path` points into the caller's buffer.
pub const Found = struct { path: [:0]const u8, index: u32 };

extern fn dw_find_family(
    d: ?*anyopaque,
    family: [*:0]const u16,
    bold: c_int,
    italic: c_int,
    out: [*]u16,
    cap: usize,
    index: *u32,
) c_int;
extern fn dw_find_fallback(d: ?*anyopaque, cp: u32, out: [*]u16, cap: usize, index: *u32) c_int;

/// Windows has no fontconfig aliases: the generic names map to the fonts the system ships.
fn windowsFamily(family: []const u8) []const u8 {
    const aliases = [_]struct { []const u8, []const u8 }{
        .{ "sans-serif", "Segoe UI" },
        .{ "sans", "Segoe UI" },
        .{ "serif", "Times New Roman" },
        .{ "monospace", "Consolas" },
        .{ "mono", "Consolas" },
    };
    for (aliases) |a| if (std.ascii.eqlIgnoreCase(family, a[0])) return a[1];
    return family;
}

/// The system font found by `lookup` (a DirectWrite query that fills a UTF-16 path), as a UTF-8 path
/// in `buf`.
fn windowsFound(buf: []u8, query: anytype) ?Found {
    var err: ?[*:0]const u8 = null;
    const d = dw_create(&err) orelse return null;
    defer dw_destroy(d);
    var wide: [1024]u16 = undefined;
    var index: u32 = 0;
    if (query.run(d, &wide, &index) == 0) return null;
    const n = std.mem.indexOfScalar(u16, &wide, 0) orelse return null;
    if (buf.len == 0) return null;
    const len = std.unicode.utf16LeToUtf8(buf[0 .. buf.len - 1], wide[0..n]) catch return null;
    buf[len] = 0;
    return .{ .path = buf[0..len :0], .index = index };
}

/// The installed font best matching a family name ("monospace", "Noto Sans"), or null. On Windows the
/// system collection of DirectWrite answers, with the generic names mapped to Segoe UI, Times New Roman
/// and Consolas.
pub fn findFamily(buf: []u8, family: [:0]const u8, bold: bool, italic: bool) ?Found {
    if (is_windows) {
        var name: [256]u16 = undefined;
        const len = std.unicode.utf8ToUtf16Le(
            name[0 .. name.len - 1],
            windowsFamily(family),
        ) catch return null;
        name[len] = 0;
        const q = struct {
            name: [*:0]const u16,
            bold: bool,
            italic: bool,
            fn run(s: @This(), d: ?*anyopaque, out: *[1024]u16, index: *u32) c_int {
                return dw_find_family(
                    d,
                    s.name,
                    @intFromBool(s.bold),
                    @intFromBool(s.italic),
                    out,
                    out.len,
                    index,
                );
            }
        }{ .name = name[0..len :0], .bold = bold, .italic = italic };
        return windowsFound(buf, q);
    }
    var index: u32 = 0;
    if (fc_family(family.ptr, @intFromBool(bold), @intFromBool(italic), buf.ptr, buf.len, &index) == 0)
        return null;
    const n = std.mem.indexOfScalar(u8, buf, 0) orelse return null;
    return .{ .path = buf[0..n :0], .index = index };
}

/// An installed font that has `codepoint`, or null.
pub fn findFallback(buf: []u8, codepoint: u32) ?Found {
    if (is_windows) {
        const q = struct {
            cp: u32,
            fn run(s: @This(), d: ?*anyopaque, out: *[1024]u16, index: *u32) c_int {
                return dw_find_fallback(d, s.cp, out, out.len, index);
            }
        }{ .cp = codepoint };
        return windowsFound(buf, q);
    }
    var index: u32 = 0;
    if (fc_fallback(codepoint, buf.ptr, buf.len, &index) == 0) return null;
    const n = std.mem.indexOfScalar(u8, buf, 0) orelse return null;
    return .{ .path = buf[0..n :0], .index = index };
}

/// The platform rasterizer: FreeType/fontconfig or DirectWrite behind one handle.
pub const Rasterizer = struct {
    handle: *anyopaque,

    pub fn init() !Rasterizer {
        var err: ?[*:0]const u8 = null;
        const h = (if (is_windows) dw_create(&err) else ft_create(&err)) orelse {
            logErr(err);
            return error.RasterizerInitFailed;
        };
        return .{ .handle = h };
    }

    pub fn deinit(self: Rasterizer) void {
        if (is_windows) dw_destroy(self.handle) else ft_destroy(self.handle);
    }

    /// `index` picks a face inside a collection (.ttc).
    pub fn loadFace(self: Rasterizer, path: [:0]const u8, index: u32) !Face {
        var err: ?[*:0]const u8 = null;
        const face = if (is_windows) blk: {
            // DirectWrite wants UTF-16
            const wide = std.unicode.utf8ToUtf16LeAllocZ(
                std.heap.page_allocator,
                path,
            ) catch return error.FontLoadFailed;
            defer std.heap.page_allocator.free(wide);
            break :blk dw_load_face(self.handle, wide.ptr, index, &err);
        } else ft_load_face(self.handle, path.ptr, index, &err);
        return face orelse {
            logErr(err);
            return error.FontLoadFailed;
        };
    }

    pub fn releaseFace(self: Rasterizer, face: Face) void {
        if (is_windows) dw_release_face(self.handle, face) else ft_release_face(self.handle, face);
    }

    pub fn metrics(self: Rasterizer, face: Face, em_px: f32) Metrics {
        return if (is_windows) dw_metrics(self.handle, face, em_px) else ft_metrics(self.handle, face, em_px);
    }

    pub fn glyphIndex(self: Rasterizer, face: Face, codepoint: u32) u16 {
        return if (is_windows)
            dw_glyph_index(self.handle, face, codepoint)
        else
            ft_glyph_index(self.handle, face, codepoint);
    }

    pub fn glyphAdvance(self: Rasterizer, face: Face, glyph: u16, em_px: f32) f32 {
        return if (is_windows)
            dw_glyph_advance(self.handle, face, glyph, em_px)
        else
            ft_glyph_advance(self.handle, face, glyph, em_px);
    }

    /// Rasterizes `glyph` at `em_px`. `lcd` asks for subpixel coverage on small text. Free the result with
    /// `freeBitmap`.
    pub fn rasterize(self: Rasterizer, face: Face, glyph: u16, em_px: f32, lcd: bool) ?Bitmap {
        var bmp: Bitmap = undefined;
        var err: ?[*:0]const u8 = null;
        const ok = if (is_windows)
            dw_rasterize(self.handle, face, glyph, em_px, @intFromBool(lcd), &bmp, &err)
        else
            ft_rasterize(self.handle, face, glyph, em_px, @intFromBool(lcd), &bmp, &err);
        if (ok == 0) {
            logErr(err);
            return null;
        }
        return bmp;
    }

    pub fn freeBitmap(_: Rasterizer, bmp: *Bitmap) void {
        if (is_windows) dw_free_bitmap(bmp) else ft_free_bitmap(bmp);
    }
};

fn logErr(err: ?[*:0]const u8) void {
    if (err) |e| std.log.err("font: {s}", .{std.mem.span(e)});
}

test "a system font loads, maps a character to a glyph and rasterizes it" {
    var buf: [1024]u8 = undefined;
    // no fontconfig font (or Windows)
    const found = findFamily(&buf, "monospace", false, false) orelse return error.SkipZigTest;
    const rast = try Rasterizer.init();
    defer rast.deinit();
    const face = try rast.loadFace(found.path, found.index);
    defer rast.releaseFace(face);

    const m = rast.metrics(face, 16);
    try std.testing.expect(m.ascent > 0 and m.line_height > 0);

    const glyph = rast.glyphIndex(face, 'A');
    try std.testing.expect(glyph != 0);
    try std.testing.expect(rast.glyphAdvance(face, glyph, 16) > 0);

    var bmp = rast.rasterize(face, glyph, 16, true) orelse return error.TestUnexpectedResult;
    defer rast.freeBitmap(&bmp);
    try std.testing.expect(bmp.width > 0 and bmp.height > 0 and bmp.pixels != null);
    // some pixel of an 'A' has coverage
    const n = @as(usize, bmp.width) * bmp.height * 3;
    var any = false;
    for (bmp.pixels.?[0..n]) |b| if (b != 0) {
        any = true;
        break;
    };
    try std.testing.expect(any);
}
