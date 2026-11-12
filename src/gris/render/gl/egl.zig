//! EGL, opened at run time (`dlopen`) instead of linked: an X11-only machine, or a CI image without
//! the EGL development files, still builds and runs. Linux only. Two users: the headless surface makes
//! its own context with it (`offscreen.zig`), and a Wayland window's context is checked and swapped
//! through it (`surface.zig`; the window layer created that context from the same `libEGL.so.1`, so
//! "current" means the same to both).
//! The constants mirror the EGL headers and keep their names; only the loader and the calls above are
//! documented individually.
const std = @import("std");
const builtin = @import("builtin");

extern "c" fn dlopen(path: [*:0]const u8, flags: c_int) ?*anyopaque;
extern "c" fn dlsym(handle: ?*anyopaque, name: [*:0]const u8) ?*anyopaque;

pub const OPENGL_API = 0x30A2;
pub const SURFACE_TYPE = 0x3033;
pub const PBUFFER_BIT = 0x0001;
pub const RENDERABLE_TYPE = 0x3040;
pub const OPENGL_BIT = 0x0008;
pub const RED_SIZE = 0x3024;
pub const GREEN_SIZE = 0x3023;
pub const BLUE_SIZE = 0x3022;
pub const ALPHA_SIZE = 0x3021;
pub const NONE = 0x3038;
pub const WIDTH = 0x3057;
pub const HEIGHT = 0x3056;
pub const CONTEXT_MAJOR_VERSION = 0x3098;
pub const CONTEXT_MINOR_VERSION = 0x30FB;
pub const CONTEXT_OPENGL_PROFILE_MASK = 0x30FD;
pub const CONTEXT_OPENGL_CORE_PROFILE_BIT = 0x0001;
pub const PLATFORM_SURFACELESS_MESA = 0x31DD;
const DRAW = 0x3059;

pub const Egl = struct {
    getDisplay: *const fn (?*anyopaque) callconv(.c) ?*anyopaque,
    /// `eglGetPlatformDisplayEXT`, when the driver has it.
    getPlatformDisplay: ?*const fn (c_uint, ?*anyopaque, ?[*]const isize) callconv(.c) ?*anyopaque,
    initialize: *const fn (?*anyopaque, ?*c_int, ?*c_int) callconv(.c) c_uint,
    terminate: *const fn (?*anyopaque) callconv(.c) c_uint,
    bindApi: *const fn (c_uint) callconv(.c) c_uint,
    chooseConfig: *const fn (?*anyopaque, [*]const c_int, *?*anyopaque, c_int, *c_int) callconv(.c) c_uint,
    createContext: *const fn (?*anyopaque, ?*anyopaque, ?*anyopaque, [*]const c_int) callconv(.c) ?*anyopaque,
    createPbuffer: *const fn (?*anyopaque, ?*anyopaque, [*]const c_int) callconv(.c) ?*anyopaque,
    makeCurrent: *const fn (?*anyopaque, ?*anyopaque, ?*anyopaque, ?*anyopaque) callconv(.c) c_uint,
    destroyContext: *const fn (?*anyopaque, ?*anyopaque) callconv(.c) c_uint,
    destroySurface: *const fn (?*anyopaque, ?*anyopaque) callconv(.c) c_uint,
    getCurrentContext: *const fn () callconv(.c) ?*anyopaque,
    getCurrentDisplay: *const fn () callconv(.c) ?*anyopaque,
    getCurrentSurface: *const fn (readdraw: c_int) callconv(.c) ?*anyopaque,
    swapBuffers: *const fn (?*anyopaque, ?*anyopaque) callconv(.c) c_uint,
};

var table: ?Egl = null;
var tried = false;

/// The EGL functions, resolved on first use; null where there is no libEGL. GL work is confined to one thread
/// by contract, so there is no locking.
pub fn get() ?Egl {
    if (table) |t| return t;
    if (tried or builtin.os.tag != .linux) return null;
    tried = true;
    const lib = dlopen("libEGL.so.1", 1) orelse return null; // RTLD_LAZY
    const get_proc: *const fn ([*:0]const u8) callconv(.c) ?*anyopaque =
        @ptrCast(dlsym(lib, "eglGetProcAddress") orelse return null);
    table = .{
        .getDisplay = @ptrCast(dlsym(lib, "eglGetDisplay") orelse return null),
        .getPlatformDisplay = if (get_proc("eglGetPlatformDisplayEXT")) |p| @ptrCast(p) else null,
        .initialize = @ptrCast(dlsym(lib, "eglInitialize") orelse return null),
        .terminate = @ptrCast(dlsym(lib, "eglTerminate") orelse return null),
        .bindApi = @ptrCast(dlsym(lib, "eglBindAPI") orelse return null),
        .chooseConfig = @ptrCast(dlsym(lib, "eglChooseConfig") orelse return null),
        .createContext = @ptrCast(dlsym(lib, "eglCreateContext") orelse return null),
        .createPbuffer = @ptrCast(dlsym(lib, "eglCreatePbufferSurface") orelse return null),
        .makeCurrent = @ptrCast(dlsym(lib, "eglMakeCurrent") orelse return null),
        .destroyContext = @ptrCast(dlsym(lib, "eglDestroyContext") orelse return null),
        .destroySurface = @ptrCast(dlsym(lib, "eglDestroySurface") orelse return null),
        .getCurrentContext = @ptrCast(dlsym(lib, "eglGetCurrentContext") orelse return null),
        .getCurrentDisplay = @ptrCast(dlsym(lib, "eglGetCurrentDisplay") orelse return null),
        .getCurrentSurface = @ptrCast(dlsym(lib, "eglGetCurrentSurface") orelse return null),
        .swapBuffers = @ptrCast(dlsym(lib, "eglSwapBuffers") orelse return null),
    };
    return table;
}

pub fn hasCurrentContext() bool {
    const e = get() orelse return false;
    return e.getCurrentContext() != null;
}

/// Presents the current context's draw surface. Like the other platform edges this names the *current*
/// display and surface, not anything derived from the window.
pub fn swap() void {
    const e = get() orelse return;
    _ = e.swapBuffers(e.getCurrentDisplay(), e.getCurrentSurface(DRAW));
}
