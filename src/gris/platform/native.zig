//! The window as the GPU layer names it: what a surface needs to draw into a window of each
//! platform. The window layer produces one; `gl/surface.zig` consumes it. It lives here so
//! the window layer imports nothing from `gl/`.

/// What a GPU surface draws into on each platform.
pub const Native = union(enum) {
    /// An X11 window with a GLX context; `display` is the `Display*` whose drawable is swapped.
    x11: *anyopaque,
    /// A Wayland window with an EGL context.
    wayland,
    win32,
    /// PLACEHOLDER (macOS, see `cocoa.zig`): the NSView whose layer is a CAMetalLayer.
    cocoa: *anyopaque,
    /// No window: draw offscreen at the size given to `create`.
    headless,
};
