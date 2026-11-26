const std = @import("std");
const gris = @import("gris");
const keys = @import("term_keys.zig");

const testing = std.testing;
const none: gris.Mods = .{};
const ctrl: gris.Mods = .{ .ctrl = true };
const alt: gris.Mods = .{ .alt = true };
const shift: gris.Mods = .{ .shift = true };
const ctrl_shift: gris.Mods = .{ .ctrl = true, .shift = true };
const alt_shift: gris.Mods = .{ .alt = true, .shift = true };

const Row = struct { key: gris.Key, mods: gris.Mods, unlocked: keys.Decision, locked: keys.Decision };

test "who a key is for" {
    const rows = [_]Row{
        .{ .key = .k, .mods = alt, .unlocked = .editor, .locked = .program },
        .{ .key = .w, .mods = alt, .unlocked = .editor, .locked = .program },
        .{ .key = .left, .mods = alt, .unlocked = .editor, .locked = .program },
        .{ .key = .right, .mods = alt, .unlocked = .editor, .locked = .program },
        .{ .key = .up, .mods = alt, .unlocked = .editor, .locked = .program },
        .{ .key = .down, .mods = alt, .unlocked = .editor, .locked = .program },
        .{ .key = .n1, .mods = alt, .unlocked = .editor, .locked = .program },
        .{ .key = .n3, .mods = alt_shift, .unlocked = .editor, .locked = .program },
        .{ .key = .b, .mods = alt, .unlocked = .program, .locked = .program },
        .{ .key = .p, .mods = alt, .unlocked = .program, .locked = .program },
        .{ .key = .k, .mods = ctrl, .unlocked = .program, .locked = .program },
        .{ .key = .c, .mods = ctrl, .unlocked = .program, .locked = .program },
        .{ .key = .q, .mods = ctrl, .unlocked = .program, .locked = .program },
        .{ .key = .s, .mods = ctrl, .unlocked = .program, .locked = .program },
        .{ .key = .escape, .mods = none, .unlocked = .program, .locked = .program },
        .{ .key = .f1, .mods = none, .unlocked = .program, .locked = .program },
        .{ .key = .delete, .mods = none, .unlocked = .program, .locked = .program },
        .{ .key = .delete, .mods = ctrl, .unlocked = .program, .locked = .program },
        .{ .key = .delete, .mods = ctrl_shift, .unlocked = .toggle_lock, .locked = .toggle_lock },
        .{ .key = .v, .mods = ctrl_shift, .unlocked = .paste, .locked = .paste },
        .{ .key = .c, .mods = ctrl_shift, .unlocked = .copy, .locked = .copy },
    };
    for (rows) |row| {
        errdefer std.debug.print("key {s} ctrl={} alt={} shift={}\n", .{ @tagName(row.key), row.mods.ctrl, row.mods.alt, row.mods.shift });
        try testing.expectEqual(row.unlocked, keys.route(row.key, row.mods, false));
        try testing.expectEqual(row.locked, keys.route(row.key, row.mods, true));
    }
}

fn sends(expected: ?[]const u8, key: gris.Key, mods: gris.Mods, app_cursor: bool, char: u21) !void {
    var buf: [16]u8 = undefined;
    const got = keys.encodeKey(&buf, key, mods, app_cursor, char);
    if (expected) |want| return testing.expectEqualStrings(want, got orelse return error.SentNothing);
    try testing.expect(got == null);
}

test "keys send what xterm sends" {
    try sends("\x1b[A", .up, none, false, 0);
    try sends("\x1bOA", .up, none, true, 0);
    try sends("\x1b[1;5C", .right, ctrl, true, 0);
    try sends("\x1b[H", .home, none, false, 0);
    try sends("\x1b[3~", .delete, none, false, 0);
    try sends("\x1b[6~", .page_down, none, false, 0);
    try sends("\x1b[24~", .f12, none, false, 0);
    try sends("\x1bOP", .f1, none, false, 0);
    try sends("\r", .enter, none, false, 0);
    try sends("\t", .tab, none, false, 0);
    try sends("\x1b[Z", .tab, shift, false, 0);
    try sends("\x7f", .backspace, none, false, 0);
    try sends("\x08", .backspace, ctrl, false, 0);
    try sends("\x1b", .escape, none, false, 0);
    try sends("\x03", .c, ctrl, false, 'c');
    try sends("\x11", .q, ctrl, false, 'q');
    try sends("\x00", .space, ctrl, false, ' ');
    try sends("\x1f", .n7, ctrl, false, '/');
    try sends("\x1bb", .b, alt, false, 'b');
    try sends("\x1bK", .k, alt_shift, false, 'k');
    try sends("\x1b\r", .enter, alt, false, 0);
    // a plain letter or space arrives as a text event, not here
    try sends(null, .a, none, false, 'a');
    try sends(null, .a, shift, false, 'a');
    try sends(null, .space, none, false, ' ');
}

test "text is sent as UTF-8; control codes and surrogates are not text" {
    var buf: [4]u8 = undefined;
    try testing.expectEqualStrings("a", keys.encodeText(&buf, 'a').?);
    try testing.expectEqualStrings("é", keys.encodeText(&buf, 0xe9).?);
    try testing.expect(keys.encodeText(&buf, 3) == null);
    try testing.expect(keys.encodeText(&buf, 0x7f) == null);
    try testing.expect(keys.encodeText(&buf, 0xd800) == null);
}
