//! The window: platform windows (X11 or Wayland on Linux, Win32 on Windows, or none)
//! behind one `Window`, with the input and frame behaviour that is the same everywhere:
//! the event list a frame sees, the pointer and size the loop polls, synthetic input, the
//! clipboard, and the move and resize of a frameless window handed to the system from the
//! regions the app lists.
//!
//! The platform is a tagged union (`Os`); `create` picks it (Wayland when the session has
//! one, else X11; `headless` when asked). Every platform window offers the same calls, so
//! the methods here are one `switch` each. All of it is single-threaded except `wake`.
const std = @import("std");
const builtin = @import("builtin");
const types = @import("event.zig");
const time = @import("time.zig");
const headless = @import("headless.zig");
const native_mod = @import("native.zig");

const is_windows = builtin.os.tag == .windows;
const x11 = if (is_windows) struct {} else @import("x11.zig");
const wayland = if (is_windows) struct {} else @import("wayland.zig");
const win32 = if (is_windows) @import("win32.zig") else struct {};
const wake_pipe = if (is_windows) struct {} else @import("wake.zig");
const watch_fds = if (is_windows) struct {} else @import("watchfds.zig");
const win_frame = if (is_windows) @import("win32_frame.zig") else struct {
    pub const State = struct {};
};

/// What a platform window is created with.
pub const Config = types.Config;
/// One input event from the window system.
pub const Event = types.Event;
/// Why a window could not be created.
pub const Error = types.Error;
/// A system cursor shape.
pub const Cursor = types.Cursor;
/// A width and height in pixels.
pub const Size = types.Size;
/// A window position in screen pixels.
pub const Pos = types.Pos;
/// Pointer position in window coordinates.
pub const MousePos = types.MousePos;
/// What a point of a frameless window means to the system.
pub const Hit = types.Hit;
/// The cursor a window part calls for.
pub const cursorForHit = types.cursorForHit;
/// One region the app hands the system for moving or resizing.
pub const Region = types.Region;
/// The window system a run is using.
pub const Platform = types.Platform;
/// What the window system can do about the frame.
pub const FrameCaps = types.FrameCaps;
/// Text an input method is composing but has not committed.
pub const Preedit = types.Preedit;

const Os = if (is_windows)
    union(enum) { win32: win32.Window, headless: headless.Window }
else
    union(enum) { x11: x11.Window, wayland: wayland.Window, headless: headless.Window };

/// The module of the platform a variant belongs to, for the calls that are not methods of its window.
fn platformOf(comptime tag: std.meta.Tag(Os)) type {
    return if (tag == .headless) headless else if (is_windows) win32 else if (tag == .x11) x11 else wayland;
}

/// How far the pointer must travel with the button down before the system is handed the drag
/// (logical pixels).
const drag_threshold: f32 = 4;
const queue_len = 256;

/// A left press on a caption or a border, kept until the pointer has travelled far enough to be a drag (a
/// click or a double-click must reach the app).
const Press = struct { x: f32, y: f32, hit: Hit };

/// One platform window behind a common surface: events, size, cursor, clipboard and frame regions.
pub const Window = struct {
    alloc: std.mem.Allocator,
    os: Os,
    /// Logical size, and the framebuffer's (they differ only on a scaled Wayland output).
    width: c_int,
    height: c_int,
    fb_width: c_int,
    fb_height: c_int,
    scale: f32 = 1,
    mouse: MousePos = .{ .x = 0, .y = 0 },
    close_requested: bool = false,
    /// The system connection is gone (the display server ended, the window was destroyed
    /// under us): closing is then not a request that can be refused.
    connection_lost: bool = false,
    cursor: Cursor = .default,

    /// The events of the last poll, in order, with the monotonic time each arrived.
    queue: [queue_len]Event = undefined,
    times: [queue_len]f64 = undefined,
    queue_len: usize = 0,
    /// How many of the queue's first entries the last `poll` handed out. On Windows another
    /// window's pump can call back into this window's frame (a click on its own close button)
    /// between two of its polls: that press is queued after these, and must survive the next
    /// poll, which drops only what was already delivered.
    delivered: usize = 0,
    /// Synthetic input (`inject*`), merged into the next poll. It is kept here and not in the platform
    /// window's own list, which every pump clears.
    inj: types.Injector = .{},
    /// The last paste (NUL-terminated), handed out until the next one.
    paste: std.ArrayList(u8) = .empty,

    /// A frameless window (`Config.decorated = false`): the system moves and resizes it, from the regions the
    /// app lists and the border band.
    decorated: bool,
    resize_border: f32,
    regions: [types.hit.max_regions]Region = undefined,
    region_len: usize = 0,
    /// Bumped by every `setRegions`.
    regions_version: u32 = 0,
    press: ?Press = null,
    /// Windows: the subclass that gives a frameless window the system's move, size and snap.
    frame: win_frame.State = .{},
    frame_installed: bool = false,

    /// Heap-allocated: the Windows frame subclass keeps a pointer to it.
    pub fn create(alloc: std.mem.Allocator, cfg: Config) !*Window {
        const self = try alloc.create(Window);
        errdefer alloc.destroy(self);
        self.* = .{
            .alloc = alloc,
            .os = try createOs(cfg),
            .width = cfg.width,
            .height = cfg.height,
            .fb_width = cfg.width,
            .fb_height = cfg.height,
            .decorated = cfg.decorated,
            .resize_border = cfg.resize_border,
        };
        // the OS window moved into place: re-point its user data
        if (is_windows and self.os == .win32) self.os.win32.claim();
        // likewise: the connection routes events to this address
        if (!is_windows and self.os == .x11) self.os.x11.claim();
        if (cfg.gl and !cfg.headless) self.setVsync(cfg.vsync);
        self.applyWinFrame();
        return self;
    }

    fn createOs(cfg: Config) !Os {
        if (cfg.headless) return .{ .headless = try headless.Window.create(cfg) };
        if (is_windows) return .{ .win32 = try win32.Window.create(cfg) };
        wake_pipe.init(); // before any other thread can `wake`
        // Wayland when the session has one (or it was asked for), else X11 (also the fallback
        // when Wayland fails)
        const want_wayland = switch (cfg.linux_backend) {
            .x11 => false,
            .wayland => true,
            .auto => std.c.getenv("WAYLAND_DISPLAY") != null,
        };
        if (want_wayland) {
            if (wayland.Window.create(cfg)) |w| return .{ .wayland = w } else |_| {}
        }
        return .{ .x11 = try x11.Window.create(cfg) };
    }

    pub fn destroy(self: *Window) void {
        self.paste.deinit(self.alloc);
        switch (self.os) {
            inline else => |*w| w.destroy(),
        }
        self.alloc.destroy(self);
    }

    pub fn platform(self: *const Window) Platform {
        return switch (self.os) {
            inline else => |_, tag| @field(Platform, @tagName(tag)),
        };
    }

    /// The window as the GL surface wants it named. Needs the window's context to be current
    /// (`create` did that).
    pub fn native(self: *Window) native_mod.Native {
        if (self.os == .headless) return .headless;
        if (is_windows) return .win32;
        return switch (self.os) {
            .x11 => |*w| .{ .x11 = @ptrCast(w.dpy) },
            .wayland => .wayland,
            .headless => unreachable,
        };
    }

    /// Makes this window the one GL draws into and the next swap presents. Windows of one
    /// process share one GL context; call this before drawing into a window that is not the
    /// last one made current. On Windows it does nothing yet.
    pub fn makeCurrent(self: *Window) void {
        if (is_windows) {
            switch (self.os) {
                .win32 => |*w| w.makeCurrent(),
                .headless => {},
            }
            return;
        }
        switch (self.os) {
            .x11 => |*w| w.makeCurrent(),
            .wayland => |*w| w.makeCurrent(),
            .headless => {},
        }
    }

    // ---- events ----

    pub fn shouldClose(self: *const Window) bool {
        return self.close_requested;
    }

    /// Takes what the system has queued: the list `events` returns, the pointer, the size, the close flag.
    pub fn poll(self: *Window) void {
        // Drop what the last poll delivered, first: the pump may call back (the frameless
        // Windows frame pushes its own presses), and so may another window's pump before this
        // poll; those entries stay.
        // (Windows only: elsewhere nothing calls back into a window between its polls, and what
        // the app pushed after the last one has always been dropped here)
        if (is_windows) self.dropDelivered() else {
            self.queue_len = 0;
            self.delivered = 0;
        }
        const alive = switch (self.os) {
            inline else => |*w| w.pump(),
        };
        if (!alive) {
            self.close_requested = true;
            self.connection_lost = true;
        }
        // The pump's own list and size (a Windows window clears its list here, after taking it;
        // the others on every pump).
        if (self.os == .headless) {
            const w = &self.os.headless;
            self.take(w.width, w.height, w.width, w.height, w.dpi_scale, &.{});
        } else if (is_windows) {
            // A resize that arrived outside the pump (maximize or restore from inside a frame
            // sends WM_SIZE during the call) is not in the event list: take the size from the
            // window.
            const w = &self.os.win32;
            self.take(
                if (w.width > 0) w.width else self.width,
                if (w.height > 0) w.height else self.height,
                w.width,
                w.height,
                1,
                w.events[0..w.event_len],
            );
            // taken: the list is this window's own, and another window's pump may fill it
            // before the next poll
            w.event_len = 0;
        } else switch (self.os) {
            .x11 => |*w| self.take(
                w.width,
                w.height,
                w.width,
                w.height,
                w.dpi_scale,
                w.events[0..w.event_len],
            ),
            .wayland => |*w| self.take(
                w.width,
                w.height,
                w.fb_width,
                w.fb_height,
                w.dpi_scale,
                w.events[0..w.event_len],
            ),
            .headless => unreachable,
        }
        self.inj.drainInto(&self.queue, &self.times, &self.queue_len);
        self.delivered = self.queue_len;
    }

    /// Windows only: `cb(ctx)` is called from inside the system's own loop while the user
    /// resizes or moves the window (the loop never returns to `poll` until the gesture ends),
    /// so the app can draw the new size at once. No-op elsewhere.
    pub fn setPaintHook(self: *Window, cb: *const fn (?*anyopaque) void, ctx: ?*anyopaque) void {
        if (!is_windows or self.os != .win32) return;
        self.os.win32.frame_cb = cb;
        self.os.win32.frame_ctx = ctx;
    }

    /// Windows only: takes the size from the system window without pumping its messages (for a
    /// paint hook, which runs inside the pump) and drops the events of the last poll, which were
    /// already served.
    pub fn syncSize(self: *Window) void {
        if (!is_windows or self.os != .win32) return;
        const w = &self.os.win32;
        w.updateClientSize();
        self.dropDelivered();
        self.take(w.width, w.height, w.width, w.height, 1, &.{});
    }

    /// Drops the events already served and keeps the ones pushed since (the frameless Windows frame pushes
    /// presses and releases from inside the pump).
    fn dropDelivered(self: *Window) void {
        const keep = self.queue_len -| self.delivered;
        if (keep > 0 and self.delivered > 0) {
            std.mem.copyForwards(Event, self.queue[0..keep], self.queue[self.delivered..self.queue_len]);
            std.mem.copyForwards(f64, self.times[0..keep], self.times[self.delivered..self.queue_len]);
        }
        self.queue_len = keep;
        self.delivered = 0;
    }

    /// `mousePos` after the pointer left the window: outside every rectangle of the body.
    pub const pointer_outside: MousePos = .{ .x = -1, .y = -1 };

    fn take(self: *Window, w: c_int, h: c_int, fw: c_int, fh: c_int, scale: f32, evs: []const Event) void {
        self.width = w;
        self.height = h;
        self.fb_width = if (fw > 0) fw else w;
        self.fb_height = if (fh > 0) fh else h;
        self.scale = scale;
        for (evs) |e| switch (e) {
            .key, .text, .scroll, .focus => self.push(e),
            .mouse_button => |m| {
                self.push(e);
                if (m.button == .left) self.dragButton(m.pressed, m.x, m.y);
            },
            .mouse_move => |m| {
                self.mouse = .{ .x = m.x, .y = m.y };
                self.dragMove(m.x, m.y);
            },
            .mouse_leave => self.mouse = pointer_outside,
            .resize => |r| {
                self.width = r.w;
                self.height = r.h;
            },
            .close => self.close_requested = true,
        };
    }

    fn push(self: *Window, e: Event) void {
        if (self.queue_len >= queue_len) return; // dropped, like real input that outruns the loop
        self.queue[self.queue_len] = e;
        self.times[self.queue_len] = types.monotonicSecs();
        self.queue_len += 1;
    }

    /// Blocks until there is something to do, then polls.
    pub fn wait(self: *Window) void {
        if (self.inj.len == 0) self.waitFor(null);
        self.poll();
    }

    pub fn waitTimeout(self: *Window, seconds: f64) void {
        const ms: u32 = @intFromFloat(@min(@max(0, seconds) * 1000.0, 60000.0));
        if (self.inj.len == 0) self.waitFor(ms);
        self.poll();
    }

    fn waitFor(self: *Window, timeout_ms: ?u32) void {
        switch (self.os) {
            inline else => |_, tag| platformOf(tag).waitForMessage(timeout_ms),
        }
    }

    /// Ends a blocked `wait` from any thread.
    pub fn wake(self: *const Window) void {
        _ = self;
        if (is_windows) win32.wake() else wake_pipe.signal();
    }

    /// Extra descriptors a blocked wait also wakes for (POSIX: child output, sockets). The set is replaced on
    /// every call. Windows has no such thing yet.
    pub fn setWatchFds(_: *Window, fds: []const i32) void {
        if (!is_windows) watch_fds.replace(fds);
    }

    /// True once after a wait ended because a descriptor given to `setWatchFds` became readable.
    pub fn takeWatchWake(_: *Window) bool {
        return if (is_windows) false else watch_fds.take();
    }

    /// True once after the window system asked for a repaint (an expose, a configure).
    pub fn takeRefreshRequested(self: *Window) bool {
        return switch (self.os) {
            inline else => |*w, tag| platformOf(tag).takeRefreshRequested(w),
        };
    }

    pub fn events(self: *const Window) []const Event {
        return self.queue[0..self.queue_len];
    }

    pub fn eventTimes(self: *const Window) []const f64 {
        return self.times[0..self.queue_len];
    }

    /// The pointer, in window coordinates (the injected one once `injectMove` was called).
    pub fn mousePos(self: *const Window) MousePos {
        return self.inj.mouse orelse self.mouse;
    }

    pub fn size(self: *const Window) Size {
        return .{ .w = self.width, .h = self.height };
    }

    /// The drawable size in pixels: `scale` times the window on a scaled Wayland output, the
    /// window elsewhere.
    pub fn framebufferSize(self: *const Window) Size {
        return .{ .w = self.fb_width, .h = self.fb_height };
    }

    // ---- window state ----

    pub fn setTitle(self: *Window, title: [:0]const u8) void {
        switch (self.os) {
            inline else => |*w| w.setTitle(title),
        }
    }

    pub fn setOpacity(self: *Window, opacity: f32) void {
        switch (self.os) {
            inline else => |*w| w.setOpacity(opacity),
        }
    }

    /// The swap interval of the window's GL context.
    pub fn setVsync(self: *Window, on: bool) void {
        switch (self.os) {
            inline else => |*w| w.setVsync(@intFromBool(on)),
        }
    }

    pub fn setCursor(self: *Window, shape: Cursor) void {
        if (self.cursor == shape) return;
        self.cursor = shape;
        switch (self.os) {
            inline else => |*w| w.setCursor(shape),
        }
    }

    pub fn minimize(self: *Window) void {
        switch (self.os) {
            inline else => |*w| w.minimize(),
        }
    }

    pub fn maximize(self: *Window) void {
        switch (self.os) {
            inline else => |*w| w.setMaximized(true),
        }
    }

    pub fn restore(self: *Window) void {
        switch (self.os) {
            inline else => |*w| w.setMaximized(false),
        }
    }

    pub fn isMaximized(self: *Window) bool {
        return switch (self.os) {
            inline else => |*w| w.isMaximized(),
        };
    }

    /// Screen position. Wayland has no global positions: it is always (0, 0) there, and
    /// `setPosition` does nothing.
    pub fn position(self: *Window) Pos {
        return switch (self.os) {
            inline else => |*w| w.position(),
        };
    }

    /// The pointer on the screen, in the same coordinates as `position`; null where the system
    /// gives no global coordinates (Wayland, macOS here), which is also when `position` means
    /// nothing.
    pub fn pointerOnScreen(self: *Window) ?Pos {
        return switch (self.os) {
            inline else => |*w| if (@hasDecl(@TypeOf(w.*), "pointerOnScreen")) w.pointerOnScreen() else null,
        };
    }

    /// For tests: where the headless window says the pointer is on the screen.
    pub fn injectScreenPointer(self: *Window, x: c_int, y: c_int) void {
        switch (self.os) {
            .headless => |*w| w.screen_pointer = .{ .x = x, .y = y },
            else => {},
        }
    }

    pub fn setPosition(self: *Window, x: c_int, y: c_int) void {
        switch (self.os) {
            inline else => |*w| w.setPosition(x, y),
        }
    }

    pub fn setSize(self: *Window, w: c_int, h: c_int) void {
        switch (self.os) {
            inline else => |*win| win.setSize(@max(1, w), @max(1, h)),
        }
    }

    // ---- clipboard and input method ----

    /// The system clipboard's text (what another program copied, or what we did), valid until the next call.
    pub fn clipboard(self: *Window) ?[:0]const u8 {
        const text = switch (self.os) {
            inline else => |*w, tag| platformOf(tag).clipboardText(w),
        } orelse return null;
        return self.keepPaste(text);
    }

    pub fn setClipboard(self: *Window, text: [:0]const u8) void {
        switch (self.os) {
            inline else => |*w, tag| platformOf(tag).setClipboardText(w, text),
        }
    }

    /// The primary selection (what is selected in some window; pasted with the middle button),
    /// valid until the next call. Null where the system has none (Windows).
    pub fn primary(self: *Window) ?[:0]const u8 {
        const text = switch (self.os) {
            inline else => |*w, tag| platformOf(tag).primaryText(w),
        } orelse return null;
        return self.keepPaste(text);
    }

    /// Makes `text` the primary selection. Does nothing where the system has none.
    pub fn setPrimary(self: *Window, text: [:0]const u8) void {
        switch (self.os) {
            inline else => |*w, tag| platformOf(tag).setPrimaryText(w, text),
        }
    }

    fn keepPaste(self: *Window, text: []const u8) ?[:0]const u8 {
        self.paste.clearRetainingCapacity();
        self.paste.appendSlice(self.alloc, text) catch return null;
        self.paste.append(self.alloc, 0) catch return null;
        return self.paste.items[0 .. self.paste.items.len - 1 :0];
    }

    /// The input method's composition in progress, or null (valid until the next poll).
    pub fn preedit(self: *Window) ?Preedit {
        return switch (self.os) {
            inline else => |*w, tag| platformOf(tag).imePreedit(w),
        };
    }

    /// Where the caret is (window coordinates), for the input method's candidate window.
    pub fn setImeRect(self: *Window, x: f32, y: f32, w: f32, h: f32) void {
        switch (self.os) {
            inline else => |*win, tag| platformOf(tag).setImeRect(win, x, y, w, h),
        }
    }

    /// Whether the input method should be active (a text field has focus). On by default.
    pub fn setImeEnabled(self: *Window, on: bool) void {
        switch (self.os) {
            inline else => |*w, tag| platformOf(tag).setImeEnabled(w, on),
        }
    }

    // ---- the frame: decorations, regions, system move and resize ----

    /// Shows or hides the system frame at run time. A window without it is moved and resized by
    /// the system from the regions the app lists (`setRegions`), so that logic follows the
    /// switch.
    pub fn setDecorations(self: *Window, on: bool) void {
        self.decorated = on;
        self.press = null;
        switch (self.os) {
            inline else => |*w| w.setDecorations(on),
        }
        self.applyWinFrame();
    }

    /// What this window system can do about the frame.
    pub fn frameCaps(self: *const Window) types.FrameCaps {
        return .{
            .server_decorations = switch (self.os) {
                inline else => |*w| w.serverDecorations(),
            },
            .can_frameless = true,
        };
    }

    /// The parts of a frameless window: what the system should do when a press starts there.
    pub fn setRegions(self: *Window, list: []const Region) void {
        self.regions_version +%= 1;
        self.region_len = @min(list.len, self.regions.len);
        @memcpy(self.regions[0..self.region_len], list[0..self.region_len]);
    }

    /// What is at a window point, by the regions from `setRegions` and the resize band (none
    /// while maximized): the system's vocabulary, for an app that sets the cursor from it
    /// (`types.cursorForHit`).
    pub fn hitAt(self: *const Window, x: f32, y: f32) Hit {
        return types.hit.hitAt(
            self.regions[0..self.region_len],
            self.borderWidth(),
            @floatFromInt(self.width),
            @floatFromInt(self.height),
            x,
            y,
        );
    }

    /// The border band a frameless window offers: none while decorated or maximized.
    fn borderWidth(self: *const Window) f32 {
        if (self.decorated) return 0;
        return if (@constCast(self).isMaximized()) 0 else self.resize_border;
    }

    /// A left press (`down`) or release at (x, y): a press on a caption or a border is kept as a
    /// pending drag.
    fn dragButton(self: *Window, down: bool, x: f32, y: f32) void {
        if (self.decorated) return;
        if (!down) {
            self.press = null;
            return;
        }
        const h = self.hitAt(x, y);
        self.press = if (h == .caption or h.isResize()) .{ .x = x, .y = y, .hit = h } else null;
    }

    /// The pointer moved: once a pending press has travelled `drag_threshold`, the system is
    /// handed the move or the resize. It then owns the pointer, so the app is given the button
    /// release it will never see.
    fn dragMove(self: *Window, x: f32, y: f32) void {
        const p = self.press orelse return;
        if (@abs(x - p.x) < drag_threshold and @abs(y - p.y) < drag_threshold) return;
        self.press = null;
        if (self.beginSystemDrag(p.hit)) self.push(.{
            .mouse_button = .{ .button = .left, .pressed = false, .x = x, .y = y },
        });
    }

    fn beginSystemDrag(self: *Window, h: Hit) bool {
        if (is_windows) return switch (self.os) {
            .headless => false,
            else => win_frame.beginSystemDrag(self.os.win32.hwndPtr().?, h),
        };
        const edge: ?types.Edge = switch (h) {
            .resize_n => .n,
            .resize_s => .s,
            .resize_e => .e,
            .resize_w => .w,
            .resize_ne => .ne,
            .resize_nw => .nw,
            .resize_se => .se,
            .resize_sw => .sw,
            else => null,
        };
        return switch (self.os) {
            .headless => false,
            inline else => |*w| if (edge) |e| w.beginResize(e) else w.beginMove(),
        };
    }

    // ---- Windows: what the frame subclass asks of the window layer ----
    const win_host = if (is_windows) struct {
        fn hitAt(ctx: *anyopaque, x: f32, y: f32) Hit {
            const self: *const Window = @ptrCast(@alignCast(ctx));
            return self.hitAt(x, y);
        }
        fn pointerMoved(ctx: *anyopaque, x: f64, y: f64) void {
            const self: *Window = @ptrCast(@alignCast(ctx));
            self.mouse = .{ .x = x, .y = y };
            self.dragMove(@floatCast(x), @floatCast(y));
        }
        fn leftButton(ctx: *anyopaque, pressed: bool) void {
            const self: *Window = @ptrCast(@alignCast(ctx));
            const x: f32 = @floatCast(self.mouse.x);
            const y: f32 = @floatCast(self.mouse.y);
            self.push(.{ .mouse_button = .{ .button = .left, .pressed = pressed, .x = x, .y = y } });
            self.dragButton(pressed, x, y);
        }
        fn isMaximized(ctx: *anyopaque) bool {
            const self: *Window = @ptrCast(@alignCast(ctx));
            return self.isMaximized();
        }
    } else struct {};

    /// Windows: a frameless window gets the frame subclass (installed once; later switches only activate or
    /// deactivate it).
    fn applyWinFrame(self: *Window) void {
        if (!is_windows or self.os == .headless) return;
        const hwnd: *anyopaque = self.os.win32.hwndPtr() orelse return;
        if (!self.frame_installed) {
            if (self.decorated) return;
            win_frame.install(hwnd, &self.frame, .{
                .ctx = self,
                .hitAt = win_host.hitAt,
                .pointerMoved = win_host.pointerMoved,
                .leftButton = win_host.leftButton,
                .isMaximized = win_host.isMaximized,
            });
            self.frame_installed = true;
        } else {
            win_frame.setActive(hwnd, &self.frame, !self.decorated);
        }
    }

    // ---- synthetic input: as if the user did it (scripts, tests); delivered at the next poll ----

    pub fn injectEvent(self: *Window, e: Event) void {
        self.inj.push(e);
    }

    pub fn injectMove(self: *Window, x: f64, y: f64) void {
        self.inj.mouse = .{ .x = x, .y = y };
    }

    pub fn injectButton(self: *Window, button: types.MouseButton, down: bool) void {
        const at = self.inj.mouse orelse self.mouse;
        self.inj.push(.{
            .mouse_button = .{
                .button = button,
                .pressed = down,
                .x = @floatCast(at.x),
                .y = @floatCast(at.y),
            },
        });
    }

    pub fn injectKey(self: *Window, key: types.Key, mods: types.Mods, action: types.Action) void {
        self.inj.push(.{ .key = .{ .key = key, .mods = mods, .action = action } });
    }

    /// Text as committed codepoints; control characters are skipped.
    pub fn injectText(self: *Window, utf8: []const u8) void {
        var it = std.unicode.Utf8Iterator{ .bytes = utf8, .i = 0 };
        while (it.nextCodepoint()) |cp| {
            if (cp < 0x20 or cp == 0x7F) continue;
            self.inj.push(.{ .text = cp });
        }
    }

    /// A composition in progress. Only a headless window has no real input method to supply it.
    pub fn injectPreedit(self: *Window, utf8: []const u8, cursor: i32) void {
        switch (self.os) {
            .headless => |*w| headless.setPreedit(w, utf8, cursor),
            else => {},
        }
    }
};

// ---- tests ---------------------------------------------------------------------------------------

test "the pointer reads as outside the window after it leaves" {
    const w = try Window.create(std.testing.allocator, .{
        .width = 64,
        .height = 48,
        .headless = true,
        .gl = false,
    });
    defer w.destroy();
    w.take(64, 48, 64, 48, 1, &.{.{ .mouse_move = .{ .x = 20, .y = 30 } }});
    try std.testing.expectEqual(@as(f64, 20), w.mousePos().x);
    w.take(64, 48, 64, 48, 1, &.{.mouse_leave});
    try std.testing.expectEqual(Window.pointer_outside, w.mousePos());
}

test "injected input arrives in order, once, and the pointer follows (headless)" {
    const w = try Window.create(std.testing.allocator, .{
        .width = 64,
        .height = 48,
        .headless = true,
        .gl = false,
    });
    defer w.destroy();
    try std.testing.expectEqual(Platform.headless, w.platform());

    w.injectMove(12, 34);
    w.injectButton(.left, true);
    w.injectKey(.a, .{ .ctrl = true }, .press);
    w.injectText("h\u{e9}\n"); // the newline is a control character: skipped
    try std.testing.expectEqual(@as(f64, 12), w.mousePos().x);

    w.poll();
    const ev = w.events();
    try std.testing.expectEqual(@as(usize, 4), ev.len);
    try std.testing.expect(
        ev[0] == .mouse_button and ev[0].mouse_button.x == 12 and ev[0].mouse_button.y == 34,
    );
    try std.testing.expect(ev[1] == .key and ev[1].key.key == .a and ev[1].key.mods.ctrl);
    try std.testing.expectEqual(@as(u21, 'h'), ev[2].text);
    try std.testing.expectEqual(@as(u21, 0xe9), ev[3].text);
    try std.testing.expectEqual(ev.len, w.eventTimes().len);

    w.poll(); // a second poll starts clean: nothing is replayed
    try std.testing.expectEqual(@as(usize, 0), w.events().len);
}

test "size, clipboard and composition are held by the window (headless)" {
    const w = try Window.create(std.testing.allocator, .{
        .width = 64,
        .height = 48,
        .headless = true,
        .gl = false,
    });
    defer w.destroy();
    try std.testing.expectEqual(Size{ .w = 64, .h = 48 }, w.size());
    w.setSize(100, 80);
    w.poll();
    try std.testing.expectEqual(Size{ .w = 100, .h = 80 }, w.framebufferSize());

    try std.testing.expect(w.clipboard() == null);
    w.setClipboard("h\u{e9}llo");
    try std.testing.expectEqualStrings("h\u{e9}llo", w.clipboard().?);
    try std.testing.expect(w.primary() == null);
    w.setPrimary("picked");
    try std.testing.expectEqualStrings("picked", w.primary().?);
    try std.testing.expectEqualStrings("h\u{e9}llo", w.clipboard().?);

    try std.testing.expect(w.preedit() == null);
    w.injectPreedit("\u{306b}\u{307b}", 3);
    try std.testing.expectEqualStrings("\u{306b}\u{307b}", w.preedit().?.text);

    try std.testing.expect(!w.isMaximized());
    w.maximize();
    try std.testing.expect(w.isMaximized());
    w.restore();
    try std.testing.expect(!w.isMaximized());
}

test "a frameless window hands a press on the caption to the system only after the drag threshold" {
    const w = try Window.create(std.testing.allocator, .{
        .width = 200,
        .height = 100,
        .headless = true,
        .gl = false,
        .decorated = false,
    });
    defer w.destroy();
    w.setRegions(&.{.{ .x = 0, .y = 0, .w = 200, .h = 30, .hit = .caption }});
    try std.testing.expectEqual(Hit.caption, w.hitAt(100, 15));
    try std.testing.expectEqual(Hit.resize_n, w.hitAt(100, 2)); // the border band wins over the caption
    try std.testing.expectEqual(Hit.client, w.hitAt(100, 60));

    w.dragButton(true, 100, 15);
    try std.testing.expect(w.press != null);
    w.dragMove(101, 16); // under the threshold: still a click
    try std.testing.expect(w.press != null);
    // far enough, but a headless window has no system to hand it to: no release is made up
    w.dragMove(110, 15);
    try std.testing.expect(w.press == null);
    try std.testing.expectEqual(@as(usize, 0), w.events().len);

    w.dragButton(true, 100, 60); // a press in the body is not a drag
    try std.testing.expect(w.press == null);
}

test "window controls and wake work on a real display (skips with none)" {
    const w = Window.create(std.testing.allocator, .{
        .width = 200,
        .height = 120,
        .decorated = false,
    }) catch return error.SkipZigTest;
    defer w.destroy();
    inline for (@typeInfo(Cursor).@"enum".field_names) |name| w.setCursor(@field(Cursor, name));
    w.setCursor(.default);
    w.poll();

    // wake from another thread ends a blocked wait
    const Waker = struct {
        win: *const Window,
        fn run(self: @This()) void {
            time.sleepMs(150);
            self.win.wake();
        }
    };
    const t = try std.Thread.spawn(.{}, Waker.run, .{Waker{ .win = w }});
    const t0 = time.nowMs();
    w.wait();
    const waited = time.nowMs() - t0;
    t.join();
    try std.testing.expect(waited < 5000);
}

test "two X11 windows share one connection and one context (skips with no X server)" {
    if (is_windows) return error.SkipZigTest;
    const a = Window.create(std.testing.allocator, .{
        .width = 120,
        .height = 80,
        .linux_backend = .x11,
    }) catch return error.SkipZigTest;
    var a_alive = true;
    defer if (a_alive) a.destroy();
    const b = Window.create(std.testing.allocator, .{
        .width = 90,
        .height = 60,
        .linux_backend = .x11,
    }) catch return error.SkipZigTest;
    defer b.destroy();
    // one connection: the same Display, and different windows
    try std.testing.expect(a.os.x11.dpy == b.os.x11.dpy);
    try std.testing.expect(a.os.x11.win != b.os.x11.win);

    const glXGetCurrentDrawable = @extern(*const fn () callconv(.c) c_ulong, .{
        .name = "glXGetCurrentDrawable",
    });
    a.makeCurrent();
    try std.testing.expectEqual(a.os.x11.win, glXGetCurrentDrawable());
    b.makeCurrent();
    try std.testing.expectEqual(b.os.x11.win, glXGetCurrentDrawable());

    // each window gets its own events and its own size
    a.poll();
    b.poll();
    try std.testing.expectEqual(@as(c_int, 120), a.size().w);
    try std.testing.expectEqual(@as(c_int, 90), b.size().w);

    // the first window can go while the second keeps the context
    a.destroy();
    a_alive = false;
    b.makeCurrent();
    try std.testing.expectEqual(b.os.x11.win, glXGetCurrentDrawable());
}

test "two Wayland windows share one connection and one context (skips with no compositor)" {
    if (is_windows) return error.SkipZigTest;
    const a = Window.create(std.testing.allocator, .{
        .width = 120,
        .height = 80,
        .linux_backend = .wayland,
    }) catch return error.SkipZigTest;
    var a_alive = true;
    defer if (a_alive) a.destroy();
    if (a.platform() != .wayland) return error.SkipZigTest; // the session fell back to X11
    const b = Window.create(std.testing.allocator, .{
        .width = 90,
        .height = 60,
        .linux_backend = .wayland,
    }) catch return error.SkipZigTest;
    defer b.destroy();
    try std.testing.expect(a.os.wayland.impl == b.os.wayland.impl); // one connection
    try std.testing.expect(a.os.wayland.w != b.os.wayland.w);

    const eglGetCurrentSurface = @extern(*const fn (c_int) callconv(.c) ?*anyopaque, .{
        .name = "eglGetCurrentSurface",
    });
    a.makeCurrent();
    try std.testing.expect(eglGetCurrentSurface(0x3059) == @as(?*anyopaque, a.os.wayland.w.egl_surface));
    b.makeCurrent();
    try std.testing.expect(eglGetCurrentSurface(0x3059) == @as(?*anyopaque, b.os.wayland.w.egl_surface));

    a.poll();
    b.poll();
    try std.testing.expect(a.size().w > 0 and b.size().w > 0);

    // the first window can go while the second keeps the connection and the context
    a.destroy();
    a_alive = false;
    b.makeCurrent();
    try std.testing.expect(eglGetCurrentSurface(0x3059) == @as(?*anyopaque, b.os.wayland.w.egl_surface));
    b.poll();
}
