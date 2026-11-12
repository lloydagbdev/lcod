//! What an app tells `run` before it starts. Plain data; nothing in here is read from the environment
//! (the debug switches that can override a few fields are applied in one place, `debug.zig`).
const window_event = @import("../platform/event.zig");
const theme_mod = @import("../render/paint/theme.zig");

/// Where the title bar and borders come from now: drawn by the app (`custom`, see `chrome.zig`), by the
/// desktop (`system`), or nowhere (`none`: a borderless window, with no bar; the resize band along its
/// edge stays).
pub const FrameMode = enum { custom, system, none };

/// What an app asks for in `Config.frame`: a mode, or `auto`, which is the system's frame where the
/// desktop draws one and the app's own where it does not (Wayland without server-side decorations, such
/// as GNOME).
pub const FramePolicy = enum { auto, custom, system, none };

/// What the window system can do about the frame: server decorations and frameless windows.
pub const FrameCaps = window_event.FrameCaps;

/// The mode a policy gives on a machine with `caps`. `system` is always honoured; a machine that cannot
/// run frameless keeps the system's frame whatever was asked for.
pub fn resolveFrame(policy: FramePolicy, caps: FrameCaps) FrameMode {
    const want: FrameMode = switch (policy) {
        .system => .system,
        .custom => .custom,
        .none => .none,
        .auto => if (caps.server_decorations) .system else .custom,
    };
    if (want != .system and !caps.can_frameless) return .system;
    return want;
}

/// Which Linux window backend to use: X11, Wayland, or automatic.
pub const LinuxBackend = window_event.LinuxBackend;

/// What closing a window does to the run. The app is told (`Input.close`) either way.
pub const ClosePolicy = enum {
    /// Closing the main window ends the run; closing another window closes only that one.
    main,
    /// Closing any window ends the run.
    any,
};

/// One font the app wants. The host app decides: a family name to look up on the system, or a file.
/// A file wins when both are given. If it cannot be loaded, `run` fails with `error.FontNotFound` (a
/// missing font never becomes a null the app has to guard against). There is no family lookup on
/// Windows yet: give a `file` there.
pub const FontSpec = struct {
    family: [:0]const u8,
    file: ?[:0]const u8 = null,
    /// Size in logical pixels.
    px: f32,
    bold: bool = false,
    italic: bool = false,
};

/// Everything an app tells `run` before it starts: window, frame, theme, fonts and limits.
pub const Config = struct {
    title: [:0]const u8 = "app",
    /// What the window system matches against a launcher: the `.desktop` file name on Wayland, WM_CLASS on X11, for
    /// taskbar grouping, the icon and window rules. Set it to the app's own name.
    app_id: [:0]const u8 = "app",
    /// The environment switches (`debug.zig`) are this prefix and `_HEADLESS`, `_SHOT`, `_SCALE`, `_LINUX_BACKEND`.
    /// An app sets its own, so two apps built on the library do not read each other's switches.
    env_prefix: []const u8 = "GRIS",
    width: c_int = 1000,
    height: c_int = 640,
    /// `system`: the desktop draws the title bar. `custom`: a bare window; the app draws and steps its own
    /// bar with `chrome.Titlebar`. `none`: a bare window with no bar. `auto`: `system` where the desktop
    /// draws a frame, else `custom`. The mode in effect is `Context.frameMode`, and can be switched at run
    /// time with `Context.setFrameMode`.
    frame: FramePolicy = .system,
    theme: theme_mod.Theme = theme_mod.Theme.dark,
    /// The UI font.
    sans: FontSpec = .{ .family = "sans-serif", .px = 15 },
    /// The monospace font.
    mono: FontSpec = .{ .family = "monospace", .px = 17 },
    vsync: bool = true,
    /// What closing a window does (`Context.openWindow` opens more).
    close: ClosePolicy = .main,
    linux_backend: LinuxBackend = .auto,
    /// Wayland only: use this scale whatever the compositor says (0 = off).
    scale_override: f32 = 0,
    /// 1.0 is opaque; below 1 the windows are blended with what is behind them where the platform can
    /// (Windows: a layered window).
    opacity: f32 = 1.0,
    /// No window system: draw offscreen; input only from `Context.inject*`.
    headless: bool = false,
    /// Write the last frame to this file as a binary PPM when the run ends.
    screenshot: ?[:0]const u8 = null,
    /// Stop after this many frames. A run with a frame limit draws every frame (it is for scripted runs
    /// and demos).
    max_frames: ?u64 = null,
};

const testing = @import("std").testing;

test "the frame policy resolves against what the machine can do" {
    const kde: FrameCaps = .{ .server_decorations = true, .can_frameless = true };
    const gnome: FrameCaps = .{ .server_decorations = false, .can_frameless = true };
    const rigid: FrameCaps = .{ .server_decorations = true, .can_frameless = false };
    // auto: the desktop's frame where it draws one, the app's own where it does not
    try testing.expectEqual(FrameMode.system, resolveFrame(.auto, kde));
    try testing.expectEqual(FrameMode.custom, resolveFrame(.auto, gnome));
    // an explicit choice is honoured, even where `system` shows nothing (the app can see that in the caps)
    try testing.expectEqual(FrameMode.system, resolveFrame(.system, gnome));
    try testing.expectEqual(FrameMode.custom, resolveFrame(.custom, kde));
    try testing.expectEqual(FrameMode.none, resolveFrame(.none, kde));
    // a machine that cannot go frameless keeps the system's frame, whatever was asked
    try testing.expectEqual(FrameMode.system, resolveFrame(.custom, rigid));
    try testing.expectEqual(FrameMode.system, resolveFrame(.none, rigid));
    try testing.expectEqual(FrameMode.system, resolveFrame(.auto, rigid));
}
