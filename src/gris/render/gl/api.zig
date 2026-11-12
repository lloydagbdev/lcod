//! The OpenGL entry points this library uses, declared by hand: types, constants, the GL 1.1 functions the
//! GL library exports itself, and the newer ones resolved at run time by `load` once a context is current.
//! One file for Linux and Windows; only the calling convention and the lookup differ.
//! The constants mirror the OpenGL headers and keep their names; only the non-obvious helpers here are
//! documented individually.
const std = @import("std");
const builtin = @import("builtin");

/// `APIENTRY` is stdcall on 32-bit Windows and the C convention elsewhere. `.winapi` is chosen by CPU
/// architecture, not OS (on x86_64 Linux it is the Windows x64 ABI), so it is gated on the OS.
const cc: std.builtin.CallingConvention = if (builtin.os.tag == .windows) .winapi else .c;

pub const GLenum = u32;
pub const GLboolean = u8;
pub const GLbitfield = u32;
pub const GLint = i32;
pub const GLuint = u32;
pub const GLsizei = i32;
pub const GLfloat = f32;
pub const GLclampf = f32;
pub const GLchar = u8;
pub const GLsizeiptr = isize;

pub const GL_COLOR_BUFFER_BIT = 0x4000;
pub const GL_DEPTH_TEST = 0x0B71;
pub const GL_BLEND = 0x0BE2;
pub const GL_SCISSOR_TEST = 0x0C11;
pub const GL_ZERO = 0;
pub const GL_ONE = 1;
pub const GL_SRC_ALPHA = 0x0302;
pub const GL_ONE_MINUS_SRC_ALPHA = 0x0303;
pub const GL_ONE_MINUS_SRC1_COLOR = 0x88FA;
pub const GL_TEXTURE_2D = 0x0DE1;
pub const GL_TEXTURE_MIN_FILTER = 0x2801;
pub const GL_TEXTURE_MAG_FILTER = 0x2800;
pub const GL_TEXTURE_WRAP_S = 0x2802;
pub const GL_TEXTURE_WRAP_T = 0x2803;
pub const GL_NEAREST = 0x2600;
pub const GL_LINEAR = 0x2601;
pub const GL_CLAMP_TO_EDGE = 0x812F;
pub const GL_R8 = 0x8229;
pub const GL_RGBA8 = 0x8058;
pub const GL_RED = 0x1903;
pub const GL_RGBA = 0x1908;
pub const GL_UNSIGNED_BYTE = 0x1401;
pub const GL_FLOAT = 0x1406;
pub const GL_FALSE = 0;
pub const GL_TRUE = 1;
pub const GL_TRIANGLES = 0x0004;
pub const GL_ARRAY_BUFFER = 0x8892;
pub const GL_DYNAMIC_DRAW = 0x88E8;
pub const GL_VERTEX_SHADER = 0x8B31;
pub const GL_FRAGMENT_SHADER = 0x8B30;
pub const GL_COMPILE_STATUS = 0x8B81;
pub const GL_LINK_STATUS = 0x8B82;
pub const GL_INFO_LOG_LENGTH = 0x8B84;
pub const GL_UNPACK_ALIGNMENT = 0x0CF5;
pub const GL_PACK_ALIGNMENT = 0x0D05;
pub const GL_RENDERER = 0x1F01;
pub const GL_FRAMEBUFFER = 0x8D40;
pub const GL_READ_FRAMEBUFFER = 0x8CA8;
pub const GL_RENDERBUFFER = 0x8D41;
pub const GL_COLOR_ATTACHMENT0 = 0x8CE0;
pub const GL_DEPTH_STENCIL_ATTACHMENT = 0x821A;
pub const GL_DEPTH24_STENCIL8 = 0x88F0;
pub const GL_FRAMEBUFFER_COMPLETE = 0x8CD5;

// ---- GL 1.1: exported by the GL library itself (libGL, opengl32) -------------------------------------
pub extern fn glClear(mask: GLbitfield) callconv(cc) void;
pub extern fn glClearColor(r: GLclampf, g: GLclampf, b: GLclampf, a: GLclampf) callconv(cc) void;
pub extern fn glViewport(x: GLint, y: GLint, w: GLsizei, h: GLsizei) callconv(cc) void;
pub extern fn glEnable(cap: GLenum) callconv(cc) void;
pub extern fn glDisable(cap: GLenum) callconv(cc) void;
pub extern fn glBlendFunc(sfactor: GLenum, dfactor: GLenum) callconv(cc) void;
pub extern fn glScissor(x: GLint, y: GLint, w: GLsizei, h: GLsizei) callconv(cc) void;
pub extern fn glGenTextures(n: GLsizei, textures: [*]GLuint) callconv(cc) void;
pub extern fn glBindTexture(target: GLenum, texture: GLuint) callconv(cc) void;
pub extern fn glTexImage2D(
    target: GLenum,
    level: GLint,
    internal_format: GLint,
    w: GLsizei,
    h: GLsizei,
    border: GLint,
    format: GLenum,
    ty: GLenum,
    data: ?*const anyopaque,
) callconv(cc) void;
pub extern fn glTexSubImage2D(
    target: GLenum,
    level: GLint,
    x: GLint,
    y: GLint,
    w: GLsizei,
    h: GLsizei,
    format: GLenum,
    ty: GLenum,
    data: ?*const anyopaque,
) callconv(cc) void;
pub extern fn glTexParameteri(target: GLenum, pname: GLenum, param: GLint) callconv(cc) void;
pub extern fn glDeleteTextures(n: GLsizei, textures: [*]const GLuint) callconv(cc) void;
pub extern fn glPixelStorei(pname: GLenum, param: GLint) callconv(cc) void;
pub extern fn glColorMask(r: GLboolean, g: GLboolean, b: GLboolean, a: GLboolean) callconv(cc) void;
pub extern fn glDrawArrays(mode: GLenum, first: GLint, count: GLsizei) callconv(cc) void;
pub extern fn glReadPixels(
    x: GLint,
    y: GLint,
    w: GLsizei,
    h: GLsizei,
    format: GLenum,
    ty: GLenum,
    data: ?*anyopaque,
) callconv(cc) void;
pub extern fn glGetString(name: GLenum) callconv(cc) ?[*:0]const u8;
pub extern fn glFinish() callconv(cc) void;

// ---- GL 2.0 to 3.3: resolved by `load` (every `pub var gl*` below) ---------------------------------
pub var glCreateShader: *const fn (GLenum) callconv(cc) GLuint = undefined;
pub var glShaderSource: *const fn (
    GLuint,
    GLsizei,
    [*]const [*]const GLchar,
    ?[*]const GLint,
) callconv(cc) void = undefined;
pub var glCompileShader: *const fn (GLuint) callconv(cc) void = undefined;
pub var glGetShaderiv: *const fn (GLuint, GLenum, *GLint) callconv(cc) void = undefined;
pub var glGetShaderInfoLog: *const fn (GLuint, GLsizei, ?*GLsizei, [*]GLchar) callconv(cc) void = undefined;
pub var glDeleteShader: *const fn (GLuint) callconv(cc) void = undefined;
pub var glCreateProgram: *const fn () callconv(cc) GLuint = undefined;
pub var glAttachShader: *const fn (GLuint, GLuint) callconv(cc) void = undefined;
pub var glLinkProgram: *const fn (GLuint) callconv(cc) void = undefined;
pub var glGetProgramiv: *const fn (GLuint, GLenum, *GLint) callconv(cc) void = undefined;
pub var glGetProgramInfoLog: *const fn (GLuint, GLsizei, ?*GLsizei, [*]GLchar) callconv(cc) void = undefined;
pub var glUseProgram: *const fn (GLuint) callconv(cc) void = undefined;
pub var glDeleteProgram: *const fn (GLuint) callconv(cc) void = undefined;
pub var glGetUniformLocation: *const fn (GLuint, [*:0]const GLchar) callconv(cc) GLint = undefined;
pub var glUniformMatrix4fv: *const fn (
    GLint,
    GLsizei,
    GLboolean,
    [*]const GLfloat,
) callconv(cc) void = undefined;
pub var glUniform1i: *const fn (GLint, GLint) callconv(cc) void = undefined;
pub var glUniform4f: *const fn (GLint, GLfloat, GLfloat, GLfloat, GLfloat) callconv(cc) void = undefined;
pub var glGenVertexArrays: *const fn (GLsizei, [*]GLuint) callconv(cc) void = undefined;
pub var glBindVertexArray: *const fn (GLuint) callconv(cc) void = undefined;
pub var glDeleteVertexArrays: *const fn (GLsizei, [*]const GLuint) callconv(cc) void = undefined;
pub var glGenBuffers: *const fn (GLsizei, [*]GLuint) callconv(cc) void = undefined;
pub var glBindBuffer: *const fn (GLenum, GLuint) callconv(cc) void = undefined;
pub var glBufferData: *const fn (GLenum, GLsizeiptr, ?*const anyopaque, GLenum) callconv(cc) void = undefined;
pub var glDeleteBuffers: *const fn (GLsizei, [*]const GLuint) callconv(cc) void = undefined;
pub var glEnableVertexAttribArray: *const fn (GLuint) callconv(cc) void = undefined;
pub var glVertexAttribPointer: *const fn (
    GLuint,
    GLint,
    GLenum,
    GLboolean,
    GLsizei,
    ?*const anyopaque,
) callconv(cc) void = undefined;
pub var glGenFramebuffers: *const fn (GLsizei, [*]GLuint) callconv(cc) void = undefined;
pub var glDeleteFramebuffers: *const fn (GLsizei, [*]const GLuint) callconv(cc) void = undefined;
pub var glBindFramebuffer: *const fn (GLenum, GLuint) callconv(cc) void = undefined;
pub var glGenRenderbuffers: *const fn (GLsizei, [*]GLuint) callconv(cc) void = undefined;
pub var glDeleteRenderbuffers: *const fn (GLsizei, [*]const GLuint) callconv(cc) void = undefined;
pub var glBindRenderbuffer: *const fn (GLenum, GLuint) callconv(cc) void = undefined;
pub var glRenderbufferStorage: *const fn (GLenum, GLenum, GLsizei, GLsizei) callconv(cc) void = undefined;
pub var glFramebufferRenderbuffer: *const fn (GLenum, GLenum, GLenum, GLuint) callconv(cc) void = undefined;
pub var glCheckFramebufferStatus: *const fn (GLenum) callconv(cc) GLenum = undefined;

// ---- the lookup ------------------------------------------------------------------------------------
extern fn dlsym(handle: ?*anyopaque, name: [*:0]const u8) callconv(.c) ?*anyopaque;
extern fn glXGetProcAddressARB(name: [*:0]const u8) callconv(.c) ?*const anyopaque;
extern fn wglGetProcAddress(name: [*:0]const u8) callconv(.winapi) ?*const anyopaque;
extern "kernel32" fn GetModuleHandleA(name: [*:0]const u8) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GetProcAddress(
    module: *anyopaque,
    name: [*:0]const u8,
) callconv(.winapi) ?*const anyopaque;

/// `wglGetProcAddress` reports a missing function as 0, 1, 2, 3 or -1.
fn valid(p: ?*const anyopaque) ?*const anyopaque {
    const addr = @intFromPtr(p orelse return null);
    return if (addr == 0 or addr <= 3 or addr == std.math.maxInt(usize)) null else p;
}

fn lookup(name: [*:0]const u8) ?*const anyopaque {
    if (builtin.os.tag == .windows) {
        // the extension functions come from wglGetProcAddress; the 1.1 ones only from opengl32.dll itself
        if (valid(wglGetProcAddress(name))) |p| return p;
        const dll = GetModuleHandleA("opengl32.dll") orelse return null;
        return GetProcAddress(dll, name);
    }
    // `dlsym` first: Mesa exports the core entry points from libGL as real symbols, which is what an EGL
    // (Wayland) context needs; `glXGetProcAddress` covers X11 and drivers that only resolve through GLX.
    const rtld_default: ?*anyopaque = null; // glibc: RTLD_DEFAULT == (void*)0
    if (valid(dlsym(rtld_default, name))) |p| return p;
    return valid(glXGetProcAddressARB(name));
}

/// Resolves every `gl*` function pointer above. Call once, with a context current.
pub fn load() !void {
    inline for (comptime std.meta.declarations(@This())) |name| {
        if (comptime std.mem.startsWith(u8, name, "gl") and
            @typeInfo(@TypeOf(@field(@This(), name))) == .pointer)
        {
            const p = lookup(name) orelse {
                std.log.err("missing GL entry point: {s}", .{name});
                return error.GlLoadFailed;
            };
            @field(@This(), name) = @ptrCast(p);
        }
    }
}
