//! Which palette colour a syntax class has under a style (`keymap.SyntaxStyle`): the terminal editor's table. Indices 1 to 6 are the palette's
//! red, green, yellow, blue, magenta and cyan, so every hue follows the terminal's theme; 8 is the palette's grey, for comments.
const std = @import("std");
const editor = @import("editor");
const keymap = @import("keymap");

/// The palette index for `class` under `style`, or null when the class keeps the terminal's text colour.
///
/// - A comment is always 8 (the dim grey; the caller makes it italic).
/// - `plain`, `variable` and `punctuation` are never coloured.
/// - `.none` colours nothing else.
/// - `.quiet` colours only keyword, string and number, from the variant's row of `table`.
/// - `.rich` also colours function, type and operator.
/// - A variant outside 1 to `keymap.SyntaxStyle`'s range is treated as 1 (no panic).
pub fn paletteIndex(style: keymap.SyntaxStyle, class: editor.SyntaxClass) ?u8 {
    // The table's columns, in its order. The comment is the palette's grey under every style, so it is answered here too.
    const column: usize = switch (class) {
        .comment => return 8,
        .keyword => 0,
        .string => 1,
        .number => 2,
        .function => 3,
        .type => 4,
        .operator => 5,
        .plain, .variable, .punctuation => return null,
    };
    switch (style.density) {
        .none => return null,
        // Quiet colours the first three columns only: keyword, string and number.
        .quiet => if (column > 2) return null,
        .rich => {},
    }
    // A variant outside the range (0, or past the last) is variant 1.
    const variant: u8 = if (style.variant >= 1 and style.variant <= keymap.variants_count) style.variant else 1;
    return keymap.syntax_table[variant - 1][column];
}

const Class = editor.SyntaxClass;

test "variant 1, the default, is the Ayu arrangement: keyword and operator red (the warm one), string green, number magenta, function yellow, type blue" {
    const s: keymap.SyntaxStyle = .{ .density = .rich, .variant = 1 };
    try std.testing.expectEqual(@as(?u8, 1), paletteIndex(s, .keyword));
    try std.testing.expectEqual(@as(?u8, 2), paletteIndex(s, .string));
    try std.testing.expectEqual(@as(?u8, 5), paletteIndex(s, .number));
    try std.testing.expectEqual(@as(?u8, 3), paletteIndex(s, .function));
    try std.testing.expectEqual(@as(?u8, 4), paletteIndex(s, .type));
    try std.testing.expectEqual(@as(?u8, 1), paletteIndex(s, .operator));
}

test "the six variants are the table in the user guide" {
    const want = [_][6]u8{
        .{ 1, 2, 5, 3, 4, 1 }, .{ 4, 2, 5, 3, 6, 1 }, .{ 3, 2, 5, 4, 6, 1 },
        .{ 6, 3, 5, 2, 4, 1 }, .{ 1, 2, 3, 4, 5, 6 }, .{ 2, 3, 1, 5, 4, 6 },
    };
    try std.testing.expectEqual(@as(usize, keymap.variants_count), want.len);
    for (want, 1..) |row, v| {
        const s: keymap.SyntaxStyle = .{ .density = .rich, .variant = @intCast(v) };
        const classes = [_]Class{ .keyword, .string, .number, .function, .type, .operator };
        for (classes, row) |class, index| try std.testing.expectEqual(@as(?u8, index), paletteIndex(s, class));
    }
}

test "a comment is the dim grey under every style; plain, variable and punctuation are never coloured" {
    for ([_]keymap.SyntaxDensity{ .quiet, .rich, .none }) |d| {
        for (1..keymap.variants_count + 1) |v| {
            const s: keymap.SyntaxStyle = .{ .density = d, .variant = @intCast(v) };
            try std.testing.expectEqual(@as(?u8, 8), paletteIndex(s, .comment));
            for ([_]Class{ .plain, .variable, .punctuation }) |c| try std.testing.expectEqual(@as(?u8, null), paletteIndex(s, c));
        }
    }
}

test "none colours only the comment" {
    for (1..keymap.variants_count + 1) |v| {
        const s: keymap.SyntaxStyle = .{ .density = .none, .variant = @intCast(v) };
        for ([_]Class{ .keyword, .string, .number, .function, .type, .operator }) |c| {
            try std.testing.expectEqual(@as(?u8, null), paletteIndex(s, c));
        }
    }
}

test "quiet colours keyword, string and number, and leaves function, type and operator alone" {
    for (1..keymap.variants_count + 1) |v| {
        const s: keymap.SyntaxStyle = .{ .density = .quiet, .variant = @intCast(v) };
        for ([_]Class{ .keyword, .string, .number }) |c| try std.testing.expect(paletteIndex(s, c) != null);
        for ([_]Class{ .function, .type, .operator }) |c| try std.testing.expectEqual(@as(?u8, null), paletteIndex(s, c));
    }
    // and quiet gives the same hues as rich for the three it colours
    for (1..keymap.variants_count + 1) |v| {
        const q: keymap.SyntaxStyle = .{ .density = .quiet, .variant = @intCast(v) };
        const r: keymap.SyntaxStyle = .{ .density = .rich, .variant = @intCast(v) };
        for ([_]Class{ .keyword, .string, .number }) |c| try std.testing.expectEqual(paletteIndex(r, c), paletteIndex(q, c));
    }
}

test "in a variant no two coloured classes share a hue, except keyword and operator, and none is black, white or the comment grey" {
    const classes = [_]Class{ .keyword, .string, .number, .function, .type, .operator };
    for (1..keymap.variants_count + 1) |v| {
        const s: keymap.SyntaxStyle = .{ .density = .rich, .variant = @intCast(v) };
        // Ayu gives a keyword and an operator the same warm hue (variant 1), the one pair allowed to agree; all else must differ.
        for (classes, 0..) |a, i| {
            const index = paletteIndex(s, a).?;
            try std.testing.expect(index >= 1 and index <= 6);
            for (classes[i + 1 ..]) |b| {
                if (a == .keyword and b == .operator) continue;
                try std.testing.expect(index != paletteIndex(s, b).?);
            }
        }
    }
}

test "a variant outside the range is variant 1, and every class has an answer without a panic" {
    const one: keymap.SyntaxStyle = .{ .density = .rich, .variant = 1 };
    for ([_]u8{ 0, 7, 100, 255 }) |v| {
        const s: keymap.SyntaxStyle = .{ .density = .rich, .variant = v };
        for (std.enums.values(Class)) |c| try std.testing.expectEqual(paletteIndex(one, c), paletteIndex(s, c));
    }
}
