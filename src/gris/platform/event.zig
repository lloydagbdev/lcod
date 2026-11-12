//! The window layer's vocabulary, shared by every platform backend and by the code above:
//! config, keys, events, sizes, the cursor shapes and the regions of a frameless window.
//! Nothing here names a platform.
const std = @import("std");
/// The frameless-window hit vocabulary.
pub const hit = @import("hit.zig");

const keys = @import("../input/keys.zig");

/// The input vocabulary lives in `input/` (the layer above imports it from there too); the
/// window layer only uses it.
/// A keyboard key, named by US-QWERTY position.
pub const Key = keys.Key;
/// Modifier keys held during an event.
pub const Mods = keys.Mods;
/// Press, repeat or release.
pub const Action = keys.Action;
/// A mouse button.
pub const MouseButton = keys.MouseButton;
/// A system cursor shape.
pub const Cursor = keys.Cursor;
/// A key event with its modifiers and typed character.
pub const KeyEvent = @import("../input/pointer.zig").KeyEvent;

/// What a point of a frameless window means to the system.
pub const Hit = hit.Hit;
/// One region the app hands the system for moving or resizing.
pub const Region = hit.Region;

/// Seconds on the monotonic clock every event time shares.
pub const monotonicSecs = @import("time.zig").seconds;

/// Why a window could not be created.
pub const Error = error{
    WindowSystemInitFailed,
    WindowCreationFailed,
    /// No window system for the platform, or a handle this layer cannot produce.
    UnsupportedPlatform,
};

/// The cursor a window part calls for: a resize arrow over a border or corner (the system's own pairing of
/// arrows to directions), the arrow elsewhere.
pub fn cursorForHit(h: Hit) Cursor {
    return switch (h) {
        .resize_n, .resize_s => .resize_v,
        .resize_e, .resize_w => .resize_h,
        .resize_nw, .resize_se => .resize_nwse,
        .resize_ne, .resize_sw => .resize_nesw,
        else => .default,
    };
}

/// Which window system a run is using.
pub const Platform = enum { x11, wayland, win32, headless };

/// What this window system can do about the frame, asked once the window exists.
pub const FrameCaps = struct {
    /// The desktop draws a frame when asked. False on Wayland without server-side decorations
    /// (GNOME) and for a headless window: nothing then draws a title bar for `system`.
    server_decorations: bool,
    /// A window can run without the system frame and still be moved and resized (from the
    /// regions the app lists).
    can_frameless: bool,
};

/// Which Linux window system to use. `auto` picks Wayland under a Wayland session, X11 otherwise; the others
/// force one, so the same binary can run on XWayland deliberately.
pub const LinuxBackend = enum { auto, x11, wayland };

/// What a platform window is created with.
pub const Config = struct {
    width: c_int = 800,
    height: c_int = 600,
    title: [:0]const u8 = "app",
    /// What desktops match against a launcher (the `.desktop` file name on Wayland, WM_CLASS on X11): taskbar
    /// grouping, icon and window rules.
    app_id: [:0]const u8 = "app",
    /// The system title bar and borders. False: a bare window the app draws all of itself, moved and resized
    /// by the system from the regions it lists (`Window.setRegions`).
    decorated: bool = true,
    /// 1.0 is opaque. Below 1 the window is blended with what is behind it where the platform supports it.
    opacity: f32 = 1.0,
    /// Width in logical pixels of the band along the edges of an undecorated window that the system resizes
    /// from (none for a decorated window, whose frame does it). 0: no resize.
    resize_border: f32 = 6,
    /// Create an OpenGL context and make it current. False makes a plain window with none (used by tests).
    gl: bool = true,
    /// Swap interval for the GL context (true = vsync).
    vsync: bool = true,
    /// Ignored off Linux.
    linux_backend: LinuxBackend = .auto,
    /// No window system at all: nothing is shown, the events are only the injected ones.
    /// Pairs with a headless `gl.Surface` for tests and screenshots.
    headless: bool = false,
    /// Wayland only: a scale to use whatever the compositor says (to try a scale on a screen
    /// that has none). 0 = off.
    scale_override: f32 = 0,
};

/// A width and height in pixels.
pub const Size = struct { w: c_int, h: c_int };

/// A window's top-left corner in screen coordinates (pixels, origin top-left of the primary monitor; may be
/// negative on a multi-monitor desktop).
pub const Pos = struct { x: c_int, y: c_int };

/// Which edge or corner an interactive resize grabs.
pub const Edge = enum { n, s, e, w, ne, nw, se, sw };

/// Pointer position in window coordinates.
pub const MousePos = struct { x: f64, y: f64 };

/// Text an input method is composing but has not committed (the underlined
/// text in a CJK input): shown by the app at the caret, replaced as the IME
/// changes it, gone when the text is committed (which arrives as ordinary
/// `text` events). `text` is UTF-8; the cursor is a byte range inside it.
pub const Preedit = struct { text: []const u8, cursor_begin: i32 = -1, cursor_end: i32 = -1 };

/// One input event. Plain values: the window produces them, the app consumes them. `mouse_move`, `resize` and
/// `close` are what a platform reports to the `Window`, which keeps them as polled state (`mousePos`, `size`,
/// `shouldClose`): they never reach the list `Window.events` returns.
pub const Event = union(enum) {
    key: KeyEvent,
    /// Committed text input (a Unicode codepoint). Modifier-only chords do not produce one.
    text: u21,
    /// Pointer moved (window coordinates in pixels).
    mouse_move: struct { x: f32, y: f32 },
    /// The pointer left the window (or the window system took it for a resize or move). Its
    /// position is unknown until the next move, so `Window.mousePos` reads as outside the
    /// window.
    mouse_leave,
    /// `mods`: the modifier keys held when the wheel turned.
    scroll: struct { x: f32, y: f32, mods: Mods = .{} },
    /// `x`, `y`: where the pointer was (window coordinates), which a burst of events in one
    /// frame cannot get from the polled position.
    mouse_button: struct { button: MouseButton, pressed: bool, mods: Mods = .{}, x: f32 = 0, y: f32 = 0 },
    /// The window gained (`true`) or lost (`false`) keyboard focus.
    focus: bool,
    resize: Size,
    close,
};

/// The buttons a backend has reported as pressed, kept from its own events so that it can
/// report the releases a window never gets (focus lost mid-press): the events are the one
/// account of the buttons.
pub const Held = struct {
    mask: u8 = 0,

    pub fn track(self: *Held, e: Event) void {
        switch (e) {
            .mouse_button => |m| {
                const bit = @as(u8, 1) << @backingInt(m.button);
                self.mask = if (m.pressed) self.mask | bit else self.mask & ~bit;
            },
            else => {},
        }
    }

    /// The release of every button still held, at (`x`, `y`); clears the mask.
    pub fn releaseAll(
        self: *Held,
        x: f32,
        y: f32,
        out: *[@typeInfo(MouseButton).@"enum".field_names.len]Event,
    ) []const Event {
        var n: usize = 0;
        inline for (@typeInfo(MouseButton).@"enum".field_values) |value| {
            const b: MouseButton = @fromBackingInt(@intCast(value));
            if (self.mask & (@as(u8, 1) << value) != 0) {
                out[n] = .{ .mouse_button = .{ .button = b, .pressed = false, .x = x, .y = y } };
                n += 1;
            }
        }
        self.mask = 0;
        return out[0..n];
    }
};

/// Synthetic input for tests: events and the pointer position queued by
/// `injectEvent` / `injectMousePos` / `injectMouseButton`, merged into
/// what the window reports. Every backend's `Window` embeds one and
/// delivers it at the next `pollEvents`/`waitEvents*`, so an app loop (or
/// any code reading `events`/`mousePos`) can be driven without
/// a display or a person.
pub const Injector = struct {
    events: [64]Event = undefined,
    len: usize = 0,
    /// Set by `injectMousePos`; once set, `mousePos` reports it instead of
    /// the real pointer.
    mouse: ?MousePos = null,

    pub fn push(self: *Injector, e: Event) void {
        if (self.len < self.events.len) {
            self.events[self.len] = e;
            self.len += 1;
        }
    }

    /// Appends the pending synthetic events to a window's event buffer
    /// (dropping overflow, like real input) and clears them.
    pub fn drainInto(self: *Injector, queue: []Event, times: []f64, len: *usize) void {
        const now = monotonicSecs();
        for (self.events[0..self.len]) |e| {
            if (len.* < queue.len) {
                queue[len.*] = e;
                times[len.*] = now;
                len.* += 1;
            }
        }
        self.len = 0;
    }
};

test "Held tracks buttons from events and releases what is still down" {
    var h: Held = .{};
    h.track(.{ .mouse_button = .{ .button = .left, .pressed = true } });
    h.track(.{ .mouse_button = .{ .button = .right, .pressed = true } });
    h.track(.{ .mouse_button = .{ .button = .left, .pressed = false } });
    var buf: [@typeInfo(MouseButton).@"enum".field_names.len]Event = undefined;
    const rel = h.releaseAll(3, 4, &buf);
    try std.testing.expectEqual(@as(usize, 1), rel.len);
    try std.testing.expect(
        rel[0].mouse_button.button == .right and
            !rel[0].mouse_button.pressed and
            rel[0].mouse_button.x == 3,
    );
    try std.testing.expectEqual(@as(usize, 0), h.releaseAll(0, 0, &buf).len);
}

test {
    std.testing.refAllDecls(@This());
}

test "cursorForHit pairs the arrows with the directions" {
    try std.testing.expectEqual(Cursor.resize_v, cursorForHit(.resize_n));
    try std.testing.expectEqual(Cursor.resize_h, cursorForHit(.resize_w));
    try std.testing.expectEqual(Cursor.resize_nwse, cursorForHit(.resize_nw));
    try std.testing.expectEqual(Cursor.resize_nwse, cursorForHit(.resize_se));
    try std.testing.expectEqual(Cursor.resize_nesw, cursorForHit(.resize_ne));
    try std.testing.expectEqual(Cursor.default, cursorForHit(.caption));
    try std.testing.expectEqual(Cursor.default, cursorForHit(.client));
}
