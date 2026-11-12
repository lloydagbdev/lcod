//! The renderer: quads and anti-aliased shapes on OpenGL 3.3. Every quad of a frame is appended to one CPU
//! vertex buffer and drawn in as few calls as texture and blend changes allow (a draw call per quad made the
//! driver balloon by tens of MB). Shapes (rounded rectangles, segments) are drawn at once, after
//! flushing the batch so z-order holds, from a signed-distance function in the fragment shader.
//!
//! Coordinates are device pixels with the origin at the top left, y down.
const std = @import("std");
const gl = @import("api.zig");

/// A float RGBA colour in the form the GL shaders use.
pub const Color = struct { r: f32, g: f32, b: f32, a: f32 = 1.0 };
/// An opaque GL texture handle; 0 means "none".
pub const Texture = u32;

/// What a texture holds per pixel: one coverage byte, or RGBA (also the LCD text atlas, whose RGB is the
/// per-subpixel coverage).
pub const Format = enum { r8, rgba8 };

/// What the fragment shader does with a vertex; also the vertex attribute `aMode`.
const Mode = enum(u8) {
    /// Coverage text and plain fills: colour with alpha scaled by the texture's red channel.
    gray = 0,
    /// Subpixel text: per-channel coverage from the texture's RGB.
    lcd = 1,
    rounded_rect = 2,
    segment = 3,
};

// x, y, u, v, r, g, b, a, mode
const floats_per_vertex = 9;
const verts_per_quad = 6;

/// Room for the 1 px coverage falloff around a shape.
const shape_margin: f32 = 1.5;

const vertex_src =
    \\#version 330 core
    \\layout(location = 0) in vec2 aPos;
    \\layout(location = 1) in vec2 aUV;
    \\layout(location = 2) in vec4 aColor;
    \\layout(location = 3) in float aMode;
    \\uniform mat4 uProj;
    \\out vec2 vUV;
    \\out vec4 vColor;
    \\out float vMode;
    \\void main() {
    \\    vUV = aUV;
    \\    vColor = aColor;
    \\    vMode = aMode;
    \\    gl_Position = uProj * vec4(aPos, 0.0, 1.0);
    \\}
;

const fragment_src =
    \\#version 330 core
    \\in vec2 vUV;
    \\in vec4 vColor;
    \\in float vMode;
    \\layout(location = 0, index = 0) out vec4 FragColor;
    \\layout(location = 0, index = 1) out vec4 FragCoverage;
    \\uniform sampler2D uTex;
    \\uniform vec4 uBox;   // shapes: rounded rect: centre.xy (gl space), half-w, half-h; segment: a.xy, b.xy
    \\uniform vec4 uMeta;  // rounded rect: radius, border width; segment: half-width, round caps
    \\void main() {
    \\    if (vMode > 2.5) {
    \\        // Anti-aliased thick segment from a to b; uMeta.y > 0.5 rounds the caps (a capsule), else butt
    \\        // caps (an oriented rectangle).
    \\        vec2 a = uBox.xy, b = uBox.zw;
    \\        vec2 pa = gl_FragCoord.xy - a, ba = b - a;
    \\        float hw = uMeta.x;
    \\        float cov;
    \\        if (uMeta.y > 0.5) {
    \\            float h = clamp(dot(pa, ba) / max(dot(ba, ba), 1e-6), 0.0, 1.0);
    \\            cov = clamp(0.5 - (length(pa - ba * h) - hw), 0.0, 1.0);
    \\        } else {
    \\            float L = max(length(ba), 1e-6);
    \\            vec2 n = ba / L;      // along the segment
    \\            vec2 m = vec2(-n.y, n.x);
    \\            vec2 d = vec2(abs(dot(pa, n) - L * 0.5) - L * 0.5, abs(dot(pa, m)) - hw);
    \\            cov = clamp(0.5 - (min(max(d.x, d.y), 0.0) + length(max(d, vec2(0.0)))), 0.0, 1.0);
    \\        }
    \\        FragColor = vec4(vColor.rgb, vColor.a * cov);
    \\        FragCoverage = vec4(0.0);
    \\    } else if (vMode > 1.5) {
    \\        // Anti-aliased rounded rectangle (a ring when uMeta.y > 0) from a signed-distance function.
    \\        vec2 p = abs(gl_FragCoord.xy - uBox.xy);
    \\        float r = min(uMeta.x, min(uBox.z, uBox.w));
    \\        vec2 q = p - uBox.zw + vec2(r);
    \\        float sd = min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
    \\        float cov = clamp(0.5 - sd, 0.0, 1.0);
    \\        if (uMeta.y > 0.0) {
    \\            float ri = max(0.0, r - uMeta.y);
    \\            vec2 hi = max(vec2(0.0), uBox.zw - vec2(uMeta.y));
    \\            vec2 qi = p - hi + vec2(ri);
    \\            float sdi = min(max(qi.x, qi.y), 0.0) + length(max(qi, 0.0)) - ri;
    \\            cov -= clamp(0.5 - sdi, 0.0, 1.0);
    \\        }
    \\        FragColor = vec4(vColor.rgb, vColor.a * cov);
    \\        FragCoverage = vec4(0.0);
    \\    } else if (vMode > 0.5) {
    \\        // Subpixel text: per-channel coverage. The ClearType equation over the destination is
    \\        // out = text*cov + dst*(1-cov), which needs the coverage as the second blend source
    \\        // (dual-source blending, ONE, ONE_MINUS_SRC1_COLOR); the source colour (text*cov) is only
    \\        // right for white text.
    \\        vec3 cov = texture(uTex, vUV).rgb * vColor.a;
    \\        FragColor = vec4(vColor.rgb * cov, 1.0);
    \\        FragCoverage = vec4(cov, 1.0);
    \\    } else {
    \\        float coverage = texture(uTex, vUV).r;
    \\        FragColor = vec4(vColor.rgb, vColor.a * coverage);
    \\        FragCoverage = vec4(0.0);
    \\    }
    \\}
;

/// The GL 3.3 renderer: batched quads, text coverage and anti-aliased shapes.
pub const Renderer = struct {
    alloc: std.mem.Allocator,
    program: gl.GLuint = 0,
    vao: gl.GLuint = 0,
    vbo: gl.GLuint = 0,
    /// A 1x1 texture of full coverage: what plain fills sample.
    white: gl.GLuint = 0,
    u_proj: gl.GLint = -1,
    u_tex: gl.GLint = -1,
    u_box: gl.GLint = -1,
    u_meta: gl.GLint = -1,
    verts: std.ArrayList(f32) = .empty,
    batch_tex: gl.GLuint = 0,
    batch_mode: Mode = .gray,
    /// Inside `roundCorners`: shapes mask the frame instead of painting on it.
    mask_pass: bool = false,
    fb_w: c_int = 0,
    fb_h: c_int = 0,
    /// Scratch texture for `drawCoverage` (made on first use). It starts small and grows (a power of two) to
    /// what a mask needs, up to `coverage_max_*`, instead of costing its largest size from the first icon.
    cov_tex: gl.GLuint = 0,
    cov_w: u32 = 0,
    cov_h: u32 = 0,

    /// The largest mask `drawCoverage` takes; a bigger shape is drawn in bands.
    pub const coverage_max_w: u32 = 4096;
    pub const coverage_max_h: u32 = 512;

    /// Needs a GL 3.3 context current on this thread.
    pub fn init(alloc: std.mem.Allocator) !Renderer {
        try gl.load();
        var self: Renderer = .{ .alloc = alloc };

        const vs = try compile(gl.GL_VERTEX_SHADER, vertex_src);
        defer gl.glDeleteShader(vs);
        const fs = try compile(gl.GL_FRAGMENT_SHADER, fragment_src);
        defer gl.glDeleteShader(fs);

        self.program = gl.glCreateProgram();
        gl.glAttachShader(self.program, vs);
        gl.glAttachShader(self.program, fs);
        gl.glLinkProgram(self.program);
        var ok: gl.GLint = 0;
        gl.glGetProgramiv(self.program, gl.GL_LINK_STATUS, &ok);
        if (ok == 0) {
            logProgram(self.program);
            return error.ShaderLinkFailed;
        }

        self.u_proj = gl.glGetUniformLocation(self.program, "uProj");
        self.u_tex = gl.glGetUniformLocation(self.program, "uTex");
        self.u_box = gl.glGetUniformLocation(self.program, "uBox");
        self.u_meta = gl.glGetUniformLocation(self.program, "uMeta");

        const stride = floats_per_vertex * @sizeOf(gl.GLfloat);
        gl.glGenVertexArrays(1, @ptrCast(&self.vao));
        gl.glGenBuffers(1, @ptrCast(&self.vbo));
        gl.glBindVertexArray(self.vao);
        gl.glBindBuffer(gl.GL_ARRAY_BUFFER, self.vbo);
        // position, uv, colour, mode
        const attribs = [_]struct { size: gl.GLint, offset: usize }{
            .{ .size = 2, .offset = 0 },
            .{ .size = 2, .offset = 2 },
            .{ .size = 4, .offset = 4 },
            .{ .size = 1, .offset = 8 },
        };
        for (attribs, 0..) |a, i| {
            gl.glEnableVertexAttribArray(@intCast(i));
            gl.glVertexAttribPointer(
                @intCast(i),
                a.size,
                gl.GL_FLOAT,
                gl.GL_FALSE,
                stride,
                @ptrFromInt(a.offset * @sizeOf(gl.GLfloat)),
            );
        }
        gl.glBindVertexArray(0);

        self.white = newTexture(1, 1, .r8, &.{255}, gl.GL_NEAREST);

        gl.glDisable(gl.GL_DEPTH_TEST);
        gl.glEnable(gl.GL_BLEND);
        gl.glBlendFunc(gl.GL_SRC_ALPHA, gl.GL_ONE_MINUS_SRC_ALPHA);
        return self;
    }

    pub fn deinit(self: *Renderer) void {
        self.verts.deinit(self.alloc);
        if (self.cov_tex != 0) gl.glDeleteTextures(1, @ptrCast(&self.cov_tex));
        gl.glDeleteTextures(1, @ptrCast(&self.white));
        gl.glDeleteBuffers(1, @ptrCast(&self.vbo));
        gl.glDeleteVertexArrays(1, @ptrCast(&self.vao));
        gl.glDeleteProgram(self.program);
    }

    /// Starts a frame of `w` x `h` pixels: viewport, projection, an empty batch. It does not clear.
    pub fn begin(self: *Renderer, w: c_int, h: c_int) void {
        gl.glViewport(0, 0, w, h);
        self.fb_w = w;
        self.fb_h = h;
        gl.glDisable(gl.GL_SCISSOR_TEST);

        const fw: f32 = @floatFromInt(w);
        const fh: f32 = @floatFromInt(h);
        const proj = [16]gl.GLfloat{
            2.0 / fw, 0,         0,  0,
            0,        -2.0 / fh, 0,  0,
            0,        0,         -1, 0,
            -1,       1,         0,  1,
        };
        gl.glUseProgram(self.program);
        gl.glUniformMatrix4fv(self.u_proj, 1, gl.GL_FALSE, &proj);
        gl.glUniform1i(self.u_tex, 0);

        self.verts.clearRetainingCapacity();
        self.batch_tex = 0;
        self.batch_mode = .gray;
    }

    /// Draws what the batch still holds.
    pub fn end(self: *Renderer) void {
        self.flush();
    }

    // ---- clip ----

    pub fn setClip(self: *Renderer, x: f32, y: f32, w: f32, h: f32) void {
        self.flush();
        gl.glEnable(gl.GL_SCISSOR_TEST);
        const iy: gl.GLint = @intFromFloat(y);
        const ih: gl.GLint = @intFromFloat(h);
        gl.glScissor(@intFromFloat(x), self.fb_h - (iy + ih), @intFromFloat(w), ih);
    }

    pub fn clearClip(self: *Renderer) void {
        self.flush();
        gl.glDisable(gl.GL_SCISSOR_TEST);
    }

    // ---- textures ----

    /// A texture of `w` x `h`, zero-filled (a texture made with no data is undefined, and linear
    /// sampling at a glyph's edge reads that garbage).
    pub fn createTexture(self: *Renderer, w: u32, h: u32, format: Format) !Texture {
        const zeros = try self.alloc.alloc(u8, @as(usize, w) * h * bytesPerPixel(format));
        defer self.alloc.free(zeros);
        @memset(zeros, 0);
        return newTexture(w, h, format, zeros, gl.GL_LINEAR);
    }

    pub fn updateTexture(
        _: *Renderer,
        tex: Texture,
        x: u32,
        y: u32,
        w: u32,
        h: u32,
        format: Format,
        pixels: [*]const u8,
    ) void {
        gl.glBindTexture(gl.GL_TEXTURE_2D, tex);
        gl.glPixelStorei(gl.GL_UNPACK_ALIGNMENT, 1);
        gl.glTexSubImage2D(
            gl.GL_TEXTURE_2D,
            0,
            @intCast(x),
            @intCast(y),
            @intCast(w),
            @intCast(h),
            glFormat(format),
            gl.GL_UNSIGNED_BYTE,
            pixels,
        );
    }

    pub fn freeTexture(_: *Renderer, tex: Texture) void {
        var t = tex;
        gl.glDeleteTextures(1, @ptrCast(&t));
    }

    // ---- drawing ----

    pub fn fillRect(self: *Renderer, x: f32, y: f32, w: f32, h: f32, color: Color) void {
        self.addQuad(self.white, x, y, w, h, .{ 0, 0, 1, 1 }, color, .gray);
    }

    /// A glyph quad: `tex` holds per-subpixel (RGB) coverage, blended per channel. `uv` is (u0, v0, u1, v1).
    pub fn drawLcd(
        self: *Renderer,
        tex: Texture,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        uv: [4]f32,
        color: Color,
    ) void {
        self.addQuad(tex, x, y, w, h, uv, color, .lcd);
    }

    /// A one-byte-per-pixel coverage mask (`w` x `h`, row-major) drawn in `color` with its top-left at
    /// device pixel (x, y): how a path made on the CPU reaches the screen with the same soft edge as a
    /// glyph. Drawn at once (the scratch texture is reused by the next mask). Masks larger than
    /// `coverage_max_*` are not drawn.
    pub fn drawCoverage(
        self: *Renderer,
        x: i32,
        y: i32,
        w: u32,
        h: u32,
        pixels: []const u8,
        color: Color,
    ) void {
        if (w == 0 or h == 0 or w > coverage_max_w or h > coverage_max_h) return;
        if (pixels.len < @as(usize, w) * h) return;
        self.flush();
        if (self.cov_tex == 0 or w > self.cov_w or h > self.cov_h) {
            const nw = @min(
                coverage_max_w,
                @max(self.cov_w, std.math.ceilPowerOfTwoAssert(u32, @max(w, 256))),
            );
            const nh = @min(
                coverage_max_h,
                @max(self.cov_h, std.math.ceilPowerOfTwoAssert(u32, @max(h, 128))),
            );
            const tex = self.createTexture(nw, nh, .r8) catch return;
            if (self.cov_tex != 0) gl.glDeleteTextures(1, @ptrCast(&self.cov_tex));
            self.cov_tex = tex;
            self.cov_w = nw;
            self.cov_h = nh;
        }
        self.updateTexture(self.cov_tex, 0, 0, w, h, .r8, pixels.ptr);
        const u_hi: f32 = @as(f32, @floatFromInt(w)) / @as(f32, @floatFromInt(self.cov_w));
        const v_hi: f32 = @as(f32, @floatFromInt(h)) / @as(f32, @floatFromInt(self.cov_h));
        // on whole pixels the texels land 1:1 on the screen's pixels
        self.addQuad(
            self.cov_tex,
            @floatFromInt(x),
            @floatFromInt(y),
            @floatFromInt(w),
            @floatFromInt(h),
            .{ 0, 0, u_hi, v_hi },
            color,
            .gray,
        );
        self.flush();
    }

    /// An anti-aliased rounded rectangle, or with `border` > 0 a ring of that width. `radius` of at
    /// least half the shorter side makes a disc.
    pub fn drawRoundRect(
        self: *Renderer,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        radius: f32,
        border: f32,
        color: Color,
    ) void {
        if (w <= 0 or h <= 0) return;
        self.emitShape(
            .rounded_rect,
            .{ x + w / 2, self.glY(y + h / 2), w / 2, h / 2 },
            .{ radius, border },
            x - shape_margin,
            y - shape_margin,
            x + w + shape_margin,
            y + h + shape_margin,
            color,
        );
    }

    /// An anti-aliased thick line, `width` pixels wide. `round_caps` gives a capsule; otherwise the ends are
    /// butt (an oriented rectangle).
    pub fn drawSegment(
        self: *Renderer,
        x0: f32,
        y0: f32,
        x1: f32,
        y1: f32,
        width: f32,
        round_caps: bool,
        color: Color,
    ) void {
        if (width <= 0) return;
        const hw = width / 2;
        self.emitShape(
            .segment,
            .{ x0, self.glY(y0), x1, self.glY(y1) },
            .{ hw, if (round_caps) 1 else 0 },
            @min(x0, x1) - hw - shape_margin,
            @min(y0, y1) - hw - shape_margin,
            @max(x0, x1) + hw + shape_margin,
            @max(y0, y1) + hw + shape_margin,
            color,
        );
    }

    // ---- window opacity and corners: passes over the finished frame ----

    /// One full-window pass: opacity < 1 premultiplies the frame by it (`dst *= opacity`) so the compositor
    /// blends the window uniformly; opacity >= 1 forces alpha to 1, so an in-window dim (a scrim) cannot leak
    /// the desktop through.
    pub fn applyOpacity(self: *Renderer, opacity: f32) void {
        self.flush();
        const opaque_frame = opacity >= 1.0;
        if (opaque_frame) {
            gl.glColorMask(gl.GL_FALSE, gl.GL_FALSE, gl.GL_FALSE, gl.GL_TRUE);
            gl.glBlendFunc(gl.GL_ONE, gl.GL_ZERO); // dst.a = src.a = 1
        } else {
            gl.glColorMask(gl.GL_TRUE, gl.GL_TRUE, gl.GL_TRUE, gl.GL_TRUE);
            gl.glBlendFunc(gl.GL_ZERO, gl.GL_SRC_ALPHA); // dst *= src.a
        }
        const w: f32 = @floatFromInt(self.fb_w);
        const h: f32 = @floatFromInt(self.fb_h);
        self.drawVerts(&quad(
            0,
            0,
            w,
            h,
            .{ 0, 0, 0, 0 },
            .{ 0, 0, 0, if (opaque_frame) 1.0 else opacity },
            .gray,
        ));
        gl.glColorMask(gl.GL_TRUE, gl.GL_TRUE, gl.GL_TRUE, gl.GL_TRUE);
        gl.glBlendFunc(gl.GL_SRC_ALPHA, gl.GL_ONE_MINUS_SRC_ALPHA);
    }

    /// Rounds the window's corners: each corner square of the frame is multiplied by the coverage of
    /// a rounded rectangle the size of the window, so what lies outside the curve becomes transparent
    /// (premultiplied) with an anti-aliased edge. Needs a framebuffer with alpha and a compositor that
    /// blends it; run after `applyOpacity`, at the end of the frame.
    pub fn roundCorners(self: *Renderer, radius: f32) void {
        if (!(radius >= 1)) return;
        const w: f32 = @floatFromInt(self.fb_w);
        const h: f32 = @floatFromInt(self.fb_h);
        const r = @min(radius, @min(w, h) / 2);
        const q = r + 2; // the curve plus the coverage falloff
        self.flush();
        self.mask_pass = true;
        defer self.mask_pass = false;
        const white: Color = .{ .r = 1, .g = 1, .b = 1, .a = 1 };
        const box = [4]f32{ w / 2, h / 2, w / 2, h / 2 };
        self.emitShape(.rounded_rect, box, .{ r, 0 }, 0, 0, q, q, white);
        self.emitShape(.rounded_rect, box, .{ r, 0 }, w - q, 0, w, q, white);
        self.emitShape(.rounded_rect, box, .{ r, 0 }, 0, h - q, q, h, white);
        self.emitShape(.rounded_rect, box, .{ r, 0 }, w - q, h - q, w, h, white);
        gl.glBlendFunc(gl.GL_SRC_ALPHA, gl.GL_ONE_MINUS_SRC_ALPHA);
    }

    // ---- internals ----

    /// A y in device pixels (down from the top) as `gl_FragCoord` has it (up from the bottom).
    fn glY(self: *const Renderer, y: f32) f32 {
        return @as(f32, @floatFromInt(self.fb_h)) - y;
    }

    /// One shape as an immediate quad over the box `(qx0, qy0)`-`(qx1, qy1)`; `box` and `meta` are the shader
    /// uniforms.
    fn emitShape(
        self: *Renderer,
        mode: Mode,
        box: [4]f32,
        meta: [2]f32,
        qx0: f32,
        qy0: f32,
        qx1: f32,
        qy1: f32,
        color: Color,
    ) void {
        self.flush();
        gl.glUseProgram(self.program);
        // a mask pass multiplies what is there by the shape's coverage (dst *= src.a)
        if (self.mask_pass)
            gl.glBlendFunc(gl.GL_ZERO, gl.GL_SRC_ALPHA)
        else
            gl.glBlendFunc(gl.GL_SRC_ALPHA, gl.GL_ONE_MINUS_SRC_ALPHA);
        gl.glColorMask(gl.GL_TRUE, gl.GL_TRUE, gl.GL_TRUE, gl.GL_TRUE);
        gl.glUniform4f(self.u_box, box[0], box[1], box[2], box[3]);
        gl.glUniform4f(self.u_meta, meta[0], meta[1], 0, 0);
        self.drawVerts(&quad(
            qx0,
            qy0,
            qx1 - qx0,
            qy1 - qy0,
            .{ 0, 0, 0, 0 },
            .{ color.r, color.g, color.b, color.a },
            mode,
        ));
        // the batch is empty now; the next addQuad starts a fresh one
        self.batch_tex = 0;
        self.batch_mode = .gray;
    }

    /// Draws `verts` (one quad) now, sampling the white texture.
    fn drawVerts(self: *Renderer, verts: *const [verts_per_quad * floats_per_vertex]f32) void {
        gl.glBindBuffer(gl.GL_ARRAY_BUFFER, self.vbo);
        gl.glBufferData(gl.GL_ARRAY_BUFFER, @sizeOf(@TypeOf(verts.*)), verts, gl.GL_DYNAMIC_DRAW);
        gl.glBindTexture(gl.GL_TEXTURE_2D, self.white);
        gl.glBindVertexArray(self.vao);
        gl.glDrawArrays(gl.GL_TRIANGLES, 0, verts_per_quad);
        gl.glBindVertexArray(0);
    }

    fn addQuad(
        self: *Renderer,
        tex: Texture,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        uv: [4]f32,
        color: Color,
        mode: Mode,
    ) void {
        if ((tex != self.batch_tex or mode != self.batch_mode) and self.verts.items.len > 0) self.flush();
        self.batch_tex = tex;
        self.batch_mode = mode;
        const q = quad(x, y, w, h, uv, .{ color.r, color.g, color.b, color.a }, mode);
        self.verts.appendSlice(self.alloc, &q) catch return;
    }

    fn flush(self: *Renderer) void {
        const n = self.verts.items.len;
        if (n == 0) return;

        if (self.batch_mode == .lcd) {
            // out = text*cov + dst*(1-cov): the coverage is the second source
            gl.glBlendFunc(gl.GL_ONE, gl.GL_ONE_MINUS_SRC1_COLOR);
        } else {
            gl.glBlendFunc(gl.GL_SRC_ALPHA, gl.GL_ONE_MINUS_SRC_ALPHA);
        }
        gl.glBindBuffer(gl.GL_ARRAY_BUFFER, self.vbo);
        gl.glBufferData(
            gl.GL_ARRAY_BUFFER,
            @intCast(n * @sizeOf(f32)),
            self.verts.items.ptr,
            gl.GL_DYNAMIC_DRAW,
        );
        gl.glBindTexture(gl.GL_TEXTURE_2D, self.batch_tex);
        gl.glBindVertexArray(self.vao);
        gl.glDrawArrays(gl.GL_TRIANGLES, 0, @intCast(n / floats_per_vertex));
        gl.glBindVertexArray(0);
        self.verts.clearRetainingCapacity();
    }
};

/// The six vertices of an axis-aligned quad: two triangles.
fn quad(
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    uv: [4]f32,
    c: [4]f32,
    mode: Mode,
) [verts_per_quad * floats_per_vertex]f32 {
    const x1 = x + w;
    const y1 = y + h;
    const m: f32 = @floatFromInt(@backingInt(mode));
    const corners = [verts_per_quad][4]f32{
        .{ x, y, uv[0], uv[1] },
        .{ x1, y, uv[2], uv[1] },
        .{ x1, y1, uv[2], uv[3] },
        .{ x, y, uv[0], uv[1] },
        .{ x1, y1, uv[2], uv[3] },
        .{ x, y1, uv[0], uv[3] },
    };
    var out: [verts_per_quad * floats_per_vertex]f32 = undefined;
    for (corners, 0..) |v, i| {
        out[i * floats_per_vertex ..][0..floats_per_vertex].* = .{
            v[0], v[1], v[2], v[3], c[0], c[1], c[2], c[3], m,
        };
    }
    return out;
}

fn bytesPerPixel(format: Format) usize {
    return switch (format) {
        .r8 => 1,
        .rgba8 => 4,
    };
}

fn glFormat(format: Format) gl.GLenum {
    return switch (format) {
        .r8 => gl.GL_RED,
        .rgba8 => gl.GL_RGBA,
    };
}

fn newTexture(w: u32, h: u32, format: Format, pixels: []const u8, filter: gl.GLint) Texture {
    var tex: gl.GLuint = 0;
    gl.glGenTextures(1, @ptrCast(&tex));
    gl.glBindTexture(gl.GL_TEXTURE_2D, tex);
    gl.glPixelStorei(gl.GL_UNPACK_ALIGNMENT, 1);
    // Linear for glyphs: they are placed at fractional x, so nearest would snap each to a different texel and
    // roughen the edges.
    gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_MIN_FILTER, filter);
    gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_MAG_FILTER, filter);
    gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_WRAP_S, gl.GL_CLAMP_TO_EDGE);
    gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_WRAP_T, gl.GL_CLAMP_TO_EDGE);
    const internal: gl.GLint = switch (format) {
        .r8 => gl.GL_R8,
        .rgba8 => gl.GL_RGBA8,
    };
    gl.glTexImage2D(
        gl.GL_TEXTURE_2D,
        0,
        internal,
        @intCast(w),
        @intCast(h),
        0,
        glFormat(format),
        gl.GL_UNSIGNED_BYTE,
        pixels.ptr,
    );
    return tex;
}

fn compile(kind: gl.GLenum, src: []const u8) !gl.GLuint {
    const shader = gl.glCreateShader(kind);
    const srcs = [1][*]const gl.GLchar{src.ptr};
    var lens = [1]gl.GLint{@intCast(src.len)};
    gl.glShaderSource(shader, 1, &srcs, &lens);
    gl.glCompileShader(shader);
    var ok: gl.GLint = 0;
    gl.glGetShaderiv(shader, gl.GL_COMPILE_STATUS, &ok);
    if (ok == 0) {
        var buf: [1024]u8 = undefined;
        var len: gl.GLint = 0;
        gl.glGetShaderiv(shader, gl.GL_INFO_LOG_LENGTH, &len);
        const n = @min(@as(usize, @intCast(len)), buf.len);
        gl.glGetShaderInfoLog(shader, @intCast(n), null, &buf);
        std.log.err("shader compile failed: {s}", .{buf[0..n]});
        gl.glDeleteShader(shader);
        return error.ShaderCompileFailed;
    }
    return shader;
}

fn logProgram(program: gl.GLuint) void {
    var buf: [1024]u8 = undefined;
    var len: gl.GLint = 0;
    gl.glGetProgramiv(program, gl.GL_INFO_LOG_LENGTH, &len);
    const n = @min(@as(usize, @intCast(len)), buf.len);
    gl.glGetProgramInfoLog(program, @intCast(n), null, &buf);
    std.log.err("program link failed: {s}", .{buf[0..n]});
}

test "a fill is one quad of six vertices, and a change of texture or mode starts another batch" {
    var r: Renderer = .{ .alloc = std.testing.allocator };
    defer r.verts.deinit(r.alloc);
    r.fillRect(10, 20, 30, 40, .{ .r = 1, .g = 0, .b = 0 });
    try std.testing.expectEqual(@as(usize, verts_per_quad * floats_per_vertex), r.verts.items.len);
    // first vertex: x, y, u, v, r, g, b, a, mode
    try std.testing.expectEqualSlices(f32, &.{ 10, 20, 0, 0, 1, 0, 0, 1, 0 }, r.verts.items[0..9]);
    // the last of the six is the bottom-left corner
    try std.testing.expectEqualSlices(f32, &.{ 10, 60, 0, 1 }, r.verts.items[45..49]);
    // a second fill with the same texture and mode joins the batch
    r.fillRect(0, 0, 1, 1, .{ .r = 0, .g = 0, .b = 0 });
    try std.testing.expectEqual(@as(usize, 2 * verts_per_quad * floats_per_vertex), r.verts.items.len);
}

test "quad winds two triangles over the same four corners" {
    const q = quad(0, 0, 2, 3, .{ 0, 0, 1, 1 }, .{ 0, 0, 0, 1 }, .lcd);
    try std.testing.expectEqual(@as(f32, 1), q[8]); // the mode rides on every vertex
    try std.testing.expectEqual(@as(f32, 1), q[53]);
    // positions of vertices 2 and 4 (the shared diagonal) agree
    try std.testing.expectEqualSlices(f32, q[18..20], q[36..38]);
}
