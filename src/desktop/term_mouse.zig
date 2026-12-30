//! Pure encoding of terminal mouse reports. The desktop knows where the pointer is; this file knows the
//! protocols the program asked for through `term.term.Modes`. Wheel reports are presses, as in xterm and Ghostty.
const std = @import("std");
const gris = @import("gris");
const term = @import("term");

pub const Wheel = enum { up, down, left, right };

pub const Event = struct {
    wheel: Wheel,
    mods: gris.Mods = .{},
    /// Zero-based cell in the visible terminal grid.
    col: u16,
    row: u16,
    /// Pointer position relative to the grid's top-left, in pixels. Used by SGR pixel reporting.
    pixel_x: f32 = 0,
    pixel_y: f32 = 0,
};

/// The bytes for one wheel press, or null when this mode does not report wheels. Cell coordinates are
/// one-based on the wire. `buf` must have room for the largest report (SGR pixel coordinates).
pub fn encodeWheel(buf: *[128]u8, events: term.term.MouseEvents, format: term.term.MouseFormat, event: Event) ?[]const u8 {
    // DECSET 9 is X10 button presses only. The other modes accept a wheel press; normal/button/any
    // differ only for motion and releases, which this function does not encode.
    if (events == .none or events == .x10) return null;

    var button: u8 = switch (event.wheel) {
        .up => 64,
        .down => 65,
        .left => 66,
        .right => 67,
    };
    if (event.mods.shift) button += 4;
    if (event.mods.alt) button += 8;
    if (event.mods.ctrl) button += 16;

    const col = @as(u32, event.col) + 1;
    const row = @as(u32, event.row) + 1;
    switch (format) {
        .x10 => {
            // The legacy byte encoding has room for coordinates 1..223.
            if (event.col > 222 or event.row > 222) return null;
            buf[0] = 0x1b;
            buf[1] = '[';
            buf[2] = 'M';
            buf[3] = @intCast(32 + button);
            buf[4] = @intCast(32 + col);
            buf[5] = @intCast(32 + row);
            return buf[0..6];
        },
        .utf8 => {
            buf[0] = 0x1b;
            buf[1] = '[';
            buf[2] = 'M';
            var at: usize = 3;
            at += putCodepoint(buf[at..], @intCast(32 + button)) orelse return null;
            at += putCodepoint(buf[at..], @intCast(32 + col)) orelse return null;
            at += putCodepoint(buf[at..], @intCast(32 + row)) orelse return null;
            return buf[0..at];
        },
        .sgr => return std.fmt.bufPrint(buf, "\x1b[<{d};{d};{d}M", .{ button, col, row }) catch null,
        .urxvt => return std.fmt.bufPrint(buf, "\x1b[{d};{d};{d}M", .{ 32 + button, col, row }) catch null,
        .sgr_pixels => return std.fmt.bufPrint(buf, "\x1b[<{d};{d};{d}M", .{
            button,
            pixel(event.pixel_x),
            pixel(event.pixel_y),
        }) catch null,
    }
}

fn putCodepoint(out: []u8, cp: u21) ?usize {
    var encoded: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &encoded) catch return null;
    @memcpy(out[0..n], encoded[0..n]);
    return n;
}

/// SGR pixels are terminal pixels, not cells. Keep malformed or wildly large input from trapping a cast.
fn pixel(value: f32) i32 {
    if (!std.math.isFinite(value)) return 0;
    const rounded = @round(@as(f64, value));
    const lo: f64 = @floatFromInt(std.math.minInt(i32));
    const hi: f64 = @floatFromInt(std.math.maxInt(i32));
    if (rounded <= lo) return std.math.minInt(i32);
    if (rounded >= hi) return std.math.maxInt(i32);
    return @intFromFloat(rounded);
}
