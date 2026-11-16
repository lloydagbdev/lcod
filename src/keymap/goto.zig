//! What the go-to-line prompt accepts: a line number, or a line and a column, 1-based as the status bar shows them. Host code (pure).
const std = @import("std");

/// A place in the text, 0-based, as the core's `to_line_col` motion wants it.
pub const Place = struct { line: usize, col: usize };

/// `12` is line 12, column 1; `12:5` is line 12, column 5; blanks around are ignored. Null for anything else: no digits, a zero or negative line,
/// a column of zero, a sign, text after the numbers, a number too big for a `usize`. (The core clamps a place past the end of the text.)
pub fn parse(text: []const u8) ?Place {
    _ = text;
    return null; // TODO
}

const testing = std.testing;

test "a line, or a line and a column, 1-based" {
    try testing.expectEqual(Place{ .line = 11, .col = 0 }, parse("12").?);
    try testing.expectEqual(Place{ .line = 0, .col = 0 }, parse("1").?);
    try testing.expectEqual(Place{ .line = 11, .col = 4 }, parse("12:5").?);
    try testing.expectEqual(Place{ .line = 2, .col = 0 }, parse("  3  ").?);
    try testing.expectEqual(Place{ .line = 2, .col = 6 }, parse(" 3 : 7 ").?);
}

test "anything else is refused" {
    for ([_][]const u8{ "", " ", "abc", "0", "0:3", "3:0", "-3", "+3", "3:", ":3", "3:4:5", "3x", "3 4", "3.5", "99999999999999999999999" }) |bad| {
        try testing.expect(parse(bad) == null);
    }
}
