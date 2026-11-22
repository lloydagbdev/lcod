//! A check to make before handing a `.zon` text to `std.zon`: its parser (`std.zig.Ast.parse`) recurses several frames per level of nesting on whatever the text says, and overflows the
//! stack at around 2 000 levels (measured in Debug: 1 000 nested `.{` are refused, 2 000 crash the process). A configuration file is a few levels deep, so a bound far below that costs nothing
//! and keeps a broken or hostile file from taking the editor down (AGENTS.md rule 5: any bytes in, no panic out).
const std = @import("std");

/// How deep brackets may nest in a `.zon` the editor reads: a settings or launch file is two or three levels; 64 is far more than it needs and far less than the parser can take.
pub const max_nesting: usize = 64;

/// True when the brackets (`{`, `(`, `[`) of `text` nest deeper than `max_nesting`. A cheap pass, no allocation. String literals (with `\` escapes) and `//` comments are skipped, so their
/// brackets do not count; a closing bracket with nothing open is ignored (the real parser says what is wrong with it).
pub fn nestsTooDeep(text: []const u8) bool {
    var depth: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        switch (text[i]) {
            '"' => {
                i += 1;
                while (i < text.len) : (i += 1) {
                    if (text[i] == '\\') {
                        i += 1; // the escaped byte cannot be the closing quote
                        continue;
                    }
                    if (text[i] == '"') break;
                }
            },
            '/' => {
                if (i + 1 < text.len and text[i + 1] == '/') {
                    i += 2;
                    while (i < text.len and text[i] != '\n') i += 1;
                    continue;
                }
            },
            '{', '(', '[' => {
                depth += 1;
                if (depth > max_nesting) return true;
            },
            '}', ')', ']' => {
                if (depth > 0) depth -= 1;
            },
            else => {},
        }
        i += 1;
    }
    return false;
}

const testing = std.testing;

fn nested(gpa: std.mem.Allocator, open: u8, close: u8, n: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendNTimes(gpa, open, n);
    try out.appendNTimes(gpa, close, n);
    return out.toOwnedSlice(gpa);
}

test "nesting up to max_nesting is fine, one more is too deep, of every kind of bracket" {
    for ([_][2]u8{ .{ '{', '}' }, .{ '(', ')' }, .{ '[', ']' } }) |pair| {
        const ok = try nested(testing.allocator, pair[0], pair[1], max_nesting);
        defer testing.allocator.free(ok);
        try testing.expect(!nestsTooDeep(ok));
        const deep = try nested(testing.allocator, pair[0], pair[1], max_nesting + 1);
        defer testing.allocator.free(deep);
        try testing.expect(nestsTooDeep(deep));
    }
    const huge = try nested(testing.allocator, '{', '}', 1_000_000);
    defer testing.allocator.free(huge);
    try testing.expect(nestsTooDeep(huge));
}

test "brackets in strings and comments do not count; a stray closer is ignored" {
    const gpa = testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    try text.appendSlice(gpa, ".{ .a = \"");
    try text.appendNTimes(gpa, '{', 500);
    try text.appendSlice(gpa, "\\\"{{{{\", // ");
    try text.appendNTimes(gpa, '(', 500);
    try text.appendSlice(gpa, "\n }");
    try testing.expect(!nestsTooDeep(text.items));
    try testing.expect(!nestsTooDeep("}}}}]]]))))"));
    try testing.expect(!nestsTooDeep(""));
    try testing.expect(!nestsTooDeep("\"unterminated {{{{"));
}
