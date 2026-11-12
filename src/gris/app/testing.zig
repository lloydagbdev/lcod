//! Test helpers for apps: a headless engine stepped by hand, with the user's actions as plain calls. It is
//! the same loop `run` uses; only the waiting is skipped and the input is injected through the context.
const std = @import("std");
const run = @import("run.zig");
const config = @import("config.zig");
const context = @import("context.zig");
const keys = @import("../input/keys.zig");

/// The loop as parts: create, step, destroy.
pub const Engine = run.Engine;

/// A headless engine for `App`, driven one `step` at a time:
///
///     var app: App = .{};
///     var d = try gris.testing.Driver(App).init(&app, 800, 600);
///     defer d.deinit();
///     d.click(120, 40);
///     d.key(.escape, .{});
///     d.step();
///     try std.testing.expect(d.cx().quit_requested);
pub fn Driver(comptime App: type) type {
    return struct {
        const Self = @This();

        e: *Engine,
        app: *App,

        /// A driver for `app` in a headless `width` x `height` window; skips the test where there is no EGL
        /// or font.
        pub fn init(app: *App, width: c_int, height: c_int) !Self {
            return initConfig(app, .{ .width = width, .height = height });
        }

        /// `error.SkipZigTest` where there is no EGL or no usable font (the test cannot run, which is not a
        /// failure).
        pub fn initConfig(app: *App, cfg: config.Config) !Self {
            var c = cfg;
            c.headless = true;
            const e = Engine.create(
                std.testing.allocator,
                c,
                .{ .stepping = true },
            ) catch return error.SkipZigTest;
            var d: Self = .{ .e = e, .app = app };
            d.step(); // the first frame settles the size
            return d;
        }

        /// Destroys the engine the driver made.
        pub fn deinit(d: *Self) void {
            d.e.destroy();
        }

        /// The engine's context, for direct calls or inspection.
        pub fn cx(d: *Self) *context.Context {
            return &d.e.cx;
        }

        /// Runs one turn of the loop with the app.
        pub fn step(d: *Self) void {
            _ = d.e.step(App, d.app);
        }

        // ---- the user ----

        /// Presses and releases `k` with `mods`, as the user would.
        pub fn key(d: *Self, k: keys.Key, mods: keys.Mods) void {
            d.cx().injectKey(k, mods, .press);
            d.cx().injectKey(k, mods, .release);
        }

        /// Types `utf8` as committed text.
        pub fn text(d: *Self, utf8: []const u8) void {
            d.cx().injectText(utf8);
        }

        /// Moves the pointer to `(x, y)`.
        pub fn moveTo(d: *Self, x: f32, y: f32) void {
            d.cx().injectMove(x, y);
        }

        /// Presses the left button.
        pub fn press(d: *Self) void {
            d.cx().injectButton(.left, true);
        }

        /// Releases the left button.
        pub fn release(d: *Self) void {
            d.cx().injectButton(.left, false);
        }

        /// Move, press and release over three frames, as a person's click arrives.
        pub fn click(d: *Self, x: f32, y: f32) void {
            d.moveTo(x, y);
            d.step();
            d.press();
            d.step();
            d.release();
            d.step();
        }

        /// The colour of the last drawn frame at a logical pixel.
        pub fn pixel(d: *Self, x: usize, y: usize) ![4]u8 {
            const w: usize = @intCast(d.e.fb.w);
            const h: usize = @intCast(d.e.fb.h);
            const px = try std.testing.allocator.alloc(u8, w * h * 4);
            defer std.testing.allocator.free(px);
            try d.e.readPixels(px);
            return px[(y * w + x) * 4 ..][0..4].*;
        }
    };
}
