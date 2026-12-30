const std = @import("std");
const term = @import("term");
const mouse = @import("term_mouse.zig");

const testing = std.testing;

fn expectWheel(events: term.term.MouseEvents, format: term.term.MouseFormat, event: mouse.Event, want: []const u8) !void {
    var buf: [128]u8 = undefined;
    const got = mouse.encodeWheel(&buf, events, format, event) orelse return error.ExpectedWheelReport;
    try testing.expectEqualStrings(want, got);
}

test "wheel presses use SGR cell coordinates and modifiers" {
    try expectWheel(.button, .sgr, .{ .wheel = .up, .col = 2, .row = 1 }, "\x1b[<64;3;2M");
    try expectWheel(.any, .sgr, .{ .wheel = .down, .col = 2, .row = 1 }, "\x1b[<65;3;2M");
    try expectWheel(.normal, .sgr, .{
        .wheel = .up,
        .mods = .{ .shift = true, .alt = true, .ctrl = true },
        .col = 2,
        .row = 1,
    }, "\x1b[<92;3;2M");
    try expectWheel(.button, .sgr, .{ .wheel = .left, .col = 0, .row = 0 }, "\x1b[<66;1;1M");
    try expectWheel(.button, .sgr, .{ .wheel = .right, .col = 0, .row = 0 }, "\x1b[<67;1;1M");
}

test "wheel reports follow the requested event mode and wire format" {
    var buf: [128]u8 = undefined;
    try testing.expect(mouse.encodeWheel(&buf, .none, .sgr, .{ .wheel = .up, .col = 2, .row = 1 }) == null);
    try testing.expect(mouse.encodeWheel(&buf, .x10, .sgr, .{ .wheel = .up, .col = 2, .row = 1 }) == null);

    try expectWheel(.normal, .x10, .{ .wheel = .up, .col = 2, .row = 1 }, &.{ 0x1b, '[', 'M', 96, 35, 34 });
    try expectWheel(.normal, .utf8, .{ .wheel = .up, .col = 2, .row = 1 }, "\x1b[M`#\"");
    try expectWheel(.normal, .urxvt, .{ .wheel = .up, .col = 2, .row = 1 }, "\x1b[96;3;2M");
    try expectWheel(.normal, .sgr_pixels, .{
        .wheel = .up,
        .col = 2,
        .row = 1,
        .pixel_x = 12.4,
        .pixel_y = 7.6,
    }, "\x1b[<64;12;8M");
}

test "legacy coordinates that do not fit are not reported" {
    var buf: [128]u8 = undefined;
    try testing.expect(mouse.encodeWheel(&buf, .normal, .x10, .{ .wheel = .up, .col = 223, .row = 0 }) == null);
}
