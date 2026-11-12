//! The only place the library reads the environment or the command line. Every switch is listed here;
//! `run` calls `apply` once, so a `Config` the app wrote is what runs unless one of these is set.
//!
//!     <P>_HEADLESS=1              no window system; draw offscreen          Config.headless
//!     <P>_SHOT=out.ppm            write the last frame as a PPM             Config.screenshot
//!     <P>_SCALE=1.5               Wayland: force a scale                    Config.scale_override
//!     <P>_LINUX_BACKEND=x11       x11 | wayland | auto                      Config.linux_backend
//!
//! `<P>` is `Config.env_prefix` (`GRIS` unless the app sets its own).
//!
//! `--frames N` is not read by the library: an app that wants it calls `framesArg` in its own `main`.
const std = @import("std");
const config = @import("config.zig");

/// The value of the switch `<prefix>_<name>`, or null when it is not set (or the name is too long to look up).
fn switchValue(prefix: []const u8, comptime name: []const u8) ?[:0]const u8 {
    var buf: [96]u8 = undefined;
    const key = std.fmt.bufPrintSentinel(&buf, "{s}_{s}", .{ prefix, name }, 0) catch return null;
    const v = std.c.getenv(key.ptr) orelse return null;
    return std.mem.span(v);
}

/// Applies the `<prefix>_*` environment switches to `cfg` in place.
pub fn apply(cfg: *config.Config) void {
    const p = cfg.env_prefix;
    if (switchValue(p, "HEADLESS") != null) cfg.headless = true;
    if (switchValue(p, "SHOT")) |path| cfg.screenshot = path;
    if (switchValue(p, "SCALE")) |v| cfg.scale_override = std.fmt.parseFloat(f32, v) catch cfg.scale_override;
    if (switchValue(p, "LINUX_BACKEND")) |v| {
        if (std.meta.stringToEnum(config.LinuxBackend, v)) |b| cfg.linux_backend = b;
    }
}

/// `--frames N` from the command line, or null.
pub fn framesArg(args: std.process.Args, gpa: std.mem.Allocator) ?u64 {
    var it = std.process.Args.Iterator.initAllocator(args, gpa) catch return null;
    defer it.deinit();
    _ = it.next();
    while (it.next()) |a| {
        if (std.mem.eql(u8, a, "--frames")) {
            return std.fmt.parseInt(u64, it.next() orelse return null, 10) catch null;
        }
    }
    return null;
}

test "apply leaves a config alone when nothing is set" {
    var cfg: config.Config = .{};
    const before = cfg;
    apply(&cfg);
    // the test environment sets none of the GRIS_* switches
    try std.testing.expectEqual(before.headless, cfg.headless);
    try std.testing.expectEqual(before.scale_override, cfg.scale_override);
}

test "the prefix is the app's: a switch under another prefix is not read" {
    var cfg: config.Config = .{ .env_prefix = "A_PREFIX_NOBODY_SETS" };
    apply(&cfg);
    try std.testing.expect(!cfg.headless);
    // a prefix too long for the lookup buffer reads nothing rather than overflowing
    const too_long: [200]u8 = @splat('X');
    var long: config.Config = .{ .env_prefix = &too_long };
    apply(&long);
    try std.testing.expect(!long.headless);
}
