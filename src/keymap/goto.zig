//! What the go-to-line prompt accepts: a line number, or a line and a column, 1-based as the status bar shows them. Host code (pure).
const std = @import("std");

/// A place in the text, 0-based, as the core's `to_line_col` motion wants it.
pub const Place = struct { line: usize, col: usize };

/// `12` is line 12, column 1; `12:5` is line 12, column 5; blanks around are ignored. Null for anything else: no digits, a zero or negative line,
/// a column of zero, a sign, text after the numbers, a number too big for a `usize`. (The core clamps a place past the end of the text.)
pub fn parse(text: []const u8) ?Place {
    const blanks = " \t\r\n";
    var rest = std.mem.trim(u8, text, blanks);
    if (rest.len == 0) return null;

    const line_end = digitEnd(rest);
    if (line_end == 0) return null;
    const line = std.fmt.parseInt(usize, rest[0..line_end], 10) catch return null;
    if (line == 0) return null;
    rest = std.mem.trimStart(u8, rest[line_end..], blanks);
    if (rest.len == 0) return .{ .line = line - 1, .col = 0 };

    if (rest[0] != ':') return null;
    rest = std.mem.trimStart(u8, rest[1..], blanks);
    const col_end = digitEnd(rest);
    if (col_end == 0) return null;
    const col = std.fmt.parseInt(usize, rest[0..col_end], 10) catch return null;
    if (col == 0) return null;
    rest = std.mem.trimStart(u8, rest[col_end..], blanks);
    if (rest.len != 0) return null;

    return .{ .line = line - 1, .col = col - 1 };
}

/// Where the digits at the start of `text` end.
fn digitEnd(text: []const u8) usize {
    var i: usize = 0;
    while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
    return i;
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
