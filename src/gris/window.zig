//! The OS window, its events, and its drawable. See `Window.nextFrame` for the loop rules.
const std = @import("std");
const pw = @import("platform/window.zig");
const pevent = @import("platform/event.zig");
const hit = @import("platform/hit.zig");
const geom = @import("geom.zig");
const ev = @import("event.zig");

pub const Size = struct { w: u32, h: u32 };

pub const Window = struct {
    pub const Options = struct {
        title: [:0]const u8 = "gris",
        /// What desktops match against a launcher: taskbar grouping, icon, window rules.
        app_id: [:0]const u8 = "gris",
        size: Size = .{ .w = 800, .h = 600 },
        /// `system`: the desktop draws the title bar and border. `none`: a bare window the app draws all of;
        /// give it `setDragRegions` for moving, and the system resizes from a band at the edges.
        decorations: enum { system, none } = .system,
        /// Pixels of the resize band when `decorations` is `none`.
        resize_border: f32 = 6,
        vsync: bool = true,
        /// No window system: events come only from `inject`, and a `Gpu` draws offscreen (tests, screenshots).
        headless: bool = false,
    };

    gpa: std.mem.Allocator,
    /// The platform window. A `Gpu` holds this pointer, not the `Window` value.
    inner: *pw.Window,
    frame_events: std.ArrayList(ev.Event) = .empty,
    preedit_now: std.ArrayList(u8) = .empty,
    preedit_last: std.ArrayList(u8) = .empty,
    preedit_last_cursor: u32 = 0,
    preedit_active: bool = false,
    /// What a frame is owed for; cleared when one is handed out. The first frame is owed from the start.
    pending: ev.Reason = .{ .expose = true },
    first: bool = true,
    closing: bool = false,
    timer_at: ?f64 = null,
    last_fb: pevent.Size = .{ .w = 0, .h = 0 },
    wake_flag: std.atomic.Value(bool) = .init(false),

    pub fn init(gpa: std.mem.Allocator, opts: Options) !Window {
        const inner = try pw.Window.create(gpa, .{
            .title = opts.title,
            .app_id = opts.app_id,
            .width = @intCast(opts.size.w),
            .height = @intCast(opts.size.h),
            .decorated = opts.decorations == .system,
            .resize_border = opts.resize_border,
            .vsync = opts.vsync,
            .headless = opts.headless,
        });
        return .{ .gpa = gpa, .inner = inner };
    }

    pub fn deinit(w: *Window) void {
        w.frame_events.deinit(w.gpa);
        w.preedit_now.deinit(w.gpa);
        w.preedit_last.deinit(w.gpa);
        w.inner.destroy();
        w.* = undefined;
    }

    // ---- the loop ----

    /// Sleeps until there is a reason for a frame (input, an expose, a resize, `requestFrame`, a timer from
    /// `requestFrameAfter`, a `wake`, or a watched descriptor becoming readable); the first frame comes
    /// before any sleeping. Null after `close`. It does not draw, clear, resize or run hooks.
    pub fn nextFrame(w: *Window) ?ev.Frame {
        while (!w.closing and !w.inner.connection_lost) {
            if (w.first or w.pending.any()) {
                w.inner.poll(); // a frame is already owed: collect what is pending without sleeping
                w.first = false;
            } else if (w.timer_at) |t| {
                w.inner.waitTimeout(@max(0, t - pevent.monotonicSecs()));
            } else {
                w.inner.wait();
            }
            if (w.inner.connection_lost) break;

            w.collect();

            if (w.timer_at) |t| if (pevent.monotonicSecs() >= t) {
                w.timer_at = null;
                w.pending.timer = true;
            };
            if (w.wake_flag.swap(false, .acquire) or w.inner.takeWatchWake()) w.pending.woken = true;
            if (w.inner.takeRefreshRequested()) w.pending.expose = true;
            if (w.frame_events.items.len > 0) w.pending.input = true;
            const fb = w.inner.framebufferSize();
            if (fb.w != w.last_fb.w or fb.h != w.last_fb.h) {
                w.last_fb = fb;
                w.pending.resize = true;
            }
            if (!w.pending.any()) continue;

            const reason = w.pending;
            w.pending = .{};
            const size = w.inner.size();
            const width: f32 = @floatFromInt(size.w);
            const mouse = w.inner.mousePos();
            return .{
                .events = w.frame_events.items,
                .bounds = .{ .w = width, .h = @floatFromInt(size.h) },
                .scale = if (size.w > 0) @as(f32, @floatFromInt(fb.w)) / width else 1,
                .pointer = if (mouse.x < 0 or mouse.y < 0) null else .{ .x = @floatCast(mouse.x), .y = @floatCast(mouse.y) },
                .reason = reason,
            };
        }
        return null;
    }

    /// Turns what the platform window reported into this frame's events. An event that cannot be stored (out of
    /// memory) is dropped.
    fn collect(w: *Window) void {
        w.frame_events.clearRetainingCapacity();
        w.preedit_now.clearRetainingCapacity();
        for (w.inner.events()) |raw| {
            const converted: ?ev.Event = switch (raw) {
                .key => |k| .{ .key = .{ .key = k.key, .mods = k.mods, .action = k.action, .char = k.char } },
                .text => |cp| .{ .text = cp },
                .scroll => |s| .{ .scroll = .{ .delta = .{ .x = s.x, .y = s.y }, .mods = s.mods } },
                .mouse_button => |b| .{ .button = .{
                    .button = b.button,
                    .pressed = b.pressed,
                    .pos = .{ .x = b.x, .y = b.y },
                    .mods = b.mods,
                } },
                .focus => |f| .{ .focus = f },
                .mouse_move, .mouse_leave, .resize, .close => null,
            };
            if (converted) |c| w.frame_events.append(w.gpa, c) catch {};
        }

        // a composition is state on the platform window: it becomes an event when it changes
        const cur = w.inner.preedit();
        const cursor: u32 = if (cur) |p| (if (p.cursor_begin >= 0) @intCast(p.cursor_begin) else @intCast(p.text.len)) else 0;
        const same = if (cur) |p|
            w.preedit_active and cursor == w.preedit_last_cursor and std.mem.eql(u8, p.text, w.preedit_last.items)
        else
            !w.preedit_active;
        if (!same) {
            if (cur) |p| {
                w.preedit_active = true;
                w.preedit_last_cursor = cursor;
                w.preedit_last.clearRetainingCapacity();
                w.preedit_last.appendSlice(w.gpa, p.text) catch {};
                w.preedit_now.appendSlice(w.gpa, p.text) catch {};
                w.frame_events.append(w.gpa, .{ .preedit = .{ .text = w.preedit_now.items, .cursor = cursor } }) catch {};
            } else {
                w.preedit_active = false;
                w.preedit_last.clearRetainingCapacity();
                w.frame_events.append(w.gpa, .{ .preedit = null }) catch {};
            }
        }

        // the platform latches a close request; the app decides, so it is reported and re-armed
        if (w.inner.shouldClose() and !w.inner.connection_lost) {
            w.inner.close_requested = false;
            w.frame_events.append(w.gpa, .close) catch {};
        }
    }

    /// The two halves of `nextFrame`, for loops that want to control waiting.
    pub fn poll(w: *Window) void {
        w.inner.poll();
    }

    pub fn wait(w: *Window) void {
        w.inner.wait();
    }

    /// Asks for a frame without input.
    pub fn requestFrame(w: *Window) void {
        w.pending.requested = true;
    }

    /// Asks for a frame in `seconds` (a caret blink, a debounce). A later call replaces an earlier one.
    pub fn requestFrameAfter(w: *Window, seconds: f64) void {
        w.timer_at = pevent.monotonicSecs() + @max(0, seconds);
    }

    /// Ends the loop. A `.close` event closes nothing by itself: the app decides.
    pub fn close(w: *Window) void {
        w.closing = true;
    }

    // ---- waking from outside ----

    /// Makes a sleeping `nextFrame` return. The one method that is safe to call from another thread; the
    /// `Window` must not move while another thread holds it.
    pub fn wake(w: *const Window) void {
        const mutable: *Window = @constCast(w);
        mutable.wake_flag.store(true, .release);
        w.inner.wake();
    }

    /// Descriptors the sleep also ends for (a service's pipe or socket). The set is replaced on each call.
    /// Reading them is the app's business; one that stays readable keeps the loop awake until it is read.
    pub fn watchFds(w: *Window, fds: []const i32) void {
        w.inner.setWatchFds(fds);
    }

    // ---- the window itself ----

    pub fn setTitle(w: *Window, title: [:0]const u8) void {
        w.inner.setTitle(title);
    }

    pub fn setCursor(w: *Window, cursor: ev.Cursor) void {
        w.inner.setCursor(cursor);
    }

    /// While on, pointer events keep coming when the pointer leaves the window (a selection drag). Not wired
    /// to the platform layer yet: a no-op.
    pub fn capturePointer(w: *Window, on: bool) void {
        _ = w;
        _ = on;
    }

    /// With `decorations = .none`: the parts of the window the system moves it by.
    pub fn setDragRegions(w: *Window, regions: []const geom.Rect) void {
        var list: [hit.max_regions]hit.Region = undefined;
        const n = @min(regions.len, list.len);
        for (regions[0..n], list[0..n]) |r, *out| out.* = .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h, .hit = .caption };
        w.inner.setRegions(list[0..n]);
    }

    // ---- clipboard and input methods ----

    /// The text on the clipboard, valid until the next call.
    pub fn clipboard(w: *Window) ?[]const u8 {
        return w.inner.clipboard();
    }

    pub fn setClipboard(w: *Window, text: [:0]const u8) void {
        w.inner.setClipboard(text);
    }

    /// The selection clipboard (middle-click paste on Linux). The same on platforms without one.
    pub fn primary(w: *Window) ?[]const u8 {
        return w.inner.primary();
    }

    pub fn setPrimary(w: *Window, text: [:0]const u8) void {
        w.inner.setPrimary(text);
    }

    /// Where the text caret is, so the input method can place its candidate window. Logical pixels.
    pub fn setImeRect(w: *Window, caret: geom.Rect) void {
        w.inner.setImeRect(caret.x, caret.y, caret.w, caret.h);
    }

    pub fn setImeEnabled(w: *Window, on: bool) void {
        w.inner.setImeEnabled(on);
    }

    // ---- tests ----

    /// Queues an event as if the user did it; delivered by the next `nextFrame`. `.close` is not injectable.
    pub fn inject(w: *Window, e: ev.Event) void {
        switch (e) {
            .close => {},
            .key => |k| w.inner.injectEvent(.{ .key = .{ .key = k.key, .mods = k.mods, .action = k.action, .char = k.char } }),
            .text => |cp| {
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(cp, &buf) catch return;
                w.inner.injectText(buf[0..n]);
            },
            .preedit => |p| if (p) |pre| w.inner.injectPreedit(pre.text, @intCast(pre.cursor)) else w.inner.injectPreedit("", -1),
            .button => |b| {
                w.inner.injectMove(b.pos.x, b.pos.y);
                w.inner.injectButton(b.button, b.pressed);
            },
            .scroll => |s| w.inner.injectEvent(.{ .scroll = .{ .x = s.delta.x, .y = s.delta.y, .mods = s.mods } }),
            .focus => |f| w.inner.injectEvent(.{ .focus = f }),
        }
    }
};

test "a key keeps the character it types, for shortcuts on other layouts (headless)" {
    var w = Window.init(std.testing.allocator, .{ .headless = true, .size = .{ .w = 64, .h = 48 } }) catch return error.SkipZigTest;
    defer w.deinit();
    w.inject(.{ .key = .{ .key = .a, .mods = .{ .ctrl = true }, .action = .press, .char = 'q' } });
    const frame = w.nextFrame() orelse return error.TestUnexpectedResult;
    const k = frame.events[0].key;
    try std.testing.expectEqual(@as(u21, 'q'), k.char);
    try std.testing.expect(k.mods.ctrl);
    try std.testing.expectEqual(ev.Key.a, k.key);
}
