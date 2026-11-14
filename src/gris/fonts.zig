//! Font lookup and metrics, CPU only: nothing here needs a window or a `Gpu`.
//!
//! SHIM: a `Gpu` still loads its own copy of each font into its canvas the first time text is drawn with it, and
//! `Font.measure` here ignores fallback fonts, so it can differ from what is drawn for glyphs the font lacks.
//! The atlas moving out of the font code removes both.
const std = @import("std");
const rasterizer = @import("render/font/rasterizer.zig");

/// What to load. Loading the same description twice returns the same `Font`.
pub const FontDesc = struct {
    family: []const u8 = "sans-serif",
    size: f32 = 14,
    bold: bool = false,
    italic: bool = false,
    /// A font file, instead of looking the family up.
    file: ?[:0]const u8 = null,
    /// Tried in order for glyphs the font lacks (CJK, emoji).
    fallback: []const []const u8 = &.{},
};

/// Logical pixels. `descent` is positive.
pub const Metrics = struct { line_height: f32, ascent: f32, descent: f32, cell_width: f32 };

/// What a `Font` points at: the description, the face, and the metrics. Owned by `Fonts`.
pub const Entry = struct {
    family: [:0]const u8,
    file: ?[:0]const u8,
    fallback: []const [:0]const u8,
    size: f32,
    bold: bool,
    italic: bool,
    rast: rasterizer.Rasterizer,
    face: rasterizer.Face,
    metrics: Metrics,

    fn matches(e: *const Entry, d: FontDesc) bool {
        if (e.size != d.size or e.bold != d.bold or e.italic != d.italic) return false;
        if (!std.mem.eql(u8, e.family, d.family)) return false;
        if ((e.file == null) != (d.file == null)) return false;
        if (e.file) |f| if (!std.mem.eql(u8, f, d.file.?)) return false;
        if (e.fallback.len != d.fallback.len) return false;
        for (e.fallback, d.fallback) |a, b| if (!std.mem.eql(u8, a, b)) return false;
        return true;
    }
};

/// A handle: small, copied by value, valid until the `Fonts` it came from is deinitialized.
pub const Font = struct {
    entry: *Entry,

    pub fn metrics(f: Font) Metrics {
        return f.entry.metrics;
    }

    /// Width of `s` on one line.
    pub fn measure(f: Font, s: []const u8) f32 {
        const e = f.entry;
        var view = std.unicode.Utf8View.init(s) catch return 0;
        var it = view.iterator();
        var w: f32 = 0;
        while (it.nextCodepoint()) |cp| w += e.rast.glyphAdvance(e.face, e.rast.glyphIndex(e.face, cp), e.size);
        return w;
    }
};

pub const Fonts = struct {
    gpa: std.mem.Allocator,
    rast: rasterizer.Rasterizer,
    entries: std.ArrayList(*Entry) = .empty,

    pub fn init(gpa: std.mem.Allocator) !Fonts {
        return .{ .gpa = gpa, .rast = try rasterizer.Rasterizer.init() };
    }

    /// Frees every font loaded from here: `Font` handles are valid until then.
    pub fn deinit(f: *Fonts) void {
        for (f.entries.items) |e| {
            f.rast.releaseFace(e.face);
            f.gpa.free(e.family);
            if (e.file) |p| f.gpa.free(p);
            for (e.fallback) |n| f.gpa.free(n);
            f.gpa.free(e.fallback);
            f.gpa.destroy(e);
        }
        f.entries.deinit(f.gpa);
        f.rast.deinit();
    }

    pub fn load(f: *Fonts, desc: FontDesc) !Font {
        for (f.entries.items) |e| if (e.matches(desc)) return .{ .entry = e };

        const family = try f.gpa.dupeSentinel(u8, desc.family, 0);
        errdefer f.gpa.free(family);
        var path_buf: [1024]u8 = undefined;
        const found: rasterizer.Found = if (desc.file) |p|
            .{ .path = p, .index = 0 }
        else
            rasterizer.findFamily(&path_buf, family, desc.bold, desc.italic) orelse return error.FontNotFound;
        const face = try f.rast.loadFace(found.path, found.index);
        errdefer f.rast.releaseFace(face);

        const file = if (desc.file) |p| try f.gpa.dupeSentinel(u8, p, 0) else null;
        errdefer if (file) |p| f.gpa.free(p);
        const fallback = try f.gpa.alloc([:0]const u8, desc.fallback.len);
        var made: usize = 0;
        errdefer {
            for (fallback[0..made]) |n| f.gpa.free(n);
            f.gpa.free(fallback);
        }
        for (desc.fallback, fallback) |name, *out| {
            out.* = try f.gpa.dupeSentinel(u8, name, 0);
            made += 1;
        }

        const m = f.rast.metrics(face, desc.size);
        const e = try f.gpa.create(Entry);
        errdefer f.gpa.destroy(e);
        e.* = .{
            .family = family,
            .file = file,
            .fallback = fallback,
            .size = desc.size,
            .bold = desc.bold,
            .italic = desc.italic,
            .rast = f.rast,
            .face = face,
            .metrics = .{
                .line_height = m.line_height,
                .ascent = m.ascent,
                .descent = m.descent,
                .cell_width = f.rast.glyphAdvance(face, f.rast.glyphIndex(face, 'M'), desc.size),
            },
        };
        try f.entries.append(f.gpa, e);
        return .{ .entry = e };
    }
};
