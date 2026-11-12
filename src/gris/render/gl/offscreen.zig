//! An OpenGL context with no window: what a headless surface draws on. The context comes from EGL (a pbuffer,
//! on the surfaceless Mesa platform when it exists, else the default display) and everything is drawn into a
//! framebuffer object whose pixels `readRgba` returns. It runs wherever EGL does, including Mesa's software
//! rasterizer (llvmpipe), so tests and golden frames need no display and no GPU. Linux only.
const std = @import("std");
const gl = @import("api.zig");
const egl = @import("egl.zig");

/// Why an offscreen target could not be created.
pub const Error = error{ NoEgl, NoContext, FramebufferIncomplete };

/// A headless EGL context and framebuffer that can be read back as pixels.
pub const Target = struct {
    egl: egl.Egl,
    dpy: ?*anyopaque,
    ctx: ?*anyopaque,
    surf: ?*anyopaque,
    fbo: gl.GLuint = 0,
    color: gl.GLuint = 0,
    depth: gl.GLuint = 0,
    w: c_int = 0,
    h: c_int = 0,

    /// Makes a context current on this thread and binds a `w` x `h` framebuffer.
    pub fn init(w: c_int, h: c_int) Error!Target {
        const e = egl.get() orelse return Error.NoEgl;
        var dpy: ?*anyopaque = null;
        if (e.getPlatformDisplay) |get_platform_display|
            dpy = get_platform_display(egl.PLATFORM_SURFACELESS_MESA, null, null);
        var major: c_int = 0;
        var minor: c_int = 0;
        if (dpy == null or e.initialize(dpy, &major, &minor) == 0) {
            dpy = e.getDisplay(null);
            if (dpy == null or e.initialize(dpy, &major, &minor) == 0) return Error.NoContext;
        }
        errdefer _ = e.terminate(dpy);
        if (e.bindApi(egl.OPENGL_API) == 0) return Error.NoContext;

        const config_attribs = [_]c_int{
            egl.SURFACE_TYPE,    egl.PBUFFER_BIT,
            egl.RENDERABLE_TYPE, egl.OPENGL_BIT,
            egl.RED_SIZE,        8,
            egl.GREEN_SIZE,      8,
            egl.BLUE_SIZE,       8,
            egl.ALPHA_SIZE,      8,
            egl.NONE,
        };
        var config: ?*anyopaque = null;
        var n: c_int = 0;
        if (e.chooseConfig(dpy, &config_attribs, &config, 1, &n) == 0 or n < 1) return Error.NoContext;
        const context_attribs = [_]c_int{
            egl.CONTEXT_MAJOR_VERSION,       3,
            egl.CONTEXT_MINOR_VERSION,       3,
            egl.CONTEXT_OPENGL_PROFILE_MASK, egl.CONTEXT_OPENGL_CORE_PROFILE_BIT,
            egl.NONE,
        };
        const ctx = e.createContext(dpy, config, null, &context_attribs) orelse return Error.NoContext;
        errdefer _ = e.destroyContext(dpy, ctx);
        // a 1x1 pbuffer: the context needs *a* surface; the drawing goes to the framebuffer object
        const pbuffer_attribs = [_]c_int{ egl.WIDTH, 1, egl.HEIGHT, 1, egl.NONE };
        const surf = e.createPbuffer(dpy, config, &pbuffer_attribs) orelse return Error.NoContext;
        errdefer _ = e.destroySurface(dpy, surf);
        if (e.makeCurrent(dpy, surf, surf, ctx) == 0) return Error.NoContext;
        gl.load() catch return Error.NoContext;

        var t: Target = .{ .egl = e, .dpy = dpy, .ctx = ctx, .surf = surf };
        gl.glGenFramebuffers(1, @ptrCast(&t.fbo));
        gl.glGenRenderbuffers(1, @ptrCast(&t.color));
        gl.glGenRenderbuffers(1, @ptrCast(&t.depth));
        try t.resize(w, h);
        return t;
    }

    /// (Re)allocates the buffers for a new size and leaves the framebuffer bound.
    pub fn resize(self: *Target, w: c_int, h: c_int) Error!void {
        const ww = @max(w, 1);
        const hh = @max(h, 1);
        gl.glBindRenderbuffer(gl.GL_RENDERBUFFER, self.color);
        gl.glRenderbufferStorage(gl.GL_RENDERBUFFER, gl.GL_RGBA8, ww, hh);
        gl.glBindRenderbuffer(gl.GL_RENDERBUFFER, self.depth);
        gl.glRenderbufferStorage(gl.GL_RENDERBUFFER, gl.GL_DEPTH24_STENCIL8, ww, hh);
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.fbo);
        gl.glFramebufferRenderbuffer(
            gl.GL_FRAMEBUFFER,
            gl.GL_COLOR_ATTACHMENT0,
            gl.GL_RENDERBUFFER,
            self.color,
        );
        gl.glFramebufferRenderbuffer(
            gl.GL_FRAMEBUFFER,
            gl.GL_DEPTH_STENCIL_ATTACHMENT,
            gl.GL_RENDERBUFFER,
            self.depth,
        );
        self.w = ww;
        self.h = hh;
        if (gl.glCheckFramebufferStatus(gl.GL_FRAMEBUFFER) != gl.GL_FRAMEBUFFER_COMPLETE)
            return Error.FramebufferIncomplete;
    }

    /// The frame as tightly packed RGBA8, top row first. `out` must hold `w * h * 4` bytes.
    pub fn readRgba(self: *Target, out: []u8) bool {
        const need = @as(usize, @intCast(self.w)) * @as(usize, @intCast(self.h)) * 4;
        if (out.len < need) return false;
        gl.glBindFramebuffer(gl.GL_READ_FRAMEBUFFER, self.fbo);
        gl.glFinish();
        readBackBuffer(self.w, self.h, out[0..need]);
        return true;
    }

    pub fn deinit(self: *Target) void {
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, 0);
        gl.glDeleteFramebuffers(1, @ptrCast(&self.fbo));
        gl.glDeleteRenderbuffers(1, @ptrCast(&self.color));
        gl.glDeleteRenderbuffers(1, @ptrCast(&self.depth));
        _ = self.egl.makeCurrent(self.dpy, null, null, null);
        _ = self.egl.destroySurface(self.dpy, self.surf);
        _ = self.egl.destroyContext(self.dpy, self.ctx);
        _ = self.egl.terminate(self.dpy);
    }
};

/// Reads the bound read buffer into `out` as RGBA8, top row first (GL reads bottom-up, images are top-down).
pub fn readBackBuffer(w: c_int, h: c_int, out: []u8) void {
    gl.glPixelStorei(gl.GL_PACK_ALIGNMENT, 1);
    gl.glReadPixels(0, 0, w, h, gl.GL_RGBA, gl.GL_UNSIGNED_BYTE, out.ptr);
    flipRows(out, @intCast(w * 4));
}

/// Swaps the rows of `buf` end for end, in place.
pub fn flipRows(buf: []u8, stride: usize) void {
    if (stride == 0) return;
    const rows = buf.len / stride;
    var a: usize = 0;
    var b: usize = rows -| 1;
    while (a < b) : ({
        a += 1;
        b -= 1;
    }) {
        const ra = buf[a * stride ..][0..stride];
        const rb = buf[b * stride ..][0..stride];
        for (ra, rb) |*x, *y| std.mem.swap(u8, x, y);
    }
}

test "flipRows swaps whole rows" {
    var px = [_]u8{ 1, 1, 2, 2, 3, 3 };
    flipRows(&px, 2);
    try std.testing.expectEqualSlices(u8, &.{ 3, 3, 2, 2, 1, 1 }, &px);
    var one = [_]u8{ 9, 9 };
    flipRows(&one, 2);
    try std.testing.expectEqualSlices(u8, &.{ 9, 9 }, &one);
}

test "an offscreen target renders a clear colour and reads it back (skips with no EGL)" {
    var t = Target.init(8, 4) catch return error.SkipZigTest;
    defer t.deinit();
    gl.glClearColor(1, 0, 0, 1);
    gl.glClear(gl.GL_COLOR_BUFFER_BIT);
    var px: [8 * 4 * 4]u8 = undefined;
    try std.testing.expect(t.readRgba(&px));
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, px[0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, px[px.len - 4 ..]);
}
