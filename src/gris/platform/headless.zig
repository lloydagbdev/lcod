//! The headless window: no window system, no display, no native input. It only holds a size
//! and what a real window would hold in the system (a clipboard, a composition), so the loop
//! above it runs the same way. Input comes only from `Window.inject*`. Pairs with a headless
//! `gl.Surface`: tests, golden frames and benchmarks on machines without a display session.
const std = @import("std");
const types = @import("event.zig");
const time = @import("time.zig");

/// A window with no window system: a size, a clipboard and a composition, driven only by injection.
pub const Window = struct {
    width: c_int,
    height: c_int,
    maximized: bool = false,
    x: c_int = 0,
    y: c_int = 0,
    /// Where a test says the pointer is on the screen (`Window.injectScreenPointer`); null: not known.
    screen_pointer: ?types.Pos = null,
    /// The platforms' shape: events the OS produced during the last `pump` (never any here).
    events: [0]types.Event = .{},
    event_len: usize = 0,
    dpi_scale: f32 = 1,

    preedit_buf: [256]u8 = undefined,
    preedit_len: usize = 0,
    preedit_cursor: i32 = -1,
    clip: std.ArrayList(u8) = .empty,
    primary: std.ArrayList(u8) = .empty,

    pub fn create(cfg: types.Config) !Window {
        return .{ .width = cfg.width, .height = cfg.height };
    }

    pub fn destroy(self: *Window) void {
        // the buffers were made with the page allocator below
        self.clip.deinit(std.heap.page_allocator);
        self.primary.deinit(std.heap.page_allocator);
    }

    pub fn pump(_: *Window) bool {
        return true;
    }
    pub fn setTitle(_: *Window, _: [:0]const u8) void {}
    pub fn setCursor(_: *Window, _: types.Cursor) void {}
    pub fn setOpacity(_: *Window, _: f32) void {}
    pub fn setDecorations(_: *Window, _: bool) void {}

    /// There is no desktop to draw a frame.
    pub fn serverDecorations(_: *const Window) bool {
        return false;
    }
    pub fn setVsync(_: *Window, _: c_int) void {}
    pub fn beginMove(_: *Window) bool {
        return false;
    }
    pub fn beginResize(_: *Window, _: types.Edge) bool {
        return false;
    }
    pub fn minimize(_: *Window) void {}
    pub fn setMaximized(self: *Window, on: bool) void {
        self.maximized = on;
    }
    pub fn isMaximized(self: *Window) bool {
        return self.maximized;
    }
    pub fn position(self: *Window) types.Pos {
        return .{ .x = self.x, .y = self.y };
    }
    pub fn pointerOnScreen(self: *Window) ?types.Pos {
        return self.screen_pointer;
    }
    pub fn setPosition(self: *Window, x: c_int, y: c_int) void {
        self.x = x;
        self.y = y;
    }
    pub fn setSize(self: *Window, w: c_int, h: c_int) void {
        self.width = w;
        self.height = h;
    }
};

// ---- the module-level calls every platform has -----------------------------------------------------

/// Nothing arrives from outside, so a wait only has to not spin: it sleeps a moment (injected input is
/// delivered at the next poll, and `Window.wait` skips the wait when some is pending).
pub fn waitForMessage(timeout_ms: ?u32) void {
    time.sleepMs(@min(timeout_ms orelse 2, 2));
}
/// No-op: there is no wait to wake.
pub fn wake() void {}

/// No desktop asks for a refresh; always false.
pub fn takeRefreshRequested(_: *Window) bool {
    return false;
}

/// The composition a test set with `setPreedit`, or null.
pub fn imePreedit(win: *Window) ?types.Preedit {
    if (win.preedit_len == 0) return null;
    return .{
        .text = win.preedit_buf[0..win.preedit_len],
        .cursor_begin = win.preedit_cursor,
        .cursor_end = win.preedit_cursor,
    };
}
/// No input method exists, so there is nowhere to place it.
pub fn setImeRect(_: *Window, _: f32, _: f32, _: f32, _: f32) void {}
/// No input method exists to enable.
pub fn setImeEnabled(_: *Window, _: bool) void {}

/// Sets the composition the (absent) input method would report; empty clears it.
pub fn setPreedit(win: *Window, utf8: []const u8, cursor: i32) void {
    const n = @min(utf8.len, win.preedit_buf.len);
    @memcpy(win.preedit_buf[0..n], utf8[0..n]);
    win.preedit_len = n;
    win.preedit_cursor = cursor;
}

/// The clipboard text, or null when it is empty.
pub fn clipboardText(win: *Window) ?[]const u8 {
    return if (win.clip.items.len == 0) null else win.clip.items;
}
/// Replaces the clipboard text.
pub fn setClipboardText(win: *Window, text: []const u8) void {
    win.clip.clearRetainingCapacity();
    win.clip.appendSlice(std.heap.page_allocator, text) catch {};
}
/// The primary-selection text, or null when it is empty.
pub fn primaryText(win: *Window) ?[]const u8 {
    return if (win.primary.items.len == 0) null else win.primary.items;
}
/// Replaces the primary-selection text.
pub fn setPrimaryText(win: *Window, text: []const u8) void {
    win.primary.clearRetainingCapacity();
    win.primary.appendSlice(std.heap.page_allocator, text) catch {};
}
