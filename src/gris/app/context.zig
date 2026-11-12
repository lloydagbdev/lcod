//! What an app asks of the window and the platform (`Context`, handed to `input` and `update`), and what
//! it paints from (`Frame`, handed to `draw`). `Frame` is data; `Context` is the one object that can
//! change things.
//!
//! The same `Context` lives for the whole run. Fields in the first groups are the app's to read; `sys`
//! and `loop` are the loop's bookkeeping and nothing outside the module reads them.
const std = @import("std");
const builtin = @import("builtin");
const window = @import("../platform/window.zig");
const hit = @import("../platform/hit.zig");
const event = @import("../platform/event.zig");
const gpu = @import("../render/gpu.zig");
const geom = @import("../geom.zig");
const keys = @import("../input/keys.zig");
const pointer_mod = @import("../input/pointer.zig");
const canvas_mod = @import("../render/paint/canvas.zig");
const theme_mod = @import("../render/paint/theme.zig");
const config = @import("config.zig");

/// Whether the system or the app draws the window frame right now.
pub const FrameMode = config.FrameMode;
/// The window system the run is using.
pub const Platform = event.Platform;
/// Whether closing a secondary window ends the run.
pub const ClosePolicy = config.ClosePolicy;

/// Names a window of the run. `.main` is the first one; the others are given out by `Context.openWindow`
/// and not reused.
pub const WindowId = enum(u16) { main = 0, _ };

/// What `Context.openWindow` needs: a title and a size in logical pixels.
pub const WindowOptions = struct {
    title: [:0]const u8 = "window",
    width: c_int = 640,
    height: c_int = 420,
};

/// The most distinct windows `closeWindow` can have waiting at the end of one turn. The engine allows at
/// most 8 live windows, so sixteen leaves room to spare; past it a close is ignored rather than
/// allocated.
pub const max_pending_closes: usize = 16;
/// One region of a frameless window: where the system should move, resize or show a button.
pub const Region = hit.Region;

const Rect = geom.Rect;
const Font = canvas_mod.Font;
const Theme = theme_mod.Theme;

/// The two faces an app draws with, borrowed from the context. A pointer stays valid for the whole run,
/// including across `Context.setFontSize`, which changes the face in place.
pub const Fonts = struct { sans: *Font, mono: *Font };

/// Which of the context's two faces to name, for `setFontSize`.
pub const FontRole = enum { sans, mono };

/// Draw timing and CPU use for the last frames.
pub const Stats = struct { draw_ms: f64, draw_p99_ms: f64, cpu_percent: f64 };

const draw_ring = 256;

/// Loop bookkeeping: pacing requests and timing. Not for apps.
pub const LoopState = struct {
    animating: bool = false,
    deadline: ?f64 = null,
    draw_ns: [draw_ring]u64 = @splat(0),
    draws: u64 = 0,
    cpu_percent: f64 = 0,
    cpu_at: f64 = 0,
    cpu_secs: f64 = 0,
    ime_on: bool = false,
};

/// The window system objects behind the context. Not for apps.
pub const Sys = struct {
    win: *window.Window,
    surface: *gpu.Surface,
    canvas: *canvas_mod.Canvas,
    sans: *Font,
    mono: *Font,
    /// Scratch for handing text to the platform, which wants a NUL terminator.
    text_buf: std.ArrayList(u8) = .empty,
    /// Windows asked for and not yet made, and windows asked to close; the loop acts on both after the turn.
    opens: std.ArrayList(PendingOpen) = .empty,
    /// The first `ncloses` entries are the windows to close at the end of this turn.
    closes: [max_pending_closes]WindowId = undefined,
    ncloses: usize = 0,
    /// Set by `keepOpen` while the app handles `Input.close`.
    keep_open: bool = false,
    next_window: u16 = 1,
    /// Windows that exist now, the main one included (kept by the loop).
    live_windows: u8 = 1,
    max_windows: u8 = 1,
    /// Where the windows and the pointer are on the screen; filled by the loop at the start of a turn that
    /// follows one in which the app called `trackScreen`.
    screen: Screen = .{},
    track_screen: bool = false,
    /// Set by `requestRedrawAll`; the loop turns it into a draw of every window on its next turn.
    redraw_all: bool = false,
};

/// The windows' places on the screen and the pointer, where the system tells them (X11, Windows).
pub const Screen = struct {
    /// Whether the rest means anything.
    known: bool = false,
    pointer: geom.Point = .{ .x = 0, .y = 0 },
    ids: [8]?WindowId = @splat(null),
    rects: [8]Rect = @splat(.{ .x = 0, .y = 0, .w = 0, .h = 0 }),

    /// The window's client area on the screen.
    pub fn rectOf(s: *const Screen, id: WindowId) ?Rect {
        if (!s.known) return null;
        for (s.ids, 0..) |m, i| if (m == id) return s.rects[i];
        return null;
    }
};

/// A window `openWindow` asked for, queued until the next turn.
pub const PendingOpen = struct { id: WindowId, title: [:0]u8, width: c_int, height: c_int };

/// The object handed to `input` and `update`: the window state an app reads and the operations it may
/// ask for.
pub const Context = struct {
    /// The process allocator, for anything the app allocates.
    gpa: std.mem.Allocator,
    /// The active theme.
    theme: Theme,

    // ---- this frame ----
    /// The window being served: `input`, `update` and `draw` run once per window, and everything below
    /// that is about "the window" (pointer, size, focus, cursor) is this one's while it is.
    window: WindowId = .main,
    pointer: pointer_mod.Pointer = .{},
    /// The modifier keys as of the last key or click event.
    mods: keys.Mods = .{},
    /// Wheel movement summed over the frame.
    scroll: struct { x: f32 = 0, y: f32 = 0 } = .{},
    /// Device pixels per logical pixel.
    scale: f32 = 1,
    /// The window size in logical pixels.
    width: f32 = 0,
    height: f32 = 0,
    /// The frame number, from 0.
    index: u64 = 0,
    /// Seconds on the monotonic clock at the start of the frame.
    now: f64 = 0,
    /// The frame will be drawn (something changed); `update` runs on every frame either way.
    redraw: bool = false,
    /// See `setHoverStatic`.
    hover_static: bool = false,
    /// The window has keyboard focus.
    has_focus: bool = true,

    // ---- set by the app during the frame ----
    /// The cursor shape asked for this frame (`setCursor`); reset to the arrow after every draw.
    cursor: keys.Cursor = .default,
    /// Set by `quit`; the loop ends after the frame.
    quit_requested: bool = false,
    /// Where the title bar comes from now (`setFrameMode`).
    frame_mode: FrameMode,

    /// The window system objects behind the context.
    /// @internal
    sys: Sys,
    /// Pacing requests and timing.
    /// @internal
    loop: LoopState = .{},

    // ---- window ----

    /// The whole window, in logical pixels. With the app's own title bar (`chrome`), cut the bar off the
    /// top of this.
    pub fn body(self: *const Context) Rect {
        return .{ .x = 0, .y = 0, .w = self.width, .h = self.height };
    }

    /// Asks the loop to look at where the windows and the pointer are on the screen at the start of the
    /// next turn (`screen`). Call it every turn it is needed: a drag that may end over another window.
    /// Costs a round trip per window to the window system, so not otherwise.
    pub fn trackScreen(self: *Context) void {
        self.sys.track_screen = true;
    }

    /// The windows' places on the screen and the pointer as of the start of this turn; null when
    /// `trackScreen` was not called in the turn before, or the window system gives no global coordinates
    /// (Wayland).
    pub fn screen(self: *const Context) ?*const Screen {
        return if (self.sys.screen.known) &self.sys.screen else null;
    }

    /// Opens another window on this run. It shares the fonts and the renderer, appears at the end of this
    /// turn and is served from the next one. Its id is valid at once; if the system cannot make the
    /// window, it never appears. `error.TooManyWindows` past the limit (8, counting windows asked for and
    /// not yet made).
    pub fn openWindow(self: *Context, opts: WindowOptions) !WindowId {
        const sys = &self.sys;
        // a window closed this turn is gone before the opens are made, so it leaves room for one
        if (sys.live_windows + sys.opens.items.len -| sys.ncloses >= sys.max_windows) {
            return error.TooManyWindows;
        }
        const title = try self.gpa.allocSentinel(u8, opts.title.len, 0);
        @memcpy(title, opts.title);
        errdefer self.gpa.free(title);
        const id: WindowId = @fromBackingInt(@intCast(sys.next_window));
        try sys.opens.append(self.gpa, .{
            .id = id,
            .title = title,
            .width = opts.width,
            .height = opts.height,
        });
        sys.next_window += 1;
        return id;
    }

    /// Closes a window at the end of this turn. Closing the main window ends the run. The window gets no
    /// `Input.close` for this: the app asked.
    pub fn closeWindow(self: *Context, id: WindowId) void {
        if (id == .main) return self.quit();
        const sys = &self.sys;
        for (sys.closes[0..sys.ncloses]) |pending| {
            if (pending == id) return; // a window is closed once per turn
        }
        // Sixteen distinct windows closed in one turn cannot happen: the engine allows at most 8 live
        // windows.
        if (sys.ncloses == max_pending_closes) return;
        sys.closes[sys.ncloses] = id;
        sys.ncloses += 1;
    }

    /// Refuses the user's closing of this window: call it while handling `Input.close`. The window stays,
    /// and so does the run, whatever `Config.close` says; the app should say why. It does nothing when the
    /// system connection is gone (there is nothing to keep open), and `closeWindow` and `quit` are not
    /// refused by it.
    pub fn keepOpen(self: *Context) void {
        self.sys.keep_open = true;
    }

    /// Asks the loop to end after this frame; closing the main window does the same.
    pub fn quit(self: *Context) void {
        self.quit_requested = true;
    }

    /// Which window system this run uses.
    pub fn platform(self: *const Context) Platform {
        return self.sys.win.platform();
    }

    /// Where the title bar comes from now: the app (`custom`) or the desktop (`system`).
    pub fn frameMode(self: *const Context) FrameMode {
        return self.frame_mode;
    }

    /// Switches between the app's own title bar and the system's, at run time.
    pub fn setFrameMode(self: *Context, mode: FrameMode) void {
        const mode_now = config.resolveFrame(switch (mode) {
            .custom => .custom,
            .system => .system,
            .none => .none,
        }, self.frameCaps());
        if (mode_now == self.frame_mode) return;
        self.frame_mode = mode_now;
        self.sys.win.setDecorations(mode_now == .system);
        if (mode_now != .custom) {
            self.sys.win.setRegions(&.{});
            self.sys.win.setCursor(.default);
        }
    }

    /// What the window system can do about the frame: whether the desktop draws one (`system` shows a bar
    /// only then) and whether a window can run without it. For an app that wants to say so, or to offer
    /// `custom` where `system` would show nothing.
    pub fn frameCaps(self: *const Context) config.FrameCaps {
        return self.sys.win.frameCaps();
    }

    /// The text of the window's own title (what the task bar shows). An app-drawn title bar draws its own
    /// string.
    pub fn setTitle(self: *Context, s: []const u8) void {
        const z = self.terminated(s) orelse return;
        self.sys.win.setTitle(z);
    }

    /// Turns waiting for the display's refresh on or off, where the backend can.
    pub fn setVsync(self: *Context, on: bool) void {
        self.sys.win.setVsync(on);
    }

    /// What is drawing, for an about box or a bug report: `gl · OpenGL · Mesa ...`.
    pub fn describe(self: *const Context, buf: []u8) []const u8 {
        return self.sys.surface.describe(buf);
    }

    /// Draw timing and CPU use over the last frames, for a status display.
    pub fn stats(self: *const Context) Stats {
        const l = &self.loop;
        const n: usize = @intCast(@min(l.draws, draw_ring));
        if (n == 0) return .{ .draw_ms = 0, .draw_p99_ms = 0, .cpu_percent = l.cpu_percent };
        var sorted: [draw_ring]u64 = undefined;
        @memcpy(sorted[0..n], l.draw_ns[0..n]);
        std.mem.sort(u64, sorted[0..n], {}, std.sort.asc(u64));
        var sum: u64 = 0;
        for (sorted[0..n]) |v| sum += v;
        const p99 = sorted[@min(n - 1, n * 99 / 100)];
        return .{
            .draw_ms = @as(f64, @floatFromInt(sum / n)) / 1e6,
            .draw_p99_ms = @as(f64, @floatFromInt(p99)) / 1e6,
            .cpu_percent = l.cpu_percent,
        };
    }

    // ---- window controls, for an app-drawn title bar (chrome.zig) ----

    /// Whether the window is maximized.
    pub fn isMaximized(self: *Context) bool {
        return self.sys.win.isMaximized();
    }

    /// Asks the window system to minimize the window.
    pub fn minimize(self: *Context) void {
        self.sys.win.minimize();
    }

    /// Asks the window system to maximize the window.
    pub fn maximize(self: *Context) void {
        self.sys.win.maximize();
    }

    /// Asks the window system to restore the window from minimized or maximized.
    pub fn restore(self: *Context) void {
        self.sys.win.restore();
    }

    /// The parts of a frameless window: what the system does when a press starts there (move, resize,
    /// buttons). How many times the window's regions were replaced (by anyone, `setFrameMode` included):
    /// an app that keeps its own copy of what it listed compares this to know whether the window still has
    /// it.
    pub fn regionsVersion(self: *const Context) u32 {
        return self.sys.win.regions_version;
    }

    pub fn setRegions(self: *Context, list: []const Region) void {
        self.sys.win.setRegions(list);
    }

    /// The resize cursor the window's edge calls for at `(x, y)`, or `.default` away from the edge.
    pub fn edgeCursor(self: *const Context, x: f32, y: f32) keys.Cursor {
        return event.cursorForHit(self.sys.win.hitAt(x, y));
    }

    // ---- fonts ----

    /// The faces to draw with. They change only through `setFontSize`.
    pub fn fonts(self: *const Context) Fonts {
        return .{ .sans = self.sys.sans, .mono = self.sys.mono };
    }

    /// Loads another face for the app's own use (a title, a badge, a status line): the installed font that
    /// best matches `family`, at `px` logical pixels. It shares the glyph cache with the context's faces and
    /// lives until `unloadFont` or the end of the run; its size can be changed in place with
    /// `Font.setSize`. Fails with `error.FontNotFound` where there is no family lookup (Windows, today).
    pub fn loadSystemFont(self: *Context, family: [:0]const u8, bold: bool, italic: bool, px: f32) !*Font {
        return self.sys.canvas.loadSystemFont(family, bold, italic, px);
    }

    /// Frees a face from `loadSystemFont`.
    pub fn unloadFont(self: *Context, font: *Font) void {
        self.sys.canvas.unloadFont(font);
    }

    /// Reloads a face at a new size, in place: pointers from `fonts()` stay valid. Fails (and changes
    /// nothing) if the face cannot be reloaded.
    pub fn setFontSize(self: *Context, role: FontRole, px: f32) !void {
        const f = switch (role) {
            .sans => self.sys.sans,
            .mono => self.sys.mono,
        };
        try f.setSize(px);
    }

    // ---- pacing ----

    /// Draw at ~60 Hz instead of blocking while idle.
    pub fn setAnimating(self: *Context, on: bool) void {
        self.loop.animating = on;
    }

    /// Wake the loop once, `seconds` from now: the next frame runs even with no input. An earlier pending
    /// request wins.
    pub fn wakeAfter(self: *Context, seconds: f64) void {
        const at = self.now + @max(0, seconds);
        if (self.loop.deadline == null or at < self.loop.deadline.?) self.loop.deadline = at;
    }

    /// Says that the pointer moving this frame changes nothing the app draws: when pointer motion is the
    /// only reason this frame would draw, it does not (the cursor shape still follows). Call it from
    /// `update`, every frame it is true: it is forgotten at the start of each one. An app with hover
    /// effects calls it only while the pointer is somewhere they cannot be.
    pub fn setHoverStatic(self: *Context, on: bool) void {
        self.hover_static = on;
    }

    /// Ask for a draw this frame even if no input arrived (a drag preview that follows the pointer, say).
    pub fn requestRedraw(self: *Context) void {
        self.redraw = true;
    }

    /// Like `requestRedraw`, for every window: this one now, the others on the next turn (a window already
    /// served this turn has drawn). For a change made to one window's state while another's input was
    /// being handled (a pane dragged over a window it is not in).
    pub fn requestRedrawAll(self: *Context) void {
        self.redraw = true;
        self.sys.redraw_all = true;
    }

    /// How many descriptors `setWatchFds` takes; the ones past it are not watched (an app that could need
    /// more checks this at compile time).
    pub const max_watch_fds: usize = 128;

    /// Extra descriptors a blocked wait also wakes for (POSIX: child output, sockets). Replaces the set.
    pub fn setWatchFds(self: *Context, fds: []const i32) void {
        self.sys.win.setWatchFds(fds);
    }

    // ---- pointer ----

    /// The cursor shape for this frame; anything not set is the arrow.
    pub fn setCursor(self: *Context, shape: keys.Cursor) void {
        self.cursor = shape;
    }

    // ---- clipboard and input method ----
    // Text goes in as an ordinary slice; the platform copy it needs is made here.

    /// The clipboard's text, borrowed and valid until the next clipboard call, or null when it holds no text.
    pub fn clipboard(self: *Context) ?[]const u8 {
        return self.sys.win.clipboard();
    }

    /// Sets the clipboard to `text`; the context copies it into the platform's form.
    pub fn setClipboard(self: *Context, text: []const u8) void {
        const z = self.terminated(text) orelse return;
        self.sys.win.setClipboard(z);
    }

    /// The selection other programs paste with a middle click (Linux; elsewhere nothing).
    pub fn primary(self: *Context) ?[]const u8 {
        return self.sys.win.primary();
    }

    /// Sets the primary selection (what a Linux middle click pastes) to `text`; elsewhere it does nothing.
    pub fn setPrimary(self: *Context, text: []const u8) void {
        const z = self.terminated(text) orelse return;
        self.sys.win.setPrimary(z);
    }

    /// The input method's composition in progress (valid for this frame), or null.
    pub fn preedit(self: *Context) ?[]const u8 {
        const p = self.sys.win.preedit() orelse return null;
        return p.text;
    }

    /// Whether text is being typed (the input method is on).
    pub fn setImeActive(self: *Context, on: bool) void {
        if (on != self.loop.ime_on) self.sys.win.setImeEnabled(on);
        self.loop.ime_on = on;
    }

    /// Where the caret is, for the input method's candidate window.
    pub fn setImeRect(self: *Context, r: Rect) void {
        if (self.loop.ime_on) self.sys.win.setImeRect(r.x, r.y, r.w, r.h);
    }

    // ---- injection: input as if the user did it (scripts, tests); arrives with the next frame ----

    /// Queues committed text as if the user typed it; it arrives with the next frame.
    pub fn injectText(self: *Context, utf8: []const u8) void {
        self.sys.win.injectText(utf8);
    }

    /// Queues an input-method composition as if it were being typed; it arrives with the next frame.
    pub fn injectPreedit(self: *Context, utf8: []const u8) void {
        self.sys.win.injectPreedit(utf8, @intCast(utf8.len));
    }

    /// Queues a key press, repeat or release as if the user did it; it arrives with the next frame.
    pub fn injectKey(self: *Context, key: keys.Key, mods: keys.Mods, action: keys.Action) void {
        self.sys.win.injectKey(key, mods, action);
    }

    /// Queues a pointer move to `(x, y)`; it arrives with the next frame.
    pub fn injectMove(self: *Context, x: f64, y: f64) void {
        self.sys.win.injectMove(x, y);
    }

    /// Queues a mouse button going down or up; it arrives with the next frame.
    pub fn injectButton(self: *Context, button: keys.MouseButton, down: bool) void {
        self.sys.win.injectButton(button, down);
    }

    /// Queues wheel movement; it arrives with the next frame.
    pub fn injectScroll(self: *Context, x: f32, y: f32) void {
        self.sys.win.injectEvent(.{ .scroll = .{ .x = x, .y = y } });
    }

    /// Queues a gain or loss of keyboard focus; it arrives with the next frame.
    pub fn injectFocus(self: *Context, focused: bool) void {
        self.sys.win.injectEvent(.{ .focus = focused });
    }

    /// `text` with a NUL after it, in a buffer the context keeps; null if that cannot be allocated.
    fn terminated(self: *Context, text: []const u8) ?[:0]const u8 {
        const buf = &self.sys.text_buf;
        buf.clearRetainingCapacity();
        buf.appendSlice(self.gpa, text) catch return null;
        buf.append(self.gpa, 0) catch return null;
        return buf.items[0..text.len :0];
    }
};

/// What `draw` receives: data about the frame. It has no drawing methods (those are on `Canvas`, which
/// `draw` gets beside it) and no way to change the window (that is `Context`, which `draw` does not get).
pub const Frame = struct {
    /// The window being drawn.
    window: WindowId,
    /// The whole window in logical pixels.
    body: Rect,
    theme: Theme,
    fonts: Fonts,
    /// A copy of this frame's pointer: enough to hover, not enough to change anything.
    pointer: pointer_mod.Pointer,
};

test "the watch limit an app is told is the one the platform windows keep" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    try std.testing.expectEqual(Context.max_watch_fds, @import("../platform/watchfds.zig").max);
}
