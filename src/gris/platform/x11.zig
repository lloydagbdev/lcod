//! The Linux edge: an X11 window carrying an OpenGL 3.3 core context (GLX),
//! plus the message pump, input and clipboard, through the same `Window`
//! surface `win32.zig` exposes, so `app`, the demo and fcod do not change.
//!
//! Xlib's `XEvent` is a large layout-sensitive union, so the X11 and GLX
//! headers are translated with `@cImport` here rather than hand-declared (the
//! Win32 edge could hand-declare because user32's message struct is flat).
//! Wayland will be a sibling of this file behind the same seam.
const std = @import("std");
const watchfds = @import("watchfds.zig");
const builtin = @import("builtin");
const types = @import("event.zig");
const time = @import("time.zig");
const clipboard = @import("clipboard.zig");
const wake = @import("wake.zig");

const c = @import("x11_c");

// Input method via a C shim: XCreateIC is variadic and unusable from Zig.
extern fn gl_im_create(dpy: ?*anyopaque, win: c_ulong) ?*anyopaque;
extern fn gl_im_destroy(g: ?*anyopaque) void;
extern fn gl_im_focus(g: ?*anyopaque, on: c_int) void;
extern fn gl_im_filter(g: ?*anyopaque, ev: *c.XEvent) c_int;
extern fn gl_im_lookup(g: ?*anyopaque, ev: *c.XKeyEvent, out: [*]u8, outlen: c_int) c_int;

comptime {
    if (builtin.os.tag != .linux) @compileError("the X11 backend needs a Linux target");
}

/// One input event from the window system.
pub const Event = types.Event;
/// What a platform window is created with.
pub const Config = types.Config;
/// A keyboard key, named by US-QWERTY position.
pub const Key = types.Key;
/// A key event with modifiers and typed character.
pub const KeyEvent = types.KeyEvent;
/// Modifier keys held during an event.
pub const Mods = types.Mods;
/// A mouse button.
pub const MouseButton = types.MouseButton;
/// Press, repeat or release.
pub const Action = types.Action;
/// A width and height in pixels.
pub const Size = types.Size;

const Display = c.Display;
const XWindow = c.Window;
const Atom = c.Atom;
const GLXContext = c.GLXContext;
const GLXFBConfig = c.GLXFBConfig;

extern fn getpid() c_int;

// Xlib atoms/modes that are C macros, not exported symbols.
const XA_ATOM: Atom = 4;
const XA_CARDINAL: Atom = 6;
const XA_STRING: Atom = 31;
const XA_PRIMARY: Atom = 1;
const PropModeReplace: c_int = 0;

// GLX context-creation constants (from glxext.h, not glx.h).
const GLX_CONTEXT_MAJOR_VERSION_ARB = 0x2091;
const GLX_CONTEXT_MINOR_VERSION_ARB = 0x2092;
const GLX_CONTEXT_PROFILE_MASK_ARB = 0x9126;
const GLX_CONTEXT_CORE_PROFILE_BIT_ARB = 0x00000001;

const CreateContextAttribs = *const fn (
    ?*Display,
    GLXFBConfig,
    GLXContext,
    c.Bool,
    [*]const c_int,
) callconv(.c) GLXContext;
const SwapIntervalExt = *const fn (?*Display, c.GLXDrawable, c_int) callconv(.c) void;
const SwapIntervalMesa = *const fn (c_int) callconv(.c) c_int;
const SwapIntervalSgi = *const fn (c_int) callconv(.c) c_int;

var create_attribs: ?CreateContextAttribs = null;
var swap_interval_ext: ?SwapIntervalExt = null;
var swap_interval_mesa: ?SwapIntervalMesa = null;
var swap_interval_sgi: ?SwapIntervalSgi = null;

fn glxProc(name: [*:0]const u8) ?*const anyopaque {
    return c.glXGetProcAddressARB(name);
}

/// Text copied into my clipboard to answer a paste, and the buffer a paste
/// returns (valid until the next clipboard call), as on Windows.
var g_clip_out: []const u8 = "";
/// The same for PRIMARY (the selection: text selected, pasted with the middle button).
var g_prim_out: []const u8 = "";
var g_clip_in: std.ArrayList(u8) = .empty;

// ---- One connection, one GL context, many windows ----
// Every window of the process shares one `Display` and one GLX context. A window is a drawable: `makeCurrent`
// binds the context to it, and the events the connection delivers are routed to the window they name.

const max_windows = 8;

const Slot = struct { id: XWindow = 0, win: ?*Window = null };

const Conn = struct {
    dpy: *Display,
    screen: c_int,
    fbc: GLXFBConfig,
    ctx: GLXContext = null,
    /// The window the context is bound to (0: none).
    current: XWindow = 0,
    slots: [max_windows]Slot = @splat(.{}),

    fn add(self: *Conn, id: XWindow) bool {
        for (&self.slots) |*s| if (s.id == 0) {
            s.* = .{ .id = id };
            return true;
        };
        return false;
    }

    fn remove(self: *Conn, id: XWindow) void {
        for (&self.slots) |*s| if (s.id == id) {
            s.* = .{};
        };
    }

    fn find(self: *Conn, id: XWindow) ?*Window {
        for (self.slots) |s| if (s.id == id) return s.win;
        return null;
    }

    fn count(self: *const Conn) usize {
        var n: usize = 0;
        for (self.slots) |s| n += @intFromBool(s.id != 0);
        return n;
    }
};

var g_conn: ?Conn = null;

fn openConn() !Conn {
    const dpy = c.XOpenDisplay(null) orelse return error.WindowCreationFailed;
    errdefer _ = c.XCloseDisplay(dpy);
    const screen = c.XDefaultScreen(dpy);
    const fb_attribs = [_]c_int{
        c.GLX_X_RENDERABLE,  c.True,
        c.GLX_DRAWABLE_TYPE, c.GLX_WINDOW_BIT,
        c.GLX_RENDER_TYPE,   c.GLX_RGBA_BIT,
        c.GLX_RED_SIZE,      8,
        c.GLX_GREEN_SIZE,    8,
        c.GLX_BLUE_SIZE,     8,
        c.GLX_ALPHA_SIZE,    8,
        c.GLX_DEPTH_SIZE,    24,
        c.GLX_DOUBLEBUFFER,  c.True,
        0,
    };
    var n: c_int = 0;
    const fbcs = c.glXChooseFBConfig(dpy, screen, &fb_attribs, &n);
    if (fbcs == null or n == 0) return error.WindowCreationFailed;
    defer _ = c.XFree(@ptrCast(fbcs));
    return .{ .dpy = dpy, .screen = screen, .fbc = fbcs[0] };
}

/// The last window is gone: the context and the connection go with it.
fn closeConn() void {
    const conn = &(g_conn orelse return);
    _ = c.glXMakeCurrent(conn.dpy, 0, null);
    if (conn.ctx) |ctx| c.glXDestroyContext(conn.dpy, ctx);
    _ = c.XCloseDisplay(conn.dpy);
    g_conn = null;
}

/// The window system's own window, which the process owns (a selection owner may be any of ours).
fn isOurs(id: XWindow) bool {
    const conn = &(g_conn orelse return false);
    for (conn.slots) |s| if (s.id == id) return true;
    return false;
}

/// What a window listens for. (`PropertyChangeMask` is added only while a paste is read; see `fetch`.)
const event_mask: c_long = c.ExposureMask | c.KeyPressMask | c.KeyReleaseMask |
    c.ButtonPressMask | c.ButtonReleaseMask | c.PointerMotionMask | c.LeaveWindowMask |
    c.StructureNotifyMask | c.FocusChangeMask;

/// The platform window behind the common `Window` surface.
pub const Window = struct {
    dpy: *Display,
    win: XWindow,
    cmap: c.Colormap = 0,
    screen: c_int = 0,
    width: c_int = 0,
    height: c_int = 0,
    dpi_scale: f32 = 1.0,
    events: [256]Event = undefined,
    event_len: usize = 0,
    /// What the connection routed here since this window's last `pump`; `pump` moves it to `events`.
    inbox: [256]Event = undefined,
    inbox_len: usize = 0,
    should_close: bool = false,
    wm_delete: Atom = 0,
    utf8_string: Atom = 0,
    clipboard: Atom = 0,
    targets: Atom = 0,
    utf8_mime: Atom = 0,
    text_plain: Atom = 0,
    text_atom: Atom = 0,
    incr: Atom = 0,
    /// Set when the window system says the contents are stale (an Expose).
    refresh: bool = false,
    im: ?*anyopaque = null,
    /// Backing store for the committed text `committedText` returns; the slice
    /// is valid until the next call (used immediately for one event).
    text_buf: [256]u8 = undefined,
    pending_high_surrogate: u16 = 0,
    frame_cb: ?*const fn (?*anyopaque) void = null,
    frame_ctx: ?*anyopaque = null,
    last_size_ms: u64 = 0,
    last_present_ms: u64 = 0,
    /// Cursors made on first use, by `types.Cursor` ordinal (0 = not made).
    cursors: [10]c_ulong = @splat(0),

    pub fn render(self: *Window) void {
        if (self.frame_cb) |cb| cb(self.frame_ctx);
    }

    pub fn create(cfg: Config) !Window {
        const first = g_conn == null;
        if (first) g_conn = try openConn();
        errdefer if (first) closeConn();
        const conn = &g_conn.?;
        const dpy = conn.dpy;
        const screen = conn.screen;
        const fbc = conn.fbc;
        const root = c.XRootWindow(dpy, screen);

        const vi = c.glXGetVisualFromFBConfig(dpy, fbc) orelse return error.WindowCreationFailed;
        defer _ = c.XFree(@ptrCast(vi));

        const cmap = c.XCreateColormap(dpy, root, vi.*.visual, c.AllocNone);
        errdefer _ = c.XFreeColormap(dpy, cmap);

        var attrs: c.XSetWindowAttributes = std.mem.zeroes(c.XSetWindowAttributes);
        attrs.colormap = cmap;
        attrs.background_pixel = 0;
        attrs.event_mask = event_mask;
        const mask = c.CWColormap | c.CWBackPixel | c.CWEventMask;

        const xwin = c.XCreateWindow(
            dpy,
            root,
            0,
            0,
            @intCast(cfg.width),
            @intCast(cfg.height),
            0,
            vi.*.depth,
            c.InputOutput,
            vi.*.visual,
            mask,
            &attrs,
        );
        if (xwin == 0) return error.WindowCreationFailed;
        errdefer _ = c.XDestroyWindow(dpy, xwin);
        if (!conn.add(xwin)) return error.WindowCreationFailed; // too many windows
        errdefer conn.remove(xwin);

        var self = Window{ .dpy = dpy, .win = xwin, .cmap = cmap, .screen = screen };
        self.wm_delete = c.XInternAtom(dpy, "WM_DELETE_WINDOW", c.False);
        self.utf8_string = c.XInternAtom(dpy, "UTF8_STRING", c.False);
        self.clipboard = c.XInternAtom(dpy, "CLIPBOARD", c.False);
        self.targets = c.XInternAtom(dpy, "TARGETS", c.False);
        self.utf8_mime = c.XInternAtom(dpy, "text/plain;charset=utf-8", c.False);
        self.text_plain = c.XInternAtom(dpy, "text/plain", c.False);
        self.text_atom = c.XInternAtom(dpy, "TEXT", c.False);
        self.incr = c.XInternAtom(dpy, "INCR", c.False);
        _ = c.XSetWMProtocols(dpy, xwin, &self.wm_delete, 1);

        // _NET_WM_PID so tools (scripts/x11-drive.py --pid) can find this window.
        const net_wm_pid = c.XInternAtom(dpy, "_NET_WM_PID", c.False);
        var pid: c_ulong = @intCast(getpid());
        _ = c.XChangeProperty(dpy, xwin, net_wm_pid, XA_CARDINAL, 32, PropModeReplace, @ptrCast(&pid), 1);

        // Input method (IME): best-effort, in C (XCreateIC is variadic). With no
        // input-method server this is null and Latin typing uses XLookupString.
        self.im = gl_im_create(@ptrCast(dpy), @intCast(xwin));
        errdefer gl_im_destroy(self.im);

        self.setTitle(cfg.title);
        self.setClass(cfg.app_id);
        if (!cfg.decorated) self.setDecorations(false);
        _ = c.XMapWindow(dpy, xwin);

        if (cfg.gl) {
            create_attribs = @ptrCast(glxProc("glXCreateContextAttribsARB"));
            swap_interval_ext = @ptrCast(glxProc("glXSwapIntervalEXT"));
            swap_interval_mesa = @ptrCast(glxProc("glXSwapIntervalMESA"));
            swap_interval_sgi = @ptrCast(glxProc("glXSwapIntervalSGI"));
            // One context for the whole connection: made with the first window that wants GL,
            // bound to each later one by `makeCurrent`.
            if (conn.ctx == null) conn.ctx = makeContext(conn) orelse return error.WindowCreationFailed;
            self.makeCurrent();
            if (conn.current != xwin) return error.WindowCreationFailed;
        }

        _ = c.XFlush(dpy);
        self.updateClientSize();
        self.dpi_scale = readDpiScale(dpy);
        return self;
    }

    /// The window was copied to its final place: the connection routes events to this address from now on.
    pub fn claim(self: *Window) void {
        const conn = &(g_conn orelse return);
        for (&conn.slots) |*s| if (s.id == self.win) {
            s.win = self;
        };
    }

    /// Binds the connection's GL context to this window: what GL draws into, and what the next swap presents.
    pub fn makeCurrent(self: *Window) void {
        const conn = &(g_conn orelse return);
        const ctx = conn.ctx orelse return;
        if (conn.current == self.win) return;
        if (c.glXMakeCurrent(self.dpy, self.win, ctx) != 0) conn.current = self.win;
    }

    fn makeContext(conn: *Conn) ?GLXContext {
        if (create_attribs) |create_fn| {
            const attribs = [_]c_int{
                GLX_CONTEXT_MAJOR_VERSION_ARB, 3,
                GLX_CONTEXT_MINOR_VERSION_ARB, 3,
                GLX_CONTEXT_PROFILE_MASK_ARB,  GLX_CONTEXT_CORE_PROFILE_BIT_ARB,
                0,
            };
            if (create_fn(conn.dpy, conn.fbc, null, c.True, &attribs)) |ctx| return ctx;
        }
        // Fallback: whatever the server gives (usually a modern compat profile).
        return c.glXCreateNewContext(conn.dpy, conn.fbc, c.GLX_RGBA_TYPE, null, c.True);
    }

    pub fn destroy(self: *Window) void {
        gl_im_destroy(self.im);
        const conn = &(g_conn orelse return);
        if (conn.current == self.win) {
            _ = c.glXMakeCurrent(self.dpy, 0, null);
            conn.current = 0;
        }
        _ = c.XDestroyWindow(self.dpy, self.win);
        _ = c.XFreeColormap(self.dpy, self.cmap);
        conn.remove(self.win);
        if (conn.count() == 0) closeConn();
    }

    /// No-op on X11 (opacity is a Wayland/compositor feature for now).
    pub fn setOpacity(self: *Window, opacity: f32) void {
        _ = self;
        _ = opacity;
    }

    /// Asks the window manager to draw (or drop) its frame, through the Motif
    /// hint every X11 manager honours.
    /// The window manager draws the frame when asked (Motif hints).
    pub fn serverDecorations(_: *const Window) bool {
        return true;
    }

    pub fn setDecorations(self: *Window, on: bool) void {
        const atom = c.XInternAtom(self.dpy, "_MOTIF_WM_HINTS", c.False);
        // flags = MWM_HINTS_DECORATIONS (1 << 1); decorations = 0 (none) or 1 (all)
        const hints = [5]c_ulong{ 2, 0, if (on) 1 else 0, 0, 0 };
        _ = c.XChangeProperty(self.dpy, self.win, atom, atom, 32, PropModeReplace, @ptrCast(&hints), 5);
        _ = c.XFlush(self.dpy);
    }

    // ---- the window manager's part of a frameless window ---------------------
    fn sendRoot(self: *Window, msg_type: [*:0]const u8, data: [5]c_long) void {
        var ev: c.XEvent = std.mem.zeroes(c.XEvent);
        ev.xclient.type = c.ClientMessage;
        ev.xclient.window = self.win;
        ev.xclient.message_type = c.XInternAtom(self.dpy, msg_type, c.False);
        ev.xclient.format = 32;
        for (data, 0..) |d, i| ev.xclient.data.l[i] = d;
        _ = c.XSendEvent(
            self.dpy,
            c.XRootWindow(self.dpy, self.screen),
            c.False,
            c.SubstructureRedirectMask | c.SubstructureNotifyMask,
            &ev,
        );
        _ = c.XFlush(self.dpy);
    }

    /// Hands the pointer to the window manager for an interactive move or
    /// resize (`_NET_WM_MOVERESIZE`), so it snaps and tiles like a framed
    /// window. The button release then goes to the manager, not to us.
    fn moveResize(self: *Window, direction: c_long) bool {
        var root: XWindow = 0;
        var child: XWindow = 0;
        var rx: c_int = 0;
        var ry: c_int = 0;
        var wx: c_int = 0;
        var wy: c_int = 0;
        var mask: c_uint = 0;
        if (c.XQueryPointer(self.dpy, self.win, &root, &child, &rx, &ry, &wx, &wy, &mask) == 0) return false;
        _ = c.XUngrabPointer(self.dpy, c.CurrentTime);
        self.sendRoot("_NET_WM_MOVERESIZE", .{ rx, ry, direction, 1, 1 });
        return true;
    }

    pub fn beginMove(self: *Window) bool {
        return self.moveResize(8);
    }

    pub fn beginResize(self: *Window, edge: types.Edge) bool {
        return self.moveResize(switch (edge) {
            .nw => 0,
            .n => 1,
            .ne => 2,
            .e => 3,
            .se => 4,
            .s => 5,
            .sw => 6,
            .w => 7,
        });
    }

    pub fn minimize(self: *Window) void {
        _ = c.XIconifyWindow(self.dpy, self.win, self.screen);
        _ = c.XFlush(self.dpy);
    }

    pub fn setMaximized(self: *Window, on: bool) void {
        const vert = c.XInternAtom(self.dpy, "_NET_WM_STATE_MAXIMIZED_VERT", c.False);
        const horz = c.XInternAtom(self.dpy, "_NET_WM_STATE_MAXIMIZED_HORZ", c.False);
        self.sendRoot("_NET_WM_STATE", .{ if (on) 1 else 0, @intCast(vert), @intCast(horz), 1, 0 });
    }

    pub fn isMaximized(self: *Window) bool {
        const state = c.XInternAtom(self.dpy, "_NET_WM_STATE", c.False);
        const horz = c.XInternAtom(self.dpy, "_NET_WM_STATE_MAXIMIZED_HORZ", c.False);
        var actual: Atom = 0;
        var fmt: c_int = 0;
        var n: c_ulong = 0;
        var after: c_ulong = 0;
        var data: ?[*]u8 = null;
        if (c.XGetWindowProperty(
            self.dpy,
            self.win,
            state,
            0,
            32,
            c.False,
            XA_ATOM,
            &actual,
            &fmt,
            &n,
            &after,
            @ptrCast(&data),
        ) != 0) return false;
        defer if (data) |d| {
            _ = c.XFree(d);
        };
        const atoms: [*]const c_ulong = @ptrCast(@alignCast(data orelse return false));
        for (atoms[0..n]) |a| if (a == horz) return true;
        return false;
    }

    /// The window's top-left on the screen.
    pub fn position(self: *Window) types.Pos {
        var x: c_int = 0;
        var y: c_int = 0;
        var child: XWindow = 0;
        _ = c.XTranslateCoordinates(
            self.dpy,
            self.win,
            c.XRootWindow(self.dpy, self.screen),
            0,
            0,
            &x,
            &y,
            &child,
        );
        return .{ .x = x, .y = y };
    }

    /// The pointer on the screen, whatever window it is over (the window that holds a button
    /// grab keeps getting its motion, but only in its own coordinates; this is what says which
    /// other window it is over).
    pub fn pointerOnScreen(self: *Window) ?types.Pos {
        var root: XWindow = 0;
        var child: XWindow = 0;
        var rx: c_int = 0;
        var ry: c_int = 0;
        var wx: c_int = 0;
        var wy: c_int = 0;
        var mask: c_uint = 0;
        if (c.XQueryPointer(self.dpy, self.win, &root, &child, &rx, &ry, &wx, &wy, &mask) == 0) return null;
        return .{ .x = rx, .y = ry };
    }

    pub fn setPosition(self: *Window, x: c_int, y: c_int) void {
        _ = c.XMoveWindow(self.dpy, self.win, x, y);
        _ = c.XFlush(self.dpy);
    }

    pub fn setSize(self: *Window, w: c_int, h: c_int) void {
        _ = c.XResizeWindow(self.dpy, self.win, @intCast(@max(1, w)), @intCast(@max(1, h)));
        _ = c.XFlush(self.dpy);
    }

    pub fn setCursor(self: *Window, shape: types.Cursor) void {
        const font: c_uint = switch (shape) {
            .default => c.XC_left_ptr,
            .pointer => c.XC_hand2,
            .text => c.XC_xterm,
            .crosshair => c.XC_crosshair,
            .resize_h => c.XC_sb_h_double_arrow,
            .resize_v => c.XC_sb_v_double_arrow,
            .move => c.XC_fleur,
            .not_allowed => c.XC_pirate,
            .resize_nwse => c.XC_top_left_corner,
            .resize_nesw => c.XC_top_right_corner,
        };
        if (self.cursors[@backingInt(shape)] == 0)
            self.cursors[@backingInt(shape)] = c.XCreateFontCursor(self.dpy, font);
        _ = c.XDefineCursor(self.dpy, self.win, self.cursors[@backingInt(shape)]);
        _ = c.XFlush(self.dpy);
    }

    pub fn setVsync(self: *Window, interval: c_int) void {
        self.makeCurrent(); // the MESA and SGI variants act on the current drawable
        if (swap_interval_ext) |f| {
            f(self.dpy, self.win, interval);
        } else if (swap_interval_mesa) |f| {
            _ = f(interval);
        } else if (swap_interval_sgi) |f| {
            _ = f(interval);
        }
    }

    pub fn setTitle(self: *Window, title: [:0]const u8) void {
        _ = c.XStoreName(self.dpy, self.win, title.ptr); // WM_NAME (Latin-1)
        // And _NET_WM_NAME as UTF8_STRING, so titles that are not Latin-1 (the
        // em dash in "file.zig — fcod") are not mangled by the WM.
        const net_wm_name = c.XInternAtom(self.dpy, "_NET_WM_NAME", c.False);
        _ = c.XChangeProperty(
            self.dpy,
            self.win,
            net_wm_name,
            self.utf8_string,
            8,
            PropModeReplace,
            title.ptr,
            @intCast(title.len),
        );
    }

    /// WM_CLASS ("instance\0Class\0"), what a window manager matches launchers
    /// and rules against.
    pub fn setClass(self: *Window, app_id: [:0]const u8) void {
        var buf: [200]u8 = undefined;
        const id = app_id[0..@min(app_id.len, 90)];
        const bytes = std.fmt.bufPrint(&buf, "{s}\x00{s}\x00", .{ id, id }) catch return;
        // XA_WM_CLASS, XA_STRING
        _ = c.XChangeProperty(
            self.dpy,
            self.win,
            67,
            31,
            8,
            PropModeReplace,
            bytes.ptr,
            @intCast(bytes.len),
        );
    }

    pub fn updateClientSize(self: *Window) void {
        var attr: c.XWindowAttributes = std.mem.zeroes(c.XWindowAttributes);
        if (c.XGetWindowAttributes(self.dpy, self.win, &attr) != 0) {
            self.width = attr.width;
            self.height = attr.height;
        }
    }

    fn push(self: *Window, e: Event) void {
        if (self.inbox_len < self.inbox.len) {
            self.inbox[self.inbox_len] = e;
            self.inbox_len += 1;
        }
    }

    /// Reads what the server sent, for every window of the connection (each event goes to the
    /// window it names), and takes this window's share as `events`. Returns false once the
    /// window is closing.
    pub fn pump(self: *Window) bool {
        self.event_len = 0;
        // A dead X server: Xlib would call exit() the moment it touched the
        // connection, killing the app with no chance to save. The descriptor is
        // watched first, so the window closes and the app shuts down on its own.
        if (connectionLost(self.dpy)) {
            std.log.err("x11: the connection to the X server was lost; closing", .{});
            self.should_close = true;
            return false;
        }
        dispatch(self.dpy);
        @memcpy(self.events[0..self.inbox_len], self.inbox[0..self.inbox_len]);
        self.event_len = self.inbox_len;
        self.inbox_len = 0;
        return !self.should_close;
    }

    fn handle(self: *Window, ev: *c.XEvent) void {
        switch (ev.type) {
            c.ConfigureNotify => {
                const e: *const c.XConfigureEvent = @ptrCast(&ev.xconfigure);
                if (e.width != self.width or e.height != self.height) {
                    self.width = e.width;
                    self.height = e.height;
                    self.last_size_ms = nowMs();
                    self.push(.{ .resize = .{ .w = e.width, .h = e.height } });
                    self.render();
                }
            },
            c.Expose => {
                self.refresh = true;
                self.render();
            },
            c.ClientMessage => {
                const m: *const c.XClientMessageEvent = @ptrCast(&ev.xclient);
                if (@as(Atom, @intCast(m.data.l[0])) == self.wm_delete) self.should_close = true;
            },
            c.FocusIn => {
                gl_im_focus(self.im, 1);
                self.push(.{ .focus = true });
            },
            c.FocusOut => {
                gl_im_focus(self.im, 0);
                self.push(.{ .focus = false });
            },
            c.KeyPress, c.KeyRelease => {
                const k: *const c.XKeyEvent = @ptrCast(&ev.xkey);
                const down = ev.type == c.KeyPress;
                self.onKey(k, down);
            },
            c.ButtonPress, c.ButtonRelease => {
                const b: *const c.XButtonEvent = @ptrCast(&ev.xbutton);
                self.onButton(b, ev.type == c.ButtonPress);
            },
            c.MotionNotify => {
                const m: *const c.XMotionEvent = @ptrCast(&ev.xmotion);
                self.push(.{ .mouse_move = .{ .x = @floatFromInt(m.x), .y = @floatFromInt(m.y) } });
            },
            c.LeaveNotify => {
                const m: *const c.XCrossingEvent = @ptrCast(&ev.xcrossing);
                // a grab starting is not the pointer leaving
                if (m.mode != c.NotifyGrab) self.push(.mouse_leave);
            },
            c.SelectionRequest => self.onSelectionRequest(@ptrCast(&ev.xselectionrequest)),
            c.SelectionNotify => self.onSelectionNotify(@ptrCast(&ev.xselection)),
            else => {},
        }
    }

    fn onKey(self: *Window, k: *const c.XKeyEvent, down: bool) void {
        const mods = modsFrom(k.state);
        const key = keysymToKey(c.XLookupKeysym(@constCast(k), 0));
        self.push(.{ .key = .{
            .key = key,
            .mods = mods,
            .action = if (down) .press else .release,
            .char = keysymChar(c.XLookupKeysym(@constCast(k), 0)),
        } });
        // Committed text only for plain typing: XLookupString turns Ctrl+letter
        // into a control byte (\x01 for Ctrl+A) and Alt/Super into other things,
        // none of which should reach the buffer. (AltGr is Mod5, not Mod1, so
        // level-3 characters still type.)
        if (down and !mods.ctrl and !mods.super and !mods.alt) {
            if (self.committedText(k)) |text| {
                // C0 bytes (Enter/Tab/Backspace carve-outs) are their own key
                // events; do not also insert them as text.
                if (text.len > 0 and text[0] >= 0x20) self.pushText(text);
            }
        }
    }

    /// Committed text for a key event: through the input context
    /// (`Xutf8LookupString`, IME-aware) when there is one, else `XLookupString`
    /// (Latin-1). Null when the key types nothing.
    fn committedText(self: *Window, k: *const c.XKeyEvent) ?[]const u8 {
        // Through the input method first, but only if it produced valid UTF-8:
        // a broken or absent XIM (some XWayland setups) answers with junk, and
        // that must not shadow the direct path below.
        if (self.im) |im| {
            const n = gl_im_lookup(im, @constCast(k), &self.text_buf, self.text_buf.len);
            if (n > 0) {
                const text = self.text_buf[0..@intCast(n)];
                if (std.unicode.utf8ValidateSlice(text)) return text;
            }
        }
        var ks: c.KeySym = 0;
        const n = c.XLookupString(@constCast(k), &self.text_buf, self.text_buf.len, &ks, null);
        if (n <= 0) return null;
        return self.text_buf[0..@intCast(n)];
    }

    fn pushText(self: *Window, bytes: []const u8) void {
        var view = std.unicode.Utf8View.init(bytes) catch return;
        var it = view.iterator();
        while (it.nextCodepoint()) |cp| self.push(.{ .text = cp });
    }

    fn onButton(self: *Window, b: *const c.XButtonEvent, pressed: bool) void {
        const x: f32 = @floatFromInt(b.x);
        const y: f32 = @floatFromInt(b.y);
        switch (b.button) {
            1, 2, 3 => {
                const button: MouseButton = switch (b.button) {
                    1 => .left,
                    2 => .middle,
                    else => .right,
                };
                self.push(.{ .mouse_button = .{
                    .button = button,
                    .pressed = pressed,
                    .mods = modsFrom(b.state),
                    .x = x,
                    .y = y,
                } });
            },
            4, 5 => if (pressed) {
                const dy: f32 = if (b.button == 4) 1.0 else -1.0; // notches
                self.push(.{ .scroll = .{ .x = 0, .y = dy, .mods = modsFrom(b.state) } });
            },
            6, 7 => if (pressed) {
                const dx: f32 = if (b.button == 6) 1.0 else -1.0;
                self.push(.{ .scroll = .{ .x = dx, .y = 0, .mods = modsFrom(b.state) } });
            },
            else => {},
        }
    }

    // ---- clipboard: own CLIPBOARD, answer requests, and fetch on paste -------
    fn onSelectionRequest(self: *Window, req: *c.XSelectionRequestEvent) void {
        var resp: c.XSelectionEvent = std.mem.zeroes(c.XSelectionEvent);
        resp.type = c.SelectionNotify;
        resp.display = req.display;
        resp.requestor = req.requestor;
        resp.selection = req.selection;
        resp.target = req.target;
        resp.time = req.time;
        resp.property = 0; // None: refused
        // Old clients leave the property out: the target names it.
        const prop: Atom = if (req.property != 0) req.property else req.target;

        // What one property change can carry (the server's request limit); more
        // than that would need INCR on our side, which we do not do: refuse.
        // (XExtendedMaxRequestSize is 0 without the BIG-REQUESTS extension.)
        const limit: usize = @as(
            usize,
            @intCast(@max(
                c.XExtendedMaxRequestSize(self.dpy),
                c.XMaxRequestSize(self.dpy),
            )),
        ) * 4;
        const utf8_target = req.target == self.utf8_string or
            req.target == self.utf8_mime or
            req.target == self.text_plain or
            req.target == self.text_atom;

        const mine: []const u8 = if (req.selection == self.clipboard)
            g_clip_out
        else if (req.selection == XA_PRIMARY)
            g_prim_out
        else
            "";
        if (req.selection != self.clipboard and req.selection != XA_PRIMARY) {
            // not ours
        } else if (req.target == self.targets) {
            const offer = [_]Atom{
                self.targets,
                self.utf8_string,
                self.utf8_mime,
                self.text_plain,
                XA_STRING,
                self.text_atom,
            };
            _ = c.XChangeProperty(
                self.dpy,
                req.requestor,
                prop,
                XA_ATOM,
                32,
                PropModeReplace,
                @ptrCast(&offer),
                offer.len,
            );
            resp.property = prop;
        } else if (utf8_target and mine.len > 0 and mine.len < limit -| 1024) {
            _ = c.XChangeProperty(
                self.dpy,
                req.requestor,
                prop,
                req.target,
                8,
                PropModeReplace,
                mine.ptr,
                @intCast(mine.len),
            );
            resp.property = prop;
        } else if (req.target == XA_STRING and mine.len > 0) {
            var latin: std.ArrayList(u8) = .empty;
            defer latin.deinit(std.heap.page_allocator);
            clipboard.toLatin1(&latin, std.heap.page_allocator, mine) catch {};
            if (latin.items.len > 0 and latin.items.len < limit -| 1024) {
                _ = c.XChangeProperty(
                    self.dpy,
                    req.requestor,
                    prop,
                    XA_STRING,
                    8,
                    PropModeReplace,
                    latin.items.ptr,
                    @intCast(latin.items.len),
                );
                resp.property = prop;
            }
        }
        _ = c.XSendEvent(self.dpy, req.requestor, c.False, c.NoEventMask, @ptrCast(&resp));
        _ = c.XFlush(self.dpy);
    }

    fn onSelectionNotify(self: *Window, ev: *c.XSelectionEvent) void {
        _ = self;
        _ = ev;
        // Handled synchronously inside clipboardText's wait loop.
    }

    /// Reads and deletes the property `prop` of our window, appending its bytes
    /// to `out`. Returns the property's type (0 when it is missing).
    fn takeProperty(self: *Window, prop: Atom, out: *std.ArrayList(u8)) Atom {
        var actual_type: Atom = 0;
        var actual_fmt: c_int = 0;
        var nitems: c_ulong = 0;
        var bytes_after: c_ulong = 0;
        var data: ?[*]u8 = null;
        if (c.XGetWindowProperty(
            self.dpy,
            self.win,
            prop,
            0,
            0x1fffffff,
            c.True,
            0,
            &actual_type,
            &actual_fmt,
            &nitems,
            &bytes_after,
            &data,
        ) != 0) return 0;
        defer if (data) |d| {
            _ = c.XFree(@ptrCast(d));
        };
        if (actual_type == self.incr or data == null or actual_fmt != 8) return actual_type;
        out.appendSlice(std.heap.page_allocator, data.?[0..@intCast(nitems)]) catch {};
        return actual_type;
    }

    /// Asks the owner for `target` and collects the answer (one property, or an
    /// INCR sequence of them), into `out`. False when refused or silent.
    fn fetch(self: *Window, sel: Atom, target: Atom, out: *std.ArrayList(u8)) bool {
        // Property changes are wanted only while a paste is read (INCR sends it in chunks as
        // properties). Selected all the time they wake the loop: Mesa rewrites a window
        // property on swaps, and an animating loop that redraws on every wake then never
        // sleeps.
        _ = c.XSelectInput(self.dpy, self.win, event_mask | c.PropertyChangeMask);
        defer _ = c.XSelectInput(self.dpy, self.win, event_mask);
        _ = c.XDeleteProperty(self.dpy, self.win, sel);
        _ = c.XConvertSelection(self.dpy, sel, target, sel, self.win, 0);
        _ = c.XFlush(self.dpy);

        const total_deadline = @as(i64, @intCast(time.nowMs())) + 10_000;
        var incr = false;
        var started = false; // the SelectionNotify has come
        while (@as(i64, @intCast(time.nowMs())) < total_deadline) {
            var ev: c.XEvent = undefined;
            // Only the events this wait is about: the rest stay queued for the app.
            if (c.XCheckIfEvent(self.dpy, &ev, clipEventPredicate, @ptrCast(self)) == 0) {
                var pfd = [_]std.posix.pollfd{.{
                    .fd = c.XConnectionNumber(self.dpy),
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};
                const ready = std.posix.poll(&pfd, 1000) catch return false;
                if (ready == 0) return started and incr and out.items.len > 0; // the owner went quiet
                continue;
            }
            switch (ev.type) {
                c.SelectionRequest => self.onSelectionRequest(@ptrCast(&ev.xselectionrequest)),
                c.SelectionNotify => {
                    const se: *const c.XSelectionEvent = @ptrCast(&ev.xselection);
                    if (se.property == 0) return false; // refused
                    started = true;
                    const t = self.takeProperty(se.property, out);
                    if (t == self.incr) {
                        incr = true; // deleting the property (done above) starts the sequence
                    } else return out.items.len > 0;
                },
                c.PropertyNotify => {
                    const pe: *const c.XPropertyEvent = @ptrCast(&ev.xproperty);
                    // only our own transfer property: other windows' and Mesa's property
                    // changes are not chunks
                    if (!incr or pe.atom != sel or pe.state != c.PropertyNewValue) continue;
                    const before = out.items.len;
                    _ = self.takeProperty(pe.atom, out);
                    if (out.items.len == before) return out.items.len > 0; // an empty chunk ends it
                    if (out.items.len > clipboard.max_bytes) return false;
                },
                else => {},
            }
        }
        return false;
    }
};

/// Empties the connection's event queue into the windows it names. An event for a window we do
/// not know is dropped.
fn dispatch(dpy: *Display) void {
    const conn = &(g_conn orelse return);
    var ev: c.XEvent = undefined;
    while (c.XPending(dpy) > 0) {
        _ = c.XNextEvent(dpy, &ev);
        const w = conn.find(ev.xany.window) orelse continue;
        // The input method may consume an event (its own key sequence); skip
        // the rest of the handling exactly as Xlib documents.
        if (gl_im_filter(w.im, &ev) != 0) continue;
        w.handle(&ev);
    }
}

fn clipEventPredicate(dpy: ?*c.Display, ev: [*c]c.XEvent, arg: c.XPointer) callconv(.c) c_int {
    _ = dpy;
    const self: *const Window = @ptrCast(@alignCast(arg));
    return switch (ev.*.type) {
        c.SelectionNotify, c.SelectionRequest => 1,
        c.PropertyNotify => @intFromBool(ev.*.xproperty.window == self.win),
        else => 0,
    };
}

/// The text of selection `sel` (CLIPBOARD or PRIMARY), valid until the next call. `own` is what
/// we offer when we own it. Null when it holds none.
fn selectionText(win: *Window, sel: Atom, own: []const u8) ?[]const u8 {
    // When we own the selection, answer from our own copy: the server would
    // otherwise route the request back to us as a SelectionRequest, which this
    // synchronous wait has to handle mid-loop.
    const owner = c.XGetSelectionOwner(win.dpy, sel);
    if (isOurs(owner)) return if (own.len > 0) own else null;
    if (owner == 0) return null;

    // UTF-8 first; the old Latin-1 STRING only when nothing else is given.
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(std.heap.page_allocator);
    for ([_]Atom{ win.utf8_string, win.utf8_mime, XA_STRING }) |target| {
        raw.clearRetainingCapacity();
        if (!win.fetch(sel, target, &raw)) continue;
        g_clip_in.clearRetainingCapacity();
        if (target == XA_STRING) {
            clipboard.appendLatin1(&g_clip_in, std.heap.page_allocator, raw.items) catch return null;
        } else {
            g_clip_in.appendSlice(std.heap.page_allocator, raw.items) catch return null;
        }
        return g_clip_in.items;
    }
    return null;
}

/// Keeps a copy of `text` for as long as we own the selection (answered on request).
fn ownSelection(win: *Window, sel: Atom, slot: *[]const u8, text: []const u8) void {
    const store = std.heap.page_allocator.dupe(u8, text) catch return;
    if (slot.len > 0) std.heap.page_allocator.free(slot.*);
    slot.* = store;
    _ = c.XSetSelectionOwner(win.dpy, sel, win.win, 0);
    _ = c.XFlush(win.dpy);
}

/// The X11 clipboard's text, valid until the next call. Null when it holds none.
pub fn clipboardText(win: *Window) ?[]const u8 {
    return selectionText(win, win.clipboard, g_clip_out);
}

/// Replaces the clipboard text.
pub fn setClipboardText(win: *Window, text: []const u8) void {
    ownSelection(win, win.clipboard, &g_clip_out, text);
}

/// The PRIMARY selection's text (what is selected somewhere, pasted with the middle button).
pub fn primaryText(win: *Window) ?[]const u8 {
    return selectionText(win, XA_PRIMARY, g_prim_out);
}

/// Replaces the primary-selection text.
pub fn setPrimaryText(win: *Window, text: []const u8) void {
    ownSelection(win, XA_PRIMARY, &g_prim_out, text);
}

/// Whether the X connection has hung up or failed (checked without Xlib).
fn connectionLost(dpy: *Display) bool {
    var pfd = [_]std.posix.pollfd{.{ .fd = c.XConnectionNumber(dpy), .events = 0, .revents = 0 }};
    const n = std.posix.poll(&pfd, 0) catch return false;
    if (n == 0) return false;
    return pfd[0].revents & (std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL) != 0;
}

/// Blocks until events arrive or `timeout_ms` passes (`null` = forever).
pub fn waitForMessage(timeout_ms: ?u32) void {
    // The X connection fd wakes on any event; poll it instead of spinning.
    const dpy = (g_conn orelse {
        if (timeout_ms) |t| time.sleepMs(t) else time.sleepMs(1000);
        return;
    }).dpy;
    // The connection, and the wake pipe (`window.wake` from another thread).
    var fds: [2 + watchfds.max]std.posix.pollfd = undefined;
    fds[0..2].* = [_]std.posix.pollfd{
        .{ .fd = c.XConnectionNumber(dpy), .events = std.posix.POLL.IN, .revents = 0 },
        .{ .fd = wake.fd(), .events = std.posix.POLL.IN, .revents = 0 }, // -1 is ignored by poll
    };
    const ms: i32 = if (timeout_ms) |t| @intCast(t) else -1;
    const n = watchfds.appendTo(&fds, 2);
    _ = std.posix.poll(fds[0..n], ms) catch {};
    watchfds.note(fds[2..n]);
    if (fds[1].revents != 0) wake.drain();
}

/// No composition display on X11 yet (XIM commits finished text only).
pub fn imePreedit(win: *Window) ?types.Preedit {
    _ = win;
    return null;
}
/// Tells the input method where the caret is, in window coordinates.
pub fn setImeRect(win: *Window, x: f32, y: f32, w: f32, h: f32) void {
    _ = .{ win, x, y, w, h };
}
/// Enables or disables the input method.
pub fn setImeEnabled(win: *Window, on: bool) void {
    _ = .{ win, on };
}

/// True once after the window system asked for a repaint.
pub fn takeRefreshRequested(win: *Window) bool {
    const r = win.refresh;
    win.refresh = false;
    return r;
}

// ---- helpers ----------------------------------------------------------------
fn nowMs() u64 {
    return time.nowMs();
}

fn modsFrom(state: c_uint) Mods {
    return .{
        .ctrl = (state & c.ControlMask) != 0,
        .shift = (state & c.ShiftMask) != 0,
        .alt = (state & c.Mod1Mask) != 0,
        .super = (state & c.Mod4Mask) != 0,
    };
}

/// The character a level-0 keysym types: Latin-1 keysyms are their code points, `0x01000000 + cp` is Unicode
/// directly; anything else (function keys, dead keys) types nothing.
fn keysymChar(ks: c.KeySym) u21 {
    if ((ks >= 0x20 and ks < 0x7f) or (ks >= 0xa0 and ks <= 0xff)) return @intCast(ks);
    if (ks >= 0x01000100 and ks <= 0x0110ffff) return @intCast(ks - 0x01000000);
    return 0;
}

fn keysymToKey(ks: c.KeySym) Key {
    if (ks >= c.XK_a and ks <= c.XK_z) return @fromBackingInt(@intCast(@backingInt(Key.a) + (ks - c.XK_a)));
    if (ks >= c.XK_0 and ks <= c.XK_9) return @fromBackingInt(@intCast(@backingInt(Key.n0) + (ks - c.XK_0)));
    if (ks >= c.XK_F1 and ks <= c.XK_F12)
        return @fromBackingInt(@intCast(@backingInt(Key.f1) + (ks - c.XK_F1)));
    return switch (ks) {
        c.XK_space => .space,
        c.XK_Escape => .escape,
        c.XK_Return, c.XK_KP_Enter => .enter,
        c.XK_Tab => .tab,
        c.XK_BackSpace => .backspace,
        c.XK_Delete => .delete,
        c.XK_Insert => .insert,
        c.XK_Left => .left,
        c.XK_Right => .right,
        c.XK_Up => .up,
        c.XK_Down => .down,
        c.XK_Home => .home,
        c.XK_End => .end,
        c.XK_Prior => .page_up,
        c.XK_Next => .page_down,
        c.XK_minus => .minus,
        c.XK_equal => .equal,
        // '+' is shift-'=' and '_' is shift-'-' on most layouts: the shifted
        // symbol must reach Ctrl+'='/Ctrl+'-' (zoom). The character still arrives
        // as text.
        c.XK_plus => .equal,
        c.XK_underscore => .minus,
        c.XK_comma => .comma,
        c.XK_Shift_L, c.XK_Shift_R => .shift,
        c.XK_Control_L, c.XK_Control_R => .ctrl,
        c.XK_Alt_L, c.XK_Alt_R, c.XK_Meta_L, c.XK_Meta_R => .alt,
        c.XK_Super_L, c.XK_Super_R => .super,
        c.XK_KP_Add => .kp_add,
        c.XK_KP_Subtract => .kp_subtract,
        else => .unknown,
    };
}

fn readDpiScale(dpy: *Display) f32 {
    // The standard hint: `Xft.dpi` from the X resources (set by a toolkit or a
    // fractional-scale session, e.g. 120 for 125%).
    if (c.XGetDefault(dpy, "Xft", "dpi")) |s| {
        const dpi = std.fmt.parseFloat(f32, std.mem.span(s)) catch 0;
        if (dpi > 0) return dpi / 96.0;
    }
    // Else derive it from the screen's physical size, so a HiDPI display with no
    // Xft.dpi still scales instead of rendering tiny.
    const screen = c.XDefaultScreen(dpy);
    const w_px = c.XDisplayWidth(dpy, screen);
    const w_mm = c.XDisplayWidthMM(dpy, screen);
    if (w_px > 0 and w_mm > 0) {
        const dpi = @as(f32, @floatFromInt(w_px)) / (@as(f32, @floatFromInt(w_mm)) / 25.4);
        if (dpi > 0) return dpi / 96.0;
    }
    return 1.0;
}
