//! `Surface`: where a frame is drawn and shown. It owns the renderer, checks that the window's GL
//! context is current, clears, and presents through the platform's swap. A headless surface has no
//! window: it draws into an offscreen framebuffer (`offscreen.zig`) that can be read back, which is
//! how tests and screenshots run without a display.
//!
//! The current-context contract: GL draws against a thread-current context. Whoever created the window must
//! have made its context current before calling `create`; this verifies it. All GL work stays on that thread.
//!
//! One frame: `begin` (viewport, clear, an empty batch) -> draw through `renderer` -> `end` (flush, swap).
const std = @import("std");
const builtin = @import("builtin");
const gl = @import("api.zig");
const egl = @import("egl.zig");
const offscreen = @import("offscreen.zig");
const renderer_mod = @import("renderer.zig");

/// The GL renderer this surface owns.
pub const Renderer = renderer_mod.Renderer;
/// The float RGBA colour used for clearing.
pub const Color = renderer_mod.Color;

/// What this surface draws into: an X11, Wayland or headless target.
pub const Native = @import("../../platform/native.zig").Native;

/// Why a surface could not be created or read back.
pub const Error = error{
    /// The window's GL context is not current on this thread (it must be made before the surface).
    NoCurrentContext,
    /// No GL edge for this window platform, or no EGL driver for a headless surface.
    UnsupportedPlatform,
    /// `readPixels` on a window surface without `setCapture`, or at a size that is not the last frame's.
    ReadbackUnsupported,
};

/// A drawable OpenGL surface: a window swap chain or an offscreen framebuffer.
pub const Surface = struct {
    alloc: std.mem.Allocator,
    native: Native,
    /// The drawing, in framebuffer pixels. Valid between `begin` and `end`.
    renderer: Renderer,
    /// The size in pixels, the only copy: set by `resize`, used by every frame.
    w: c_int,
    h: c_int,
    clear: Color = .{ .r = 0, .g = 0, .b = 0, .a = 1 },
    /// Whole-window opacity, applied to each finished frame (1.0 = opaque). Below 1 the compositor blends the
    /// window; at 1 the frame's alpha is forced to 1 so an in-window dim cannot leak the desktop through.
    opacity: f32 = 1.0,
    /// Rounded window corners in pixels (0: square), cut to transparent at the end of each frame. For a
    /// window without a system frame; needs a framebuffer with alpha and a compositor that blends it.
    corner_radius: f32 = 0,
    /// Headless: our own context and framebuffer.
    off: ?offscreen.Target = null,
    /// A window surface keeps a copy of each presented frame for `readPixels` when this is on (the read must
    /// happen before the swap, and costs a read-back per frame, so it is off by default).
    capture: bool = false,
    last: []u8 = &.{},
    last_w: c_int = 0,
    last_h: c_int = 0,
    frame_open: bool = false,

    /// Heap-allocated: the renderer's address must stay stable, since callers may keep a pointer to it.
    pub fn create(alloc: std.mem.Allocator, native: Native, w: c_int, h: c_int) !*Surface {
        var off: ?offscreen.Target = null;
        switch (native) {
            .headless => off = offscreen.Target.init(w, h) catch |e| {
                std.log.err(
                    "headless GL needs an EGL driver (Mesa llvmpipe is enough): {s}",
                    .{@errorName(e)},
                );
                return Error.UnsupportedPlatform;
            },
            else => if (!hasCurrentContext(native)) {
                std.log.err(
                    "no OpenGL context is current on this thread: " ++
                        "create the window's context before the surface",
                    .{},
                );
                return Error.NoCurrentContext;
            },
        }
        errdefer if (off) |*o| o.deinit();

        const s = try alloc.create(Surface);
        errdefer alloc.destroy(s);
        s.* = .{
            .alloc = alloc,
            .native = native,
            .renderer = try Renderer.init(alloc),
            .w = w,
            .h = h,
            .off = off,
        };
        return s;
    }

    pub fn destroy(self: *Surface) void {
        self.renderer.deinit();
        if (self.off) |*o| o.deinit();
        if (self.last.len > 0) self.alloc.free(self.last);
        self.alloc.destroy(self);
    }

    /// The colour a frame is cleared to.
    pub fn setClear(self: *Surface, color: Color) void {
        self.clear = color;
    }

    /// The window's new size in pixels. GL sizes everything per frame; only a headless framebuffer is
    /// resized.
    pub fn resize(self: *Surface, w: c_int, h: c_int) void {
        self.w = w;
        self.h = h;
        if (self.off) |*o|
            o.resize(w, h) catch |e|
                std.log.err("headless GL: resize to {d}x{d} failed: {s}", .{ w, h, @errorName(e) });
    }

    /// Starts a frame: viewport, clear, an empty batch. A zero-sized (iconified) surface skips all of it;
    /// `end` still runs, which keeps vsync pacing alive during the un-minimize. Returns whether a frame is
    /// open.
    pub fn begin(self: *Surface) bool {
        if (self.frame_open or self.w <= 0 or self.h <= 0) return self.frame_open;
        gl.glViewport(0, 0, self.w, self.h);
        gl.glClearColor(self.clear.r, self.clear.g, self.clear.b, self.clear.a);
        gl.glClear(gl.GL_COLOR_BUFFER_BIT);
        self.renderer.begin(self.w, self.h);
        self.frame_open = true;
        return true;
    }

    /// Flushes the open frame into GL and presents it. A no-op for the drawing when no frame is open.
    pub fn end(self: *Surface) void {
        if (self.frame_open) {
            self.renderer.end();
            self.renderer.applyOpacity(self.opacity);
            self.renderer.roundCorners(self.corner_radius);
            self.frame_open = false;
        }
        if (self.capture and self.off == null) self.captureBack();
        switch (self.native) {
            .x11 => |display| if (comptime builtin.os.tag == .linux) {
                _ = glXSwapBuffers(display, glXGetCurrentDrawable());
            },
            .wayland => egl.swap(),
            .win32 => if (comptime builtin.os.tag == .windows) {
                _ = SwapBuffers(wglGetCurrentDC());
            },
            .cocoa => {}, // macOS draws with Metal, never through this file
            .headless => {}, // the framebuffer is the frame; nothing to swap
        }
    }

    // ---- reading back ----

    /// Keeps a copy of every presented frame of a window for `readPixels`. A headless surface needs it never.
    pub fn setCapture(self: *Surface, on: bool) void {
        self.capture = on;
    }

    /// The last frame as tightly packed RGBA8, top row first, into `out` (at least `w * h * 4` bytes).
    /// Headless: the framebuffer itself. A window: the copy `end` kept, so `setCapture(true)` must have
    /// been on for it.
    pub fn readPixels(self: *Surface, out: []u8) Error!void {
        if (self.off) |*o| {
            if (o.w != self.w or o.h != self.h or !o.readRgba(out)) return Error.ReadbackUnsupported;
            return;
        }
        if (self.last.len == 0 or
            self.last_w != self.w or
            self.last_h != self.h or
            out.len < self.last.len) return Error.ReadbackUnsupported;
        @memcpy(out[0..self.last.len], self.last);
    }

    /// A one-line description of what is drawing, for about boxes and bug reports: `gl · OpenGL · Mesa ...`.
    pub fn describe(_: *const Surface, buf: []u8) []const u8 {
        const r = gl.glGetString(gl.GL_RENDERER);
        return std.fmt.bufPrint(buf, "gl \u{b7} OpenGL \u{b7} {s}", .{
            if (r) |p| std.mem.span(p) else "?",
        }) catch "gl";
    }

    fn captureBack(self: *Surface) void {
        if (self.w <= 0 or self.h <= 0) return;
        const need = @as(usize, @intCast(self.w)) * @as(usize, @intCast(self.h)) * 4;
        if (self.last.len != need) {
            if (self.last.len > 0) self.alloc.free(self.last);
            self.last = self.alloc.alloc(u8, need) catch &.{};
            if (self.last.len == 0) return;
        }
        offscreen.readBackBuffer(self.w, self.h, self.last);
        self.last_w = self.w;
        self.last_h = self.h;
    }
};

// ---- the platform edges: is a context current, and the swap ------------------------------------------
// Like GLX, WGL's swap names the *current* drawable or device context: the window layer made the context
// current against its own, and asking the context is the only safe way to name it after the fact.
extern fn glXGetCurrentContext() ?*const anyopaque;
extern fn glXGetCurrentDrawable() c_ulong;
extern fn glXSwapBuffers(display: ?*anyopaque, drawable: c_ulong) void;
extern fn wglGetCurrentContext() callconv(.winapi) ?*anyopaque;
extern fn wglGetCurrentDC() callconv(.winapi) ?*anyopaque;
extern fn SwapBuffers(hdc: ?*anyopaque) callconv(.winapi) c_int;

fn hasCurrentContext(native: Native) bool {
    return switch (native) {
        .x11 => if (comptime builtin.os.tag == .linux) glXGetCurrentContext() != null else false,
        .wayland => egl.hasCurrentContext(),
        .win32 => if (comptime builtin.os.tag == .windows) wglGetCurrentContext() != null else false,
        .cocoa => false,
        .headless => true,
    };
}

// ---- tests ---------------------------------------------------------------------------------------

fn pixel(px: []const u8, w: usize, x: usize, y: usize) [4]u8 {
    return px[(y * w + x) * 4 ..][0..4].*;
}

test "a headless frame draws fills and shapes, and reads back as top-left RGBA (skips with no EGL)" {
    const s = Surface.create(std.testing.allocator, .headless, 64, 32) catch return error.SkipZigTest;
    defer s.destroy();

    s.setClear(.{ .r = 1, .g = 0, .b = 0, .a = 1 });
    try std.testing.expect(s.begin());
    s.renderer.fillRect(10, 10, 20, 10, .{ .r = 0, .g = 1, .b = 0 });
    s.renderer.drawRoundRect(40, 5, 20, 20, 10, 0, .{ .r = 0, .g = 0, .b = 1 });
    s.end();

    var px: [64 * 32 * 4]u8 = undefined;
    try s.readPixels(&px);
    const red = [4]u8{ 255, 0, 0, 255 };
    try std.testing.expectEqual(red, pixel(&px, 64, 0, 0)); // the clear
    try std.testing.expectEqual(red, pixel(&px, 64, 63, 31));
    try std.testing.expectEqual([4]u8{ 0, 255, 0, 255 }, pixel(&px, 64, 15, 15)); // inside the fill
    try std.testing.expectEqual(red, pixel(&px, 64, 15, 25)); // below it: y runs down from the top
    try std.testing.expectEqual([4]u8{ 0, 0, 255, 255 }, pixel(&px, 64, 50, 15)); // the disc's centre
    try std.testing.expectEqual(red, pixel(&px, 64, 41, 6)); // the disc's corner is cut by the radius
}

test "a second frame clears the first, and a zero-sized surface draws nothing" {
    const s = Surface.create(std.testing.allocator, .headless, 16, 16) catch return error.SkipZigTest;
    defer s.destroy();

    s.setClear(.{ .r = 0, .g = 0, .b = 1, .a = 1 });
    try std.testing.expect(s.begin());
    s.renderer.fillRect(0, 0, 16, 16, .{ .r = 1, .g = 1, .b = 1 });
    s.end();
    try std.testing.expect(s.begin()); // a new frame: cleared to blue again
    s.end();
    var px: [16 * 16 * 4]u8 = undefined;
    try s.readPixels(&px);
    try std.testing.expectEqual([4]u8{ 0, 0, 255, 255 }, pixel(&px, 16, 8, 8));

    s.w = 0; // iconified
    try std.testing.expect(!s.begin());
    s.end(); // still safe
}
