//! Ignoring case when a list is narrowed: file names and labels are often not ASCII (`Año.zig`). Text is bytes and need not be valid UTF-8:
//! a byte that does not start a valid sequence is a character of its own, equal only to itself. Pure; nothing is allocated.
const std = @import("std");

/// The lower case form of `c` for the Latin, Greek and Cyrillic letters; any other character as it is.
pub fn lower(c: u21) u21 {
    return switch (c) {
        'A'...'Z', 0xC0...0xD6, 0xD8...0xDE, 0x391...0x3A1, 0x3A3...0x3AB, 0x410...0x42F => c + 32,
        // Latin Extended-A: capital and small alternate, on an even or an odd start
        0x100...0x12F, 0x132...0x137, 0x14A...0x177 => c | 1,
        0x139...0x148, 0x179...0x17E => if (c % 2 == 1) c + 1 else c,
        0x130 => 'i',
        0x178 => 0xFF,
        // Greek with accents, and the final sigma
        0x386 => 0x3AC,
        0x388...0x38A => c + 37,
        0x38C => 0x3CC,
        0x38E, 0x38F => c + 63,
        0x3C2 => 0x3C3,
        0x400...0x40F => c + 80,
        else => c,
    };
}

/// A byte that is not part of a valid sequence, as a character: above every codepoint, so it matches only the same byte.
const stray: u21 = 0x110000;

/// The character that starts at `i.*`, folded to lower case, moving `i` past it. Null at the end.
pub fn next(text: []const u8, i: *usize) ?u21 {
    if (i.* >= text.len) return null;
    const first = text[i.*];
    const n = std.unicode.utf8ByteSequenceLength(first) catch 1;
    if (n > 1 and i.* + n <= text.len) {
        if (std.unicode.utf8Decode(text[i.*..][0..n])) |c| {
            i.* += n;
            return lower(c);
        } else |_| {}
    }
    i.* += 1;
    return if (first < 0x80) lower(first) else stray + first;
}

/// Whether `text` starts with `prefix`, ignoring case.
pub fn startsWith(text: []const u8, prefix: []const u8) bool {
    var t: usize = 0;
    var p: usize = 0;
    while (next(prefix, &p)) |want| {
        if ((next(text, &t) orelse return false) != want) return false;
    }
    return true;
}

/// Whether `needle` is in `haystack`, ignoring case; the empty needle is in every haystack.
pub fn contains(haystack: []const u8, needle: []const u8) bool {
    var at: usize = 0;
    while (true) {
        if (startsWith(haystack[at..], needle)) return true;
        if (next(haystack, &at) == null) return false;
    }
}

test "lower: accented Latin, Greek and Cyrillic capitals; other characters as they are" {
    const pairs = [_][2]u21{
        .{ 'A', 'a' },
        .{ 'Ñ', 'ñ' },
        .{ 'É', 'é' },
        .{ 'Þ', 'þ' },
        .{ 'Ā', 'ā' },
        .{ 'Ĺ', 'ĺ' },
        .{ 'Ł', 'ł' },
        .{ 'Œ', 'œ' },
        .{ 'Š', 'š' },
        .{ 'Ÿ', 'ÿ' },
        .{ 'Ž', 'ž' },
        .{ 'Ω', 'ω' },
        .{ 'Ά', 'ά' },
        .{ 'Ώ', 'ώ' },
        .{ 'ς', 'σ' },
        .{ 'Ж', 'ж' },
        .{ 'Ё', 'ё' },
    };
    for (pairs) |p| {
        try std.testing.expectEqual(p[1], lower(p[0]));
        try std.testing.expectEqual(p[1], lower(p[1]));
    }
    for ([_]u21{ '×', '÷', 'ß', '1', '_', '漢' }) |c| try std.testing.expectEqual(c, lower(c));
}

test "startsWith and contains ignore case, and take any bytes" {
    try std.testing.expect(startsWith("Ñandú.txt", "ñandÚ"));
    try std.testing.expect(!startsWith("ñ", "ñu"));
    try std.testing.expect(contains("src/AÑO.zig", "año"));
    try std.testing.expect(contains("abc", ""));
    try std.testing.expect(!contains("abc", "abcd"));
    try std.testing.expect(contains("a\xffb", "\xff"));
    try std.testing.expect(!contains("ñ", "\xb1")); // half a character is not in it
    try std.testing.expect(!contains("\xc3", "ñ"));
    try std.testing.expect(!contains("", "a"));
}
