//! The GPU device and the per-frame canvas.
//!
//! SHIM: one `Gpu` serves one window (the one it was created from); `begin` for another window returns null. Making
//! it serve several needs the surface split into a device and per-window targets.
const std = @import("std");
const pw = @import("platform/window.zig");
const gpu_backend = @import("render/gpu.zig");
const paint = @import("render/paint/canvas.zig");
const geom = @import("geom.zig");
const window_mod = @import("window.zig");
const fonts_mod = @import("fonts.zig");

pub const RectStyle = paint.RectStyle;
pub const Color = @import("render/paint/color.zig").Color;

pub const Gpu = struct {
    gpa: std.mem.Allocator,
    win: *pw.Window,
    surface: *gpu_backend.Surface,
    canvas: *paint.Canvas,
    /// The canvas's copy of each font, loaded when text is first drawn with it.
    loaded: std.AutoHashMapUnmanaged(*fonts_mod.Entry, *paint.Font) = .empty,

    /// A GL context needs a drawable to become current, so the first window bootstraps it.
    pub fn init(gpa: std.mem.Allocator, first: *window_mod.Window) !Gpu {
        const fb = first.inner.framebufferSize();
        const surface = try gpu_backend.Surface.create(gpa, first.inner.native(), fb.w, fb.h);
        errdefer surface.destroy();
        const canvas = try paint.Canvas.create(gpa, surface);
        return .{ .gpa = gpa, .win = first.inner, .surface = surface, .canvas = canvas };
    }

    pub fn deinit(g: *Gpu) void {
        g.loaded.deinit(g.gpa);
        g.canvas.destroy();
        g.surface.destroy();
        g.* = undefined;
    }

    /// Makes `window` current and resets the clip and transform. Null for a window with nothing to draw on
    /// (zero-sized): skip the frame.
    pub fn begin(g: *Gpu, window: *window_mod.Window) ?Canvas {
        if (window.inner != g.win) return null;
        g.win.makeCurrent();
        const fb = g.win.framebufferSize();
        if (g.surface.w != fb.w or g.surface.h != fb.h) g.surface.resize(fb.w, fb.h);
        const size = g.win.size();
        const scale: f32 = if (size.w > 0) @as(f32, @floatFromInt(fb.w)) / @as(f32, @floatFromInt(size.w)) else 1;
        return if (g.canvas.begin(scale)) .{ .gpu = g } else null;
    }

    /// Keeps a copy of each presented frame, so `readPixels` works for a real window. Headless always has one.
    pub fn setCapture(g: *Gpu, on: bool) void {
        g.surface.setCapture(on);
    }

    /// The last presented frame of `window` as tightly packed RGBA8, top row first, into `out` (at least
    /// width * height * 4 bytes, in device pixels). Always available when headless.
    pub fn readPixels(g: *Gpu, window: *window_mod.Window, out: []u8) !void {
        if (window.inner != g.win) return error.WrongWindow;
        try g.surface.readPixels(out);
    }

    fn paintFont(g: *Gpu, font: fonts_mod.Font) !*paint.Font {
        const e = font.entry;
        if (g.loaded.get(e)) |pf| return pf;
        const pf = if (e.file) |path|
            try g.canvas.loadFont(path, e.size)
        else
            try g.canvas.loadSystemFont(e.family, e.bold, e.italic, e.size);
        for (e.fallback) |name| {
            const fb = g.canvas.loadSystemFont(name, e.bold, e.italic, e.size) catch continue;
            _ = pf.addFallback(fb);
        }
        try g.loaded.put(g.gpa, e, pf);
        return pf;
    }
};

pub const Canvas = struct {
    gpu: *Gpu,

    pub fn rect(c: *Canvas, r: geom.Rect, style: RectStyle) void {
        c.gpu.canvas.rect(r, style);
    }

    pub fn line(c: *Canvas, a: geom.Point, b: geom.Point, width: f32, color: Color) void {
        c.gpu.canvas.line(a, b, width, color);
    }

    /// Saves the clip and transform; `restore` brings them back. Pair with `defer canvas.restore()`.
    pub fn save(c: *Canvas) void {
        c.gpu.canvas.save();
    }

    pub fn restore(c: *Canvas) void {
        c.gpu.canvas.restore();
    }

    /// Narrows drawing to `r` (in the current transform), until `restore`.
    pub fn clip(c: *Canvas, r: geom.Rect) void {
        c.gpu.canvas.clipRect(r);
    }

    pub fn translate(c: *Canvas, dx: f32, dy: f32) void {
        c.gpu.canvas.translate(dx, dy);
    }

    /// Draws `s` with the pen at `at` on the baseline, and returns the pen's x afterwards, so runs of
    /// different colors (syntax highlighting) chain without measuring. A font that cannot be loaded draws
    /// nothing and returns `at.x`.
    pub fn text(c: *Canvas, font: fonts_mod.Font, s: []const u8, at: geom.Point, color: Color) f32 {
        const pf = c.gpu.paintFont(font) catch return at.x;
        c.gpu.canvas.textAt(pf, s, at.x, at.y, color);
        return at.x + pf.measure(s);
    }

    /// Flushes the renderer and presents.
    pub fn end(c: *Canvas) void {
        c.gpu.canvas.end();
    }
};
