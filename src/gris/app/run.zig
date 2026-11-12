//! The window loop. `run` makes the window, the GPU surface and the canvas, loads the fonts, and drives the
//! app: it waits for something to happen, hands the app its input, and draws when something changed. The app
//! is a struct of handlers:
//!
//!     // optional: each event, in order
//!     pub fn input(app: *App, cx: *Context, ev: Input) void
//!     // optional: every frame, after the events
//!     pub fn update(app: *App, cx: *Context) void
//!     // required: paint the state
//!     pub fn draw(app: *const App, g: *const Frame, c: *Canvas) void
//!
//! `update` runs on every frame (`cx.redraw` says whether `draw` follows). `draw` takes `*const App`: it
//! can only paint what `update` and `input` decided, so nothing is changed behind the frame's back.
//!
//! Pacing: the loop is event-driven. An idle app blocks until input, a resize, a timer or a wake; pointer
//! motion alone draws at most 60 times a second, and the last move is never lost (the loop sleeps exactly
//! until the next allowed draw). An animation asks for ~60 Hz with `setAnimating`; a one-shot wake is
//! `wakeAfter`.
//!
//! Windows: an app can have several (`Context.openWindow`, `closeWindow`; `WindowId`). They share one GL
//! context, one renderer and the fonts, on one thread. `input`, `update` and `draw` run once per window,
//! and while one is served the context's window fields (`pointer`, `width`, `scale`, `has_focus`, `cursor`
//! ...) and `cx.window` are that window's; between steps the context is bound to the main window. Work that
//! belongs to the app rather than to a window (a timer, a model update) goes under
//! `if (cx.window == .main)`. The user closing a window sends `Input.close` to it before it goes;
//! `Config.close` says whether closing a secondary window ends the run (`any`) or not (`main`, the
//! default). Closing the main window always ends the run. Animation and timers redraw every window; a
//! resize or an expose redraws only its own. Up to 8 windows. X11 and Wayland only for now.
//!
//! `Engine` is the loop made of parts: `run` is `Engine.create`, `while (engine.step(App, &app)) {}`,
//! `destroy`. A test drives the same code with `Engine.stepping` and injects input through the context.
const std = @import("std");
const builtin = @import("builtin");
const window = @import("../platform/window.zig");
const event = @import("../platform/event.zig");
const time = @import("../platform/time.zig");
const gpu = @import("../render/gpu.zig");
const canvas_mod = @import("../render/paint/canvas.zig");
const pointer_mod = @import("../input/pointer.zig");
const keys_mod = @import("../input/keys.zig");
const context = @import("context.zig");
const config = @import("config.zig");
const debug = @import("debug.zig");

/// What `run` needs before it starts.
pub const Config = config.Config;
/// What `input` and `update` receive to read window state and ask for changes.
pub const Context = context.Context;
/// What `draw` receives: read-only frame data.
pub const Frame = context.Frame;
/// Identifies one window in a run.
pub const WindowId = context.WindowId;
/// The 2D canvas `draw` paints on.
pub const Canvas = canvas_mod.Canvas;
/// One input event handed to the app.
pub const Input = pointer_mod.Input;

const anim_period: f64 = 1.0 / 60.0;
const capped_period: f64 = 1.0 / 120.0;
/// Pointer motion alone draws at most this often.
const pointer_period: f64 = 1.0 / 60.0;

const max_windows = 8;

/// A window of the run, seen from the engine. The engine serves a list of windows
/// that share one GL context, one canvas and one set of fonts; everything a `Context` says about "the
/// window" (pointer, size, focus ...) is kept here per window and bound into the context while that window
/// is served.
const WinState = struct {
    id: WindowId,
    win: *window.Window,
    pointer: pointer_mod.Pointer = .{},
    mods: keys_mod.Mods = .{},
    scroll: struct { x: f32 = 0, y: f32 = 0 } = .{},
    scale: f32 = 1,
    width: f32 = 0,
    height: f32 = 0,
    has_focus: bool = true,
    cursor: keys_mod.Cursor = .default,
    /// The shape the window system was last told, so a turn that does not draw tells it only when it changes.
    applied_cursor: keys_mod.Cursor = .default,
    frame_mode: config.FrameMode,
    ime_on: bool = false,
    /// Whole-window opacity, kept here because the surface (shared) holds only the value of the window being
    /// drawn.
    opacity: f32 = 1,
    /// Frames served to this window; 0 means it has not been drawn yet.
    frames: u64 = 0,
    last_draw: f64 = -1e9,
    pointer_pending: bool = false,
    last_size: window.Size = .{ .w = 0, .h = 0 },
    fb: window.Size = .{ .w = 0, .h = 0 },
    /// This turn: the window system asked for a repaint, the size changed.
    exposed: bool = false,
    resized: bool = false,
    redraw: bool = false,
};

/// @hide-fields
pub const Engine = struct {
    gpa: std.mem.Allocator,
    cx: Context,
    max_frames: ?u64,
    /// A test drives the loop: never block waiting for events, draw every step.
    stepping: bool,
    frame: u64 = 0,
    /// `requestRedrawAll` was called last turn: every window draws this one.
    redraw_next: bool = false,
    /// The windows, the first of which is the main one (the run ends with it). They share the surface, the
    /// canvas and the fonts of the context.
    wins: [max_windows]?*WinState = @splat(null),
    close_policy: config.ClosePolicy,
    /// When the next animation frame is due. Wakes in between (a swap's completion on X11 wakes the loop
    /// too) do not draw: an animating run is paced by this clock, not by whatever wakes it.
    anim_next: f64 = 0,
    /// True while a turn serves the windows: a paint hook that fires then (a size change the app itself
    /// caused) is ignored.
    serving: bool = false,
    /// The app a paint hook draws (Windows: the system's resize and move loops call it); set by `run`.
    paint_app: ?*anyopaque = null,
    /// What a window opened later is made like.
    headless: bool,
    linux_backend: config.LinuxBackend,
    scale_override: f32,
    opacity: f32,
    /// The main window's framebuffer size (what a screenshot and `readPixels` read).
    fb: window.Size = .{ .w = 0, .h = 0 },

    /// How an engine is driven.
    pub const Options = struct {
        /// Drive the loop one `step` at a time from the caller, with no waiting. For tests.
        stepping: bool = false,
    };

    /// Makes the window, the surface and the canvas, and loads the fonts. Heap-allocated: the context points
    /// into it.
    pub fn create(gpa: std.mem.Allocator, cfg_in: Config, opts: Options) !*Engine {
        var cfg = cfg_in;
        debug.apply(&cfg);
        const e = try gpa.create(Engine);
        errdefer gpa.destroy(e);

        const win = try window.Window.create(gpa, .{
            .title = cfg.title,
            .app_id = cfg.app_id,
            .width = cfg.width,
            .height = cfg.height,
            // `auto` is settled below, when the window can say what it offers
            .decorated = cfg.frame == .system or cfg.frame == .auto,
            .headless = cfg.headless,
            .vsync = cfg.vsync,
            .linux_backend = cfg.linux_backend,
            .scale_override = cfg.scale_override,
            .opacity = cfg.opacity,
        });
        errdefer win.destroy();
        const frame = config.resolveFrame(cfg.frame, win.frameCaps());
        if (cfg.frame == .auto and frame != .system) win.setDecorations(false);
        win.poll(); // the size the system actually gave
        const fb = win.framebufferSize();
        const surf = try gpu.Surface.create(gpa, win.native(), fb.w, fb.h);
        errdefer surf.destroy();
        if (cfg.screenshot != null) surf.setCapture(true);
        const cv = try Canvas.create(gpa, surf);
        errdefer cv.destroy();
        const sans = try loadSpec(cv, cfg.sans, "sans-serif");
        const mono = try loadSpec(cv, cfg.mono, "monospace");
        const main = try gpa.create(WinState);
        errdefer gpa.destroy(main);
        main.* = .{ .id = .main, .win = win, .frame_mode = frame, .fb = fb };

        e.* = .{
            .gpa = gpa,
            .max_frames = cfg.max_frames,
            .stepping = opts.stepping,
            .fb = fb,
            .headless = cfg.headless,
            .close_policy = cfg.close,
            .linux_backend = cfg.linux_backend,
            .scale_override = cfg.scale_override,
            .opacity = cfg.opacity,
            .cx = .{
                .gpa = gpa,
                .theme = cfg.theme,
                .frame_mode = frame,
                .sys = .{ .win = win, .surface = surf, .canvas = cv, .sans = sans, .mono = mono },
            },
        };
        e.wins[0] = main;
        e.cx.sys.max_windows = max_windows;
        e.cx.loop.cpu_at = time.seconds();
        e.cx.loop.cpu_secs = cpuSeconds();
        return e;
    }

    /// Tears down every window, then the canvas, the surface and the fonts; the engine must not be used
    /// after.
    pub fn destroy(e: *Engine) void {
        const gpa = e.gpa;
        // Secondary windows first, then the main one last: the GL context belongs to the connection and
        // the canvas and surface are torn down with a live window current.
        var k: usize = e.wins.len;
        while (k > 1) {
            k -= 1;
            if (e.wins[k]) |st| e.dropWindow(st);
        }
        const main = e.wins[0].?;
        main.win.makeCurrent();
        e.cx.sys.text_buf.deinit(gpa);
        for (e.cx.sys.opens.items) |o| gpa.free(o.title);
        e.cx.sys.opens.deinit(gpa);
        e.cx.sys.canvas.destroy();
        e.cx.sys.surface.destroy();
        e.dropWindow(main);
        gpa.destroy(e);
    }

    // ---- windows ----

    /// Opens another window on the same run, now. It shares the context, the canvas and the fonts; it is
    /// served from the next step on. (An app asks with `Context.openWindow`, which is carried out at the end
    /// of the turn.)
    /// @internal
    pub fn openWindow(e: *Engine, title: [:0]const u8, width: c_int, height: c_int) !WindowId {
        const id: WindowId = @fromBackingInt(@intCast(e.cx.sys.next_window));
        try e.openWindowAs(id, title, width, height);
        e.cx.sys.next_window += 1;
        return id;
    }

    fn openWindowAs(e: *Engine, id: WindowId, title: [:0]const u8, width: c_int, height: c_int) !void {
        const slot: *?*WinState = for (&e.wins) |*m| {
            if (m.* == null) break m;
        } else return error.TooManyWindows;
        const main = e.wins[0].?;
        // creating a window makes it current, and destroying it leaves none: on failure, main is current again
        errdefer main.win.makeCurrent();
        const win = try window.Window.create(e.gpa, .{
            .title = title,
            .width = width,
            .height = height,
            .decorated = main.frame_mode == .system,
            .headless = e.headless,
            .vsync = false, // a window that waits for its own refresh would stall the others
            .linux_backend = e.linux_backend,
            .scale_override = e.scale_override,
            .opacity = e.opacity,
        });
        errdefer win.destroy();
        win.poll();
        const st = try e.gpa.create(WinState);
        st.* = .{ .id = id, .win = win, .frame_mode = main.frame_mode, .fb = win.framebufferSize() };
        slot.* = st;
        e.cx.sys.live_windows += 1;
        main.win.makeCurrent(); // creating a window left the new one current
    }

    /// Closes a window other than the main one, now (not from inside a handler).
    /// @internal
    pub fn closeWindow(e: *Engine, id: WindowId) void {
        for (e.wins[1..]) |m| if (m) |st| if (st.id == id) {
            e.dropWindow(st);
            return;
        };
    }

    /// What the app asked for during the turn: windows to open and to close.
    fn applyRequests(e: *Engine) void {
        const sys = &e.cx.sys;
        // closes first, so a layout that replaces the windows never has more than the limit alive at once
        for (sys.closes[0..sys.ncloses]) |id| e.closeWindow(id);
        for (sys.opens.items) |o| {
            const closed_too = for (sys.closes[0..sys.ncloses]) |id| {
                if (id == o.id) break true;
            } else false;
            if (!closed_too) {
                e.openWindowAs(o.id, o.title, o.width, o.height) catch |err| {
                    std.log.warn("gris: cannot open window: {s}", .{@errorName(err)});
                };
            }
            e.gpa.free(o.title);
        }
        sys.opens.clearRetainingCapacity();
        sys.ncloses = 0;
    }

    /// @internal
    pub fn windowCount(e: *const Engine) usize {
        var n: usize = 0;
        for (e.wins) |m| n += @intFromBool(m != null);
        return n;
    }

    fn dropWindow(e: *Engine, st: *WinState) void {
        for (&e.wins) |*m| if (m.* == st) {
            m.* = null;
        };
        st.win.destroy();
        e.gpa.destroy(st);
        e.cx.sys.live_windows -= 1;
        // destroying a window leaves no context bound, and the run context still points at it
        if (e.wins[0]) |main| {
            main.win.makeCurrent();
            e.load(main);
        }
    }

    // ---- one turn ----

    /// Waits once for the connection (any window's input wakes it), then takes every window's share.
    fn pollAll(e: *Engine, block: bool, timeout: ?f64) void {
        var injected = false;
        for (e.wins) |m| if (m) |st| {
            if (st.win.inj.len > 0) injected = true;
        };
        var first = true;
        for (e.wins) |m| if (m) |st| {
            if (block and first and !injected) {
                if (timeout) |t| st.win.waitTimeout(t) else st.win.wait();
            } else st.win.poll();
            first = false;
        };
    }

    /// Looks at where the windows and the pointer are on the screen, when the last turn asked
    /// (`Context.trackScreen`).
    fn refreshScreen(e: *Engine) void {
        const sys = &e.cx.sys;
        const wanted = sys.track_screen;
        sys.track_screen = false;
        sys.screen.known = false;
        if (!wanted) return;
        const pointer = e.wins[0].?.win.pointerOnScreen() orelse return; // no global coordinates here
        sys.screen.pointer = .{ .x = @floatFromInt(pointer.x), .y = @floatFromInt(pointer.y) };
        sys.screen.ids = @splat(null);
        for (e.wins, 0..) |m, i| if (m) |st| {
            const at = st.win.position();
            const sz = st.win.size();
            sys.screen.ids[i] = st.id;
            sys.screen.rects[i] = .{
                .x = @floatFromInt(at.x),
                .y = @floatFromInt(at.y),
                .w = @floatFromInt(sz.w),
                .h = @floatFromInt(sz.h),
            };
        };
        sys.screen.known = true;
    }

    /// What the window system said for this window: its size and scale, the pointer, the buttons and the
    /// scroll, the events as typed input. Returns whether any input arrived.
    fn gather(e: *Engine, st: *WinState, now: f64) bool {
        const win = st.win;
        st.fb = win.framebufferSize();
        st.resized = st.fb.w != st.last_size.w or st.fb.h != st.last_size.h;
        st.last_size = st.fb;
        const wsz = win.size();
        st.scale = if (wsz.w > 0) @as(f32, @floatFromInt(st.fb.w)) / @as(f32, @floatFromInt(wsz.w)) else 1;
        st.width = @floatFromInt(wsz.w);
        st.height = @floatFromInt(wsz.h);

        const mp = win.mousePos();
        st.pointer.beginFrame();
        st.pointer.moveTo(@floatCast(mp.x), @floatCast(mp.y));
        st.scroll = .{};
        var any_input = false;
        const evs = win.events();
        const times = win.eventTimes();
        for (evs, 0..) |ev, i| {
            const in = inputFrom(ev) orelse continue;
            any_input = true;
            switch (in) {
                .button => |b| st.pointer.applyButton(
                    b.button,
                    b.pressed,
                    b.x,
                    b.y,
                    if (i < times.len) times[i] else now,
                ),
                .scroll => |s| {
                    st.scroll.x += s.x;
                    st.scroll.y += s.y;
                },
                else => {},
            }
        }
        st.exposed = win.takeRefreshRequested();
        if (st == e.wins[0].?) e.fb = st.fb;
        return any_input;
    }

    /// Binds a window's state into the context: from here on "the window" of `cx` is this one.
    fn load(e: *Engine, st: *WinState) void {
        const cx = &e.cx;
        cx.sys.win = st.win;
        cx.window = st.id;
        cx.pointer = st.pointer;
        cx.mods = st.mods;
        cx.scroll = .{ .x = st.scroll.x, .y = st.scroll.y };
        cx.scale = st.scale;
        cx.width = st.width;
        cx.height = st.height;
        cx.has_focus = st.has_focus;
        cx.cursor = st.cursor;
        cx.frame_mode = st.frame_mode;
        cx.loop.ime_on = st.ime_on;
    }

    /// Takes back what the handlers changed.
    fn store(e: *Engine, st: *WinState) void {
        const cx = &e.cx;
        st.pointer = cx.pointer;
        st.mods = cx.mods;
        st.has_focus = cx.has_focus;
        st.cursor = cx.cursor;
        st.frame_mode = cx.frame_mode;
        st.ime_on = cx.loop.ime_on;
        st.redraw = cx.redraw;
    }

    /// One turn of the loop: wait (unless stepping), gather the frame's input, run the handlers, draw if
    /// needed. False when the app asked to quit, the main window was closed, or the frame limit was reached.
    pub fn step(e: *Engine, comptime App: type, app: *App) bool {
        checkHandlers(App);
        const cx = &e.cx;
        if (cx.quit_requested) return false;
        if (e.max_frames) |m| if (e.frame >= m) return false;

        // ---- wait for something to do ----
        if (e.stepping or e.frame == 0) {
            e.pollAll(false, null);
        } else {
            const now = time.seconds();
            var timeout: ?f64 = null;
            if (cx.loop.animating) timeout = @max(0, e.anim_next - now);
            if (e.max_frames != null) timeout = capped_period;
            if (cx.loop.deadline) |d| timeout = @min(timeout orelse std.math.inf(f64), @max(0, d - now));
            for (e.wins) |m| if (m) |st| if (st.pointer_pending) {
                timeout = @min(
                    timeout orelse std.math.inf(f64),
                    @max(0, st.last_draw + pointer_period - now),
                );
            };
            if (e.redraw_next) timeout = 0;
            e.pollAll(true, timeout);
        }
        // a window the user closed is told, then goes; the main one (or any, by policy) ending the run
        var ending = false;
        for (e.wins) |m| if (m) |st| if (st.win.shouldClose()) {
            e.load(st);
            cx.sys.keep_open = false;
            if (@hasDecl(App, "input")) App.input(app, cx, .close);
            const kept = cx.sys.keep_open and !st.win.connection_lost;
            cx.sys.keep_open = false;
            e.store(st);
            if (kept) {
                // the app refused: it is asked again if the user closes it again
                st.win.close_requested = false;
                continue;
            }
            if (st.id == .main or e.close_policy == .any) ending = true else e.dropWindow(st);
        };
        if (ending) return false;

        // ---- the turn's state ----
        const now = time.seconds();
        cx.index = e.frame;
        cx.now = now;
        const anim_due = cx.loop.animating and now >= e.anim_next;
        if (anim_due) e.anim_next = now + anim_period;
        const timer = if (cx.loop.deadline) |d| now >= d else false;
        if (timer) cx.loop.deadline = null;
        const woke_fd = e.wins[0].?.win.takeWatchWake();
        e.refreshScreen();
        var any_input = false;
        for (e.wins) |m| if (m) |st| {
            if (e.gather(st, now)) any_input = true;
        };

        // ---- each window is served in turn: its events, `update`, and `draw` if it needs one ----
        const scripted = e.max_frames != null or e.stepping;
        const carried = e.redraw_next;
        e.redraw_next = false;
        e.serving = true;
        for (e.wins) |m| {
            if (m) |st| {
                e.serve(
                    App,
                    app,
                    st,
                    now,
                    any_input or timer or woke_fd or anim_due or scripted or carried,
                );
            }
        }
        e.redraw_next = cx.sys.redraw_all;
        cx.sys.redraw_all = false;
        e.frame += 1;
        e.applyRequests();
        e.serving = false;

        // the context ends the turn bound to the main window, which is what a caller sees between steps
        const main = e.wins[0].?;
        e.load(main);
        cx.redraw = main.redraw;
        return true;
    }

    /// Draws every window at its current size, now, outside the loop's own schedule: what a resize or a move
    /// needs on Windows, where the system keeps the thread inside its own loop until the gesture ends.
    fn paintNow(e: *Engine, comptime App: type, app: *App) void {
        if (e.serving) return;
        e.serving = true;
        defer e.serving = false;
        const now = time.seconds();
        e.cx.now = now;
        for (e.wins) |m| if (m) |st| {
            st.win.syncSize();
            _ = e.gather(st, now);
            e.serve(App, app, st, now, true);
        };
        const main = e.wins[0].?;
        e.load(main);
        e.cx.redraw = main.redraw;
    }

    /// Everything one window does in a turn. `forced`: something happened that every window must draw for.
    fn serve(e: *Engine, comptime App: type, app: *App, st: *WinState, now: f64, forced_by_turn: bool) void {
        const cx = &e.cx;
        const cv = cx.sys.canvas;
        const surf = cx.sys.surface;
        const win = st.win;
        e.load(st);
        cx.window = st.id;

        // Everything that must draw now, however busy the mouse is. Pointer motion alone is the one thing
        // that is rate-limited (and owed, not dropped).
        const forced = st.frames == 0 or st.resized or st.exposed or forced_by_turn;
        var redraw = forced;
        // A turn that is only the pointer moving: it draws (rate-limited) unless the app says motion changes
        // nothing it shows.
        const pointer_turn = !forced and cx.pointer.moved;
        if (pointer_turn) {
            redraw = now - st.last_draw >= pointer_period;
            st.pointer_pending = !redraw;
        } else if (!forced and st.pointer_pending and now - st.last_draw >= pointer_period) {
            // a move was rate-limited earlier and nothing has moved since: the draw it was owed is due
            redraw = true;
        }
        // decided after `update`, which may ask for one itself
        cx.redraw = if (pointer_turn) false else redraw;
        cx.hover_static = false;

        // ---- the app ----
        for (win.events()) |ev| {
            const in = inputFrom(ev) orelse continue;
            noteMods(cx, in);
            if (@hasDecl(App, "input")) App.input(app, cx, in);
        }
        if (@hasDecl(App, "update")) App.update(app, cx);
        st.frames += 1;
        if (pointer_turn) {
            if (cx.hover_static) st.pointer_pending = false // nothing is owed: motion shows nothing
            else if (redraw) cx.redraw = true;
        }
        e.store(st);
        if (!cx.redraw) { // `update` may also have asked for one with `requestRedraw`
            // no draw, but the cursor still follows the pointer
            if (cx.cursor != st.applied_cursor) {
                win.setCursor(cx.cursor);
                st.applied_cursor = cx.cursor;
            }
            cx.cursor = .default;
            st.cursor = .default;
            return;
        }
        st.pointer_pending = false;

        // ---- draw ----
        win.makeCurrent();
        if (surf.w != st.fb.w or surf.h != st.fb.h) surf.resize(st.fb.w, st.fb.h);
        surf.opacity = st.opacity;
        win.setCursor(cx.cursor);
        st.applied_cursor = cx.cursor;
        cx.cursor = .default;
        st.cursor = .default;
        const t0 = time.seconds();
        if (cv.begin(cx.scale)) {
            const g: Frame = .{
                .window = st.id,
                .body = cx.body(),
                .theme = cx.theme,
                .fonts = cx.fonts(),
                .pointer = cx.pointer,
            };
            App.draw(app, &g, cv);
            cv.end();
        } else surf.end(); // a zero-sized window still paces on the swap
        st.opacity = surf.opacity;
        const t1 = time.seconds();
        const l = &cx.loop;
        l.draw_ns[@intCast(l.draws % l.draw_ns.len)] = @intFromFloat(@max(0, t1 - t0) * 1e9);
        l.draws += 1;
        st.last_draw = t1;
        if (t1 - l.cpu_at >= 1.0) {
            const cpu = cpuSeconds();
            l.cpu_percent = (cpu - l.cpu_secs) / (t1 - l.cpu_at) * 100;
            l.cpu_secs = cpu;
            l.cpu_at = t1;
        }
    }

    /// The last presented frame as RGBA, top row first. Needs `Config.screenshot` (capture) or a headless
    /// surface.
    pub fn readPixels(e: *Engine, out: []u8) !void {
        try e.cx.sys.surface.readPixels(out);
    }
};

/// Runs `App` in a window until it quits: make an `Engine`, step it until it says stop, optionally write the
/// screenshot. `App` is any struct with these handlers, found by name (a near miss such as `updat` is a
/// compile error):
///
///     // optional: each event, in order
///     pub fn input(app: *App, cx: *Context, ev: Input) void
///     // optional: every frame, after the events
///     pub fn update(app: *App, cx: *Context) void
///     // required: paint the state
///     pub fn draw(app: *const App, g: *const Frame, c: *Canvas) void
///
/// `update` runs on every frame (`cx.redraw` says whether `draw` follows). `draw` takes `*const App`, so it
/// can only paint what `input` and `update` decided.
///
/// With more than one window (`Context.openWindow`) the three handlers run once per window, with the
/// context's window fields and `cx.window` (and `Frame.window`) naming the one being served. App-wide work
/// goes under `if (cx.window == .main)`. The user closing a window sends it `Input.close` first;
/// `Config.close` says whether that ends the run. Closing the main window always does.
pub fn run(comptime App: type, app: *App, init: std.process.Init, cfg: Config) !void {
    const e = try Engine.create(init.gpa, cfg, .{});
    defer e.destroy();
    // Windows runs its own loop while a window is resized or moved: it draws from there (a no-op elsewhere).
    const Hook = struct {
        fn paint(ctx: ?*anyopaque) void {
            const eng: *Engine = @ptrCast(@alignCast(ctx.?));
            eng.paintNow(App, @ptrCast(@alignCast(eng.paint_app.?)));
        }
    };
    e.paint_app = app;
    e.wins[0].?.win.setPaintHook(Hook.paint, e);
    while (e.step(App, app)) {}
    var effective = cfg;
    debug.apply(&effective);
    if (effective.screenshot) |path| writeShot(init, e, path);
}

/// The font a spec names; where that family is not installed, the generic `fallback` family instead
/// (fontconfig does the same on Linux, so there it never gets this far), because a style naming a missing
/// font should not stop the app.
fn loadSpec(cv: *Canvas, spec: config.FontSpec, fallback: [:0]const u8) !*canvas_mod.Font {
    if (spec.file) |f| return cv.loadFont(f, spec.px) catch return error.FontNotFound;
    return cv.loadSystemFont(spec.family, spec.bold, spec.italic, spec.px) catch {
        std.log.warn("font \"{s}\" not found, using \"{s}\"", .{ spec.family, fallback });
        return cv.loadSystemFont(fallback, spec.bold, spec.italic, spec.px) catch return error.FontNotFound;
    };
}

/// The one translation from what the window reports to what an app is handed.
/// `mouse_move`, `mouse_leave`, `resize` and `close` are state the window keeps, not input.
fn inputFrom(e: event.Event) ?Input {
    return switch (e) {
        .key => |k| .{ .key = k },
        .text => |cp| .{ .text = cp },
        .scroll => |s| .{ .scroll = .{ .x = s.x, .y = s.y, .mods = s.mods } },
        .mouse_button => |m| .{
            .button = .{ .button = m.button, .pressed = m.pressed, .x = m.x, .y = m.y, .mods = m.mods },
        },
        .focus => |f| .{ .focus = f },
        .mouse_move, .mouse_leave, .resize, .close => null,
    };
}

fn noteMods(cx: *Context, in: Input) void {
    switch (in) {
        .key => |k| cx.mods = k.mods,
        .button => |b| cx.mods = b.mods,
        .focus => |f| cx.has_focus = f,
        else => {},
    }
}

const handler_names = [_][]const u8{ "input", "update", "draw" };

/// A misspelled handler (`updat`) would compile and never be called. Catch the near misses at compile time.
fn checkHandlers(comptime App: type) void {
    comptime {
        if (!@hasDecl(App, "draw")) @compileError("gris.run: " ++ @typeName(App) ++
            " needs `pub fn draw(app: *const App, g: *const gris.Frame, c: *gris.Canvas) void`");
        for (std.meta.declarations(App)) |name| {
            for (handler_names) |h| {
                if (!std.mem.eql(u8, name, h) and nearMiss(name, h))
                    @compileError("gris.run: `" ++ name ++ "` on " ++ @typeName(App) ++
                        " looks like a misspelling of the handler `" ++ h ++ "`");
            }
        }
    }
}

/// Two names that differ by one inserted, deleted or changed letter.
fn nearMiss(a: []const u8, b: []const u8) bool {
    const long = if (a.len >= b.len) a else b;
    const short = if (a.len >= b.len) b else a;
    if (long.len - short.len > 1 or short.len < 5) return false;
    var i: usize = 0;
    while (i < short.len and long[i] == short[i]) i += 1;
    if (long.len == short.len) return std.mem.eql(u8, long[i + 1 ..], short[i + 1 ..]);
    return std.mem.eql(u8, long[i + 1 ..], short[i..]);
}

const Timespec = extern struct { sec: c_long, nsec: c_long };
extern "c" fn clock_gettime(clk: c_int, ts: *Timespec) c_int;

/// CPU seconds this process has used (0 where there is no cheap way to ask).
fn cpuSeconds() f64 {
    if (builtin.os.tag == .windows) return 0;
    var ts: Timespec = undefined;
    if (clock_gettime(2, &ts) != 0) return 0; // CLOCK_PROCESS_CPUTIME_ID
    return @as(f64, @floatFromInt(ts.sec)) + @as(f64, @floatFromInt(ts.nsec)) * 1e-9;
}

/// The last presented frame as a binary PPM.
fn writeShot(init: std.process.Init, e: *Engine, path: []const u8) void {
    const w: usize = @intCast(@max(e.fb.w, 0));
    const h: usize = @intCast(@max(e.fb.h, 0));
    if (w == 0 or h == 0) return;
    const alloc = std.heap.page_allocator;
    const px = alloc.alloc(u8, w * h * 4) catch return;
    defer alloc.free(px);
    e.readPixels(px) catch |err| {
        std.debug.print("screenshot: readback failed ({s})\n", .{@errorName(err)});
        return;
    };
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    out.print(alloc, "P6\n{d} {d}\n255\n", .{ w, h }) catch return;
    for (0..w * h) |i| out.appendSlice(alloc, px[i * 4 ..][0..3]) catch return;
    const file = std.Io.Dir.cwd().createFile(init.io, path, .{}) catch return;
    defer file.close(init.io);
    file.writeStreamingAll(init.io, out.items) catch {};
}

test "nearMiss finds one-letter slips and nothing else" {
    try std.testing.expect(nearMiss("updat", "update"));
    try std.testing.expect(nearMiss("updete", "update"));
    try std.testing.expect(nearMiss("inputs", "input"));
    // `draw` is required anyway: a typo there is "missing draw"
    try std.testing.expect(!nearMiss("drow", "draw"));
    try std.testing.expect(!nearMiss("layout", "update"));
    try std.testing.expect(!nearMiss("deinit", "input"));
}

test "a stepped headless engine runs an app's handlers and draws" {
    const App = struct {
        updates: u32 = 0,
        draws: u32 = 0,
        pub fn update(app: *@This(), cx: *Context) void {
            _ = cx;
            app.updates += 1;
        }
        pub fn draw(app: *const @This(), g: *const Frame, c: *Canvas) void {
            _ = g;
            c.rect(.{ .x = 0, .y = 0, .w = 10, .h = 10 }, .{ .fill = .{ .r = 255, .g = 255, .b = 255 } });
            @constCast(app).draws += 1; // a test-only escape hatch: draw takes *const
        }
    };
    const e = Engine.create(
        std.testing.allocator,
        .{ .headless = true, .width = 64, .height = 48 },
        .{ .stepping = true },
    ) catch return error.SkipZigTest;
    defer e.destroy();
    var app: App = .{};
    try std.testing.expect(e.step(App, &app));
    try std.testing.expect(e.step(App, &app));
    try std.testing.expectEqual(@as(u32, 2), app.updates);
    try std.testing.expectEqual(@as(u32, 2), app.draws);
    try std.testing.expectEqual(@as(f32, 64), e.cx.width);

    var px: [64 * 48 * 4]u8 = undefined;
    try e.readPixels(&px);
    try std.testing.expectEqual([4]u8{ 255, 255, 255, 255 }, px[(5 * 64 + 5) * 4 ..][0..4].*);
}

test "quit stops the loop and a frame limit ends it" {
    const App = struct {
        pub fn update(_: *@This(), cx: *Context) void {
            if (cx.index == 2) cx.quit();
        }
        pub fn draw(_: *const @This(), _: *const Frame, _: *Canvas) void {}
    };
    const e = Engine.create(
        std.testing.allocator,
        .{ .headless = true, .width = 32, .height = 32 },
        .{ .stepping = true },
    ) catch return error.SkipZigTest;
    defer e.destroy();
    var app: App = .{};
    var n: u32 = 0;
    while (e.step(App, &app)) n += 1;
    try std.testing.expectEqual(@as(u32, 3), n); // frames 0, 1 and 2 ran; the next step sees the quit

    const e2 = Engine.create(
        std.testing.allocator,
        .{ .headless = true, .width = 32, .height = 32, .max_frames = 4 },
        .{ .stepping = true },
    ) catch return error.SkipZigTest;
    defer e2.destroy();
    var app2: App = .{};
    var m: u32 = 0;
    while (e2.step(App, &app2)) m += 1;
    try std.testing.expectEqual(@as(u32, 3), m); // this app quits at frame 2, before the limit of 4
}

test "pointer motion alone draws nothing when the app says it changes nothing, and the cursor still follows" {
    const App = struct {
        draws: u32 = 0,
        updates: u32 = 0,
        static: bool = false,
        ask: bool = false,
        cursor: keys_mod.Cursor = .default,
        pub fn update(app: *@This(), cx: *Context) void {
            app.updates += 1;
            cx.setHoverStatic(app.static);
            if (app.ask) cx.requestRedraw();
            cx.setCursor(app.cursor);
        }
        pub fn draw(app: *const @This(), _: *const Frame, _: *Canvas) void {
            @constCast(app).draws += 1;
        }
    };
    const e = Engine.create(
        std.testing.allocator,
        .{ .headless = true, .width = 64, .height = 48 },
        .{ .stepping = true },
    ) catch return error.SkipZigTest;
    defer e.destroy();
    var app: App = .{};
    _ = e.step(App, &app); // the first frame draws
    e.stepping = false; // from here on the loop decides what to draw, as in a real run
    const st = e.wins[0].?;
    const base = app.draws;

    // motion, and the app has hover effects: it draws (the rate limit lets it, the last draw was long ago)
    st.last_draw -= 10;
    e.cx.injectMove(10, 10);
    _ = e.step(App, &app);
    try std.testing.expectEqual(base + 1, app.draws);

    // motion where nothing shows it: no draw, nothing owed, but the update ran and the cursor followed
    app.static = true;
    app.cursor = .resize_h;
    st.last_draw -= 10;
    e.cx.injectMove(20, 10);
    _ = e.step(App, &app);
    try std.testing.expectEqual(base + 1, app.draws);
    try std.testing.expectEqual(@as(u32, 3), app.updates);
    try std.testing.expect(!st.pointer_pending);
    try std.testing.expectEqual(keys_mod.Cursor.resize_h, st.applied_cursor);

    // an app that asks for a draw gets it, static or not
    app.ask = true;
    st.last_draw -= 10;
    e.cx.injectMove(30, 10);
    _ = e.step(App, &app);
    try std.testing.expectEqual(base + 2, app.draws);
    app.ask = false;

    // motion that is rate-limited and not static is owed, as before
    app.static = false;
    st.last_draw = time.seconds();
    e.cx.injectMove(40, 10);
    _ = e.step(App, &app);
    try std.testing.expectEqual(base + 2, app.draws);
    try std.testing.expect(st.pointer_pending);

    // the owed draw is paid once the period has passed, with no new motion, and then nothing is owed
    st.last_draw -= 10;
    _ = e.step(App, &app);
    try std.testing.expectEqual(base + 3, app.draws);
    try std.testing.expect(!st.pointer_pending);

    // and a key still draws, whatever the pointer
    app.static = true;
    e.cx.injectKey(.a, .{}, .press);
    _ = e.step(App, &app);
    try std.testing.expectEqual(base + 4, app.draws);
}

test "injected input reaches the handlers as typed events, and the pointer edges are set" {
    const App = struct {
        keys: u32 = 0,
        texts: u32 = 0,
        clicked: bool = false,
        pub fn input(app: *@This(), _: *Context, ev: Input) void {
            switch (ev) {
                .key => app.keys += 1,
                .text => app.texts += 1,
                else => {},
            }
        }
        pub fn update(app: *@This(), cx: *Context) void {
            if (cx.pointer.left.pressed) app.clicked = true;
        }
        pub fn draw(_: *const @This(), _: *const Frame, _: *Canvas) void {}
    };
    const e = Engine.create(
        std.testing.allocator,
        .{ .headless = true, .width = 64, .height = 48 },
        .{ .stepping = true },
    ) catch return error.SkipZigTest;
    defer e.destroy();
    var app: App = .{};
    _ = e.step(App, &app);
    e.cx.injectKey(.a, .{}, .press);
    e.cx.injectText("é");
    e.cx.injectMove(10, 10);
    e.cx.injectButton(.left, true);
    _ = e.step(App, &app);
    try std.testing.expectEqual(@as(u32, 1), app.keys);
    try std.testing.expectEqual(@as(u32, 1), app.texts);
    try std.testing.expect(app.clicked);
    try std.testing.expect(e.cx.pointer.left.down);
}

test "a second window is served in turn with its own size, input and pointer; its close leaves main" {
    const App = struct {
        // what each served window looked like, in order of service
        widths: [16]f32 = undefined,
        n: usize = 0,
        keys: u32 = 0,
        key_width: f32 = 0,
        pub fn input(app: *@This(), cx: *Context, ev: Input) void {
            if (ev == .key) {
                app.keys += 1;
                app.key_width = cx.width;
            }
        }
        pub fn update(app: *@This(), cx: *Context) void {
            if (app.n < app.widths.len) app.widths[app.n] = cx.width;
            app.n += 1;
        }
        pub fn draw(_: *const @This(), _: *const Frame, _: *Canvas) void {}
    };
    const e = Engine.create(
        std.testing.allocator,
        .{ .headless = true, .width = 64, .height = 48 },
        .{ .stepping = true },
    ) catch return error.SkipZigTest;
    defer e.destroy();
    var app: App = .{};
    _ = e.step(App, &app);
    try std.testing.expectEqual(@as(usize, 1), app.n);

    const id = try e.openWindow("second", 40, 30);
    try std.testing.expectEqual(@as(usize, 2), e.windowCount());
    app.n = 0;
    _ = e.step(App, &app);
    // `update` ran once per window, each time with that window's size bound into the context
    try std.testing.expectEqual(@as(usize, 2), app.n);
    try std.testing.expectEqual(@as(f32, 64), app.widths[0]);
    try std.testing.expectEqual(@as(f32, 40), app.widths[1]);

    // a key injected into the second window reaches `input` while that window is bound
    e.wins[1].?.win.injectKey(.a, .{}, .press);
    _ = e.step(App, &app);
    try std.testing.expectEqual(@as(u32, 1), app.keys);
    try std.testing.expectEqual(@as(f32, 40), app.key_width);
    // and the context is back on the main window between steps
    try std.testing.expectEqual(@as(f32, 64), e.cx.width);

    // the second window closing leaves the run going; the main one closing ends it
    e.closeWindow(id);
    try std.testing.expectEqual(@as(usize, 1), e.windowCount());
    try std.testing.expect(e.step(App, &app));
    e.wins[0].?.win.close_requested = true;
    try std.testing.expect(!e.step(App, &app));
}

test "an app opens and closes windows; the user closing one is told with its window bound" {
    const App = struct {
        opened: ?WindowId = null,
        step: u32 = 0,
        updates: [4]u32 = @splat(0), // update calls per window id
        frame_window: ?WindowId = null,
        closed: ?WindowId = null,
        pub fn input(app: *@This(), cx: *Context, ev: Input) void {
            if (ev == .close) app.closed = cx.window;
        }
        pub fn update(app: *@This(), cx: *Context) void {
            const w = @backingInt(cx.window);
            if (w < app.updates.len) app.updates[w] += 1;
            if (cx.window == .main) {
                app.step += 1;
                if (app.step == 1) app.opened = cx.openWindow(.{
                    .title = "pane",
                    .width = 40,
                    .height = 30,
                }) catch null;
            }
        }
        pub fn draw(app: *const @This(), g: *const Frame, _: *Canvas) void {
            _ = app;
            _ = g.window;
        }
    };
    const e = Engine.create(
        std.testing.allocator,
        .{ .headless = true, .width = 64, .height = 48 },
        .{ .stepping = true },
    ) catch return error.SkipZigTest;
    defer e.destroy();
    var app: App = .{};
    _ = e.step(App, &app);
    // asked for during the turn, made at its end
    try std.testing.expectEqual(@as(usize, 2), e.windowCount());
    try std.testing.expectEqual(@as(WindowId, @fromBackingInt(@intCast(1))), app.opened.?);
    _ = e.step(App, &app);
    try std.testing.expectEqual(@as(u32, 1), app.updates[1]);
    // the user closes it: the app is told, with that window bound, and it goes; the run goes on
    e.wins[1].?.win.close_requested = true;
    try std.testing.expect(e.step(App, &app));
    try std.testing.expectEqual(app.opened.?, app.closed.?);
    try std.testing.expectEqual(@as(usize, 1), e.windowCount());
    // closing the main window ends the run
    e.wins[0].?.win.close_requested = true;
    try std.testing.expect(!e.step(App, &app));
    try std.testing.expectEqual(WindowId.main, app.closed.?);
}

test "an app that keeps a window open on close keeps the window and the run, and is asked again" {
    const App = struct {
        refuse: bool = true,
        asked: u32 = 0,
        pub fn input(app: *@This(), cx: *Context, ev: Input) void {
            if (ev != .close) return;
            app.asked += 1;
            if (app.refuse) cx.keepOpen();
        }
        pub fn update(_: *@This(), _: *Context) void {}
        pub fn draw(_: *const @This(), _: *const Frame, _: *Canvas) void {}
    };
    const e = Engine.create(
        std.testing.allocator,
        .{ .headless = true, .width = 64, .height = 48 },
        .{ .stepping = true },
    ) catch return error.SkipZigTest;
    defer e.destroy();
    var app: App = .{};
    _ = e.step(App, &app);
    // the main window: refused, the run goes on and the request is gone
    e.wins[0].?.win.close_requested = true;
    try std.testing.expect(e.step(App, &app));
    try std.testing.expectEqual(@as(u32, 1), app.asked);
    try std.testing.expect(!e.wins[0].?.win.shouldClose());
    try std.testing.expectEqual(@as(usize, 1), e.windowCount());
    // asked again when the user closes it again; this time the app lets it go
    app.refuse = false;
    e.wins[0].?.win.close_requested = true;
    try std.testing.expect(!e.step(App, &app));
    try std.testing.expectEqual(@as(u32, 2), app.asked);
}

test "a lost connection is not a close that can be refused" {
    const App = struct {
        pub fn input(_: *@This(), cx: *Context, ev: Input) void {
            if (ev == .close) cx.keepOpen();
        }
        pub fn update(_: *@This(), _: *Context) void {}
        pub fn draw(_: *const @This(), _: *const Frame, _: *Canvas) void {}
    };
    const e = Engine.create(
        std.testing.allocator,
        .{ .headless = true, .width = 64, .height = 48 },
        .{ .stepping = true },
    ) catch return error.SkipZigTest;
    defer e.destroy();
    var app: App = .{};
    _ = e.step(App, &app);
    e.wins[0].?.win.close_requested = true;
    e.wins[0].?.win.connection_lost = true;
    try std.testing.expect(!e.step(App, &app));
}

// ---- multi-window edge cases (headless) ----

const Probe = struct {
    updates: [16]u32 = @splat(0), // update calls per window id
    closed: [16]bool = @splat(false), // `.close` seen, per window id
    closes_seen: u32 = 0,
    last_pointer_x: [16]f32 = @splat(-1),
    ctrl_seen: [16]bool = @splat(false),
    draws: [16]u32 = @splat(0),
    pub fn input(app: *@This(), cx: *Context, ev: Input) void {
        const w = @backingInt(cx.window);
        switch (ev) {
            .close => {
                app.closed[w] = true;
                app.closes_seen += 1;
            },
            .key => |k| if (k.mods.ctrl) {
                app.ctrl_seen[w] = true;
            },
            else => {},
        }
    }
    pub fn update(app: *@This(), cx: *Context) void {
        const w = @backingInt(cx.window);
        if (w >= app.updates.len) return;
        app.updates[w] += 1;
        app.last_pointer_x[w] = cx.pointer.x;
    }
    pub fn draw(app: *const @This(), g: *const Frame, _: *Canvas) void {
        const self: *@This() = @constCast(app);
        const w = @backingInt(g.window);
        if (w < self.draws.len) self.draws[w] += 1;
    }
};

fn probeEngine() !*Engine {
    return Engine.create(
        std.testing.allocator,
        .{ .headless = true, .width = 64, .height = 48 },
        .{ .stepping = true },
    ) catch return error.SkipZigTest;
}

test "windows: the limit is reported at once, counting windows asked for and not yet made" {
    const e = try probeEngine();
    defer e.destroy();
    var app: Probe = .{};
    _ = e.step(Probe, &app);
    var n: usize = 1;
    while (n < max_windows) : (n += 1) _ = try e.cx.openWindow(.{});
    try std.testing.expectError(error.TooManyWindows, e.cx.openWindow(.{}));
    _ = e.step(Probe, &app);
    try std.testing.expectEqual(@as(usize, max_windows), e.windowCount());
    try std.testing.expectError(error.TooManyWindows, e.cx.openWindow(.{}));
    // closing one makes room again, and the ids are never reused
    const gone: WindowId = @fromBackingInt(@intCast(3));
    e.cx.closeWindow(gone);
    _ = e.step(Probe, &app);
    try std.testing.expectEqual(@as(usize, max_windows - 1), e.windowCount());
    const again = try e.cx.openWindow(.{});
    try std.testing.expect(@backingInt(again) > max_windows - 1);
    _ = e.step(Probe, &app);
    try std.testing.expectEqual(@as(usize, max_windows), e.windowCount());
}

test "windows: opening and closing in the same turn, closing twice, closing what never existed" {
    const e = try probeEngine();
    defer e.destroy();
    var app: Probe = .{};
    _ = e.step(Probe, &app);
    const id = try e.cx.openWindow(.{});
    e.cx.closeWindow(id); // asked before it exists: made, then closed, in the same turn
    e.cx.closeWindow(id);
    e.cx.closeWindow(@fromBackingInt(@intCast(77)));
    try std.testing.expect(e.step(Probe, &app));
    try std.testing.expectEqual(@as(usize, 1), e.windowCount());
    try std.testing.expect(e.step(Probe, &app));
    try std.testing.expectEqual(@as(usize, 1), e.windowCount());
}

test "windows: closing the main window through the context ends the run, and no .close is sent for it" {
    const e = try probeEngine();
    defer e.destroy();
    var app: Probe = .{};
    _ = e.step(Probe, &app);
    _ = try e.cx.openWindow(.{});
    _ = e.step(Probe, &app);
    e.cx.closeWindow(.main);
    try std.testing.expect(!e.step(Probe, &app)); // like `quit`: the run ends at once
    try std.testing.expectEqual(@as(u32, 0), app.closes_seen);
}

test "windows: the user closing several at once tells each its own, with the ending rule applied once" {
    const e = try probeEngine();
    defer e.destroy();
    var app: Probe = .{};
    _ = e.step(Probe, &app);
    _ = try e.cx.openWindow(.{});
    _ = try e.cx.openWindow(.{});
    _ = e.step(Probe, &app);
    e.wins[1].?.win.close_requested = true;
    e.wins[2].?.win.close_requested = true;
    try std.testing.expect(e.step(Probe, &app)); // `main` policy: secondaries go, the run goes on
    try std.testing.expect(app.closed[1] and app.closed[2] and !app.closed[0]);
    try std.testing.expectEqual(@as(usize, 1), e.windowCount());
    // main plus a secondary at once: both told, the run ends
    _ = try e.cx.openWindow(.{});
    _ = e.step(Probe, &app);
    e.wins[0].?.win.close_requested = true;
    e.wins[1].?.win.close_requested = true;
    try std.testing.expect(!e.step(Probe, &app));
    try std.testing.expect(app.closed[0] and app.closed[3]);
}

test "windows: with the `any` policy a secondary closing ends the run" {
    const e = Engine.create(
        std.testing.allocator,
        .{ .headless = true, .width = 64, .height = 48, .close = .any },
        .{ .stepping = true },
    ) catch return error.SkipZigTest;
    defer e.destroy();
    var app: Probe = .{};
    _ = e.step(Probe, &app);
    _ = try e.cx.openWindow(.{});
    _ = e.step(Probe, &app);
    e.wins[1].?.win.close_requested = true;
    try std.testing.expect(!e.step(Probe, &app));
    try std.testing.expect(app.closed[1]);
}

test "windows: pointer, modifiers and size are each window's own" {
    const e = try probeEngine();
    defer e.destroy();
    var app: Probe = .{};
    _ = e.step(Probe, &app);
    _ = try e.cx.openWindow(.{ .width = 40, .height = 30 });
    _ = e.step(Probe, &app);
    e.wins[1].?.win.injectMove(21, 9);
    e.wins[1].?.win.injectKey(.a, .{ .ctrl = true }, .press);
    _ = e.step(Probe, &app);
    try std.testing.expectEqual(@as(f32, 21), app.last_pointer_x[1]);
    try std.testing.expect(app.last_pointer_x[0] != 21);
    try std.testing.expect(app.ctrl_seen[1] and !app.ctrl_seen[0]);
    // the context is back on the main window, whose modifiers are untouched
    try std.testing.expect(!e.cx.mods.ctrl);
    // and a later turn with no input keeps the second window's pointer where it was
    _ = e.step(Probe, &app);
    try std.testing.expectEqual(@as(f32, 21), app.last_pointer_x[1]);
}

test "windows: a window opened from a secondary's update, and one closing itself" {
    const App = struct {
        spawned: bool = false,
        child: ?WindowId = null,
        pub fn update(app: *@This(), cx: *Context) void {
            if (cx.window == .main) return;
            if (!app.spawned) {
                app.spawned = true;
                app.child = cx.openWindow(.{}) catch null;
            } else if (cx.window == app.child) cx.closeWindow(cx.window);
        }
        pub fn draw(_: *const @This(), _: *const Frame, _: *Canvas) void {}
    };
    const e = try probeEngine();
    defer e.destroy();
    var app: App = .{};
    _ = e.step(App, &app);
    _ = try e.cx.openWindow(.{});
    _ = e.step(App, &app); // the secondary is made at the end of this turn
    _ = e.step(App, &app); // served now: it opens a child
    try std.testing.expectEqual(@as(usize, 3), e.windowCount());
    _ = e.step(App, &app); // the child is served for the first time: it closes itself at the end of the turn
    _ = e.step(App, &app);
    try std.testing.expectEqual(@as(usize, 2), e.windowCount());
}

test "windows: requests still pending when the run is destroyed are freed" {
    const e = try probeEngine();
    var app: Probe = .{};
    _ = e.step(Probe, &app);
    _ = try e.cx.openWindow(.{ .title = "never made" });
    e.destroy(); // the testing allocator reports a leak if the title or the queue were kept
}

test "windows: churn leaves nothing behind" {
    const e = try probeEngine();
    defer e.destroy();
    var app: Probe = .{};
    _ = e.step(Probe, &app);
    for (0..200) |_| {
        const id = try e.cx.openWindow(.{});
        _ = e.step(Probe, &app);
        e.cx.closeWindow(id);
        _ = e.step(Probe, &app);
    }
    try std.testing.expectEqual(@as(usize, 1), e.windowCount());
    try std.testing.expectEqual(@as(u8, 1), e.cx.sys.live_windows);
}

test "windows: closing the same window twice in a turn closes it once and does not fail" {
    const e = try probeEngine();
    defer e.destroy();
    var app: Probe = .{};
    _ = e.step(Probe, &app);
    const id = try e.cx.openWindow(.{});
    _ = e.step(Probe, &app);
    try std.testing.expectEqual(@as(usize, 2), e.windowCount());
    e.cx.closeWindow(id);
    e.cx.closeWindow(id);
    try std.testing.expectEqual(@as(usize, 1), e.cx.sys.ncloses); // the second request is ignored
    try std.testing.expect(e.step(Probe, &app));
    try std.testing.expectEqual(@as(usize, 1), e.windowCount());
    try std.testing.expectEqual(@as(usize, 0), e.cx.sys.ncloses);
}

test "windows: a close asked for this turn leaves room for an open in the same turn, even at the limit" {
    const e = try probeEngine();
    defer e.destroy();
    var app: Probe = .{};
    _ = e.step(Probe, &app);
    var n: usize = 1;
    while (n < max_windows) : (n += 1) _ = try e.cx.openWindow(.{});
    _ = e.step(Probe, &app);
    try std.testing.expectEqual(@as(usize, max_windows), e.windowCount());
    // a layout that replaces three windows: three closes, then three opens, all before the turn ends
    for ([_]u16{ 2, 3, 4 }) |w| e.cx.closeWindow(@fromBackingInt(w));
    for (0..3) |_| _ = try e.cx.openWindow(.{});
    try std.testing.expectError(error.TooManyWindows, e.cx.openWindow(.{}));
    _ = e.step(Probe, &app);
    try std.testing.expectEqual(@as(usize, max_windows), e.windowCount());
}

test "requestRedrawAll is carried to the next turn, once, so a window already served this turn draws too" {
    const e = try probeEngine();
    defer e.destroy();
    var app: Probe = .{};
    _ = e.step(Probe, &app);
    try std.testing.expect(!e.redraw_next);
    e.cx.requestRedrawAll();
    _ = e.step(Probe, &app);
    try std.testing.expect(e.redraw_next);
    _ = e.step(Probe, &app);
    try std.testing.expect(!e.redraw_next);
}
