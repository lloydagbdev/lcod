//! Finding the partner of a bracket or a quote by reading the text alone: what the editor does where the syntax tree has no answer (a file with no
//! grammar, one over the size the parser takes, a first parse that has not finished yet). With a tree, `syntax.structure` answers and is better: it
//! knows a bracket in a string or a comment from a real one. Here a bracket is a byte, whatever is around it.
//!
//! Pure: a slice and an offset in, an answer out. Every byte is looked at as a byte, so nothing depends on the text being valid UTF-8 (the delimiters are
//! ASCII, and no byte of a multi-byte character is).
const std = @import("std");

/// How far, in bytes, the search for a partner goes from the delimiter: a file with a pair farther apart than this has no match shown. It bounds the
/// work done each time the caret lands next to a bracket in a huge file with no tree.
pub const scan_limit: usize = 64 * 1024;

/// The two delimiters found, as byte offsets of the opener and the closer (for a quote, the first and the second).
pub const Match = struct { open: usize, close: usize };

/// The partner of the delimiter at the caret: the byte at `caret` is tried first, then the byte before it (so a caret between `)` and `(` pairs the
/// `(`, and a caret after the last `)` of a line pairs that one). The delimiters are `()`, `[]`, `{}`, `<>`, and the quotes `"`, `'` and a backtick.
///
/// - A bracket looks for its partner in the text on the proper side, counting only brackets of its own kind (so `( [ ) ]` pairs the parentheses
///   and ignores the other kind), and stops at `scan_limit` bytes. `<` and `>` pair only when both are on one line, so a comparison in a long
///   expression does not look for a partner across the file.
/// - A quote pairs within its line. Counting from the line's start, the quotes of its kind that are not escaped (a backslash before it, counting a
///   run of backslashes: an odd run escapes) alternate opener, closer. A quote with no partner on its line has none.
/// - A delimiter with no partner is skipped, and the byte before the caret is tried: `)` with nothing to close, then null if that has none either.
/// - Null for a caret that is not next to a delimiter, past the end of the text, or in empty text.
pub fn find(text: []const u8, caret: usize) ?Match {
    if (caret < text.len) {
        if (partnerAt(text, caret)) |m| return m;
    }
    // A caret just past the closer of a line (`f(x)` with the caret after the `)`) has no byte at the caret.
    if (caret > 0 and caret - 1 < text.len) {
        if (partnerAt(text, caret - 1)) |m| return m;
    }
    return null;
}

/// Where the bracket that the closer `closer` (`)`, `]` or `}`) would close opens: the offset of the nearest unmatched opener of the same kind
/// before `at` (the byte at `at` and after are not looked at). Only brackets of that kind are counted, so `( [ )` has its `(` and ignores the `[`;
/// a closer of the same kind met on the way back is skipped together with its opener (`{ { } |` finds the first `{`). It looks back at most
/// `scan_limit` bytes. Null for a `closer` that is not one of the three, or when nothing is open.
pub fn openerBefore(text: []const u8, at: usize, closer: u8) ?usize {
    const kind: Kind = switch (closer) {
        ')' => .{ .open = '(', .close = ')' },
        ']' => .{ .open = '[', .close = ']' },
        '}' => .{ .open = '{', .close = '}' },
        else => return null,
    };
    if (at > text.len) return null; // a caret past the end has no text to read
    var depth: usize = 1;
    var i = at;
    while (i > 0) {
        i -= 1;
        if (at - i > scan_limit) return null;
        const ch = text[i];
        if (ch == kind.close) {
            depth += 1; // a pair of the same kind that is already closed
        } else if (ch == kind.open) {
            depth -= 1;
            if (depth == 0) return i;
        }
    }
    return null;
}

/// The two delimiters of a bracket kind.
const Kind = struct { open: u8, close: u8 };

fn kindOf(ch: u8) ?Kind {
    return switch (ch) {
        '(' => .{ .open = '(', .close = ')' },
        '[' => .{ .open = '[', .close = ']' },
        '{' => .{ .open = '{', .close = '}' },
        '<' => .{ .open = '<', .close = '>' },
        ')' => .{ .open = '(', .close = ')' },
        ']' => .{ .open = '[', .close = ']' },
        '}' => .{ .open = '{', .close = '}' },
        '>' => .{ .open = '<', .close = '>' },
        else => null,
    };
}

fn isQuote(ch: u8) bool {
    return ch == '"' or ch == '\'' or ch == '`';
}

/// The partner of the delimiter byte at `at`, or null when that byte is not a delimiter or has no partner.
fn partnerAt(text: []const u8, at: usize) ?Match {
    const ch = text[at];
    if (isQuote(ch)) return quotePartner(text, at, ch);
    const kind = kindOf(ch) orelse return null;
    // `<` and `>` pair only within one line: a comparison must not reach across the file.
    const one_line = ch == '<' or ch == '>';
    if (ch == kind.open) return scanForward(text, at, kind, one_line);
    return scanBackward(text, at, kind, one_line);
}

/// From an opener, look forward for the closer that brings the depth back to zero.
fn scanForward(text: []const u8, start: usize, kind: Kind, one_line: bool) ?Match {
    var depth: usize = 1;
    var at = start + 1;
    while (at < text.len and at - start <= scan_limit) : (at += 1) {
        const ch = text[at];
        if (one_line and ch == '\n') return null;
        if (ch == kind.open) {
            depth += 1;
        } else if (ch == kind.close) {
            depth -= 1;
            if (depth == 0) return .{ .open = start, .close = at };
        }
    }
    return null;
}

/// From a closer, look backward for the opener that brings the depth back to zero.
fn scanBackward(text: []const u8, start: usize, kind: Kind, one_line: bool) ?Match {
    var depth: usize = 1;
    var at = start;
    while (at > 0) {
        at -= 1;
        if (start - at > scan_limit) return null;
        const ch = text[at];
        if (one_line and ch == '\n') return null;
        if (ch == kind.close) {
            depth += 1;
        } else if (ch == kind.open) {
            depth -= 1;
            if (depth == 0) return .{ .open = at, .close = start };
        }
    }
    return null;
}

/// The other quote of the same kind on the line: `at` opens when an even number of its kind precedes it there, and closes when odd.
fn quotePartner(text: []const u8, at: usize, quote: u8) ?Match {
    const start = lineStart(text, at);
    if (escaped(text, start, at)) return null; // escaped quotes are text, not delimiters
    var before: usize = 0;
    var i = start;
    while (i < at) : (i += 1) {
        if (text[i] == quote and !escaped(text, start, i)) before += 1;
    }
    if (before % 2 == 0) {
        var j = at + 1;
        while (j < text.len and text[j] != '\n' and j - at <= scan_limit) : (j += 1) {
            if (text[j] == quote and !escaped(text, start, j)) return .{ .open = at, .close = j };
        }
    } else {
        var j = at;
        while (j > start) {
            j -= 1;
            if (at - j > scan_limit) break;
            if (text[j] == quote and !escaped(text, start, j)) return .{ .open = j, .close = at };
        }
    }
    return null;
}

/// The first byte of the line holding `at` (lines end at `\n`).
fn lineStart(text: []const u8, at: usize) usize {
    var i = at;
    while (i > 0 and text[i - 1] != '\n') : (i -= 1) {}
    return i;
}

/// Whether the byte at `at` is escaped: an odd run of backslashes before it, counted back no farther than `start`.
fn escaped(text: []const u8, start: usize, at: usize) bool {
    var i = at;
    while (i > start and text[i - 1] == '\\') : (i -= 1) {}
    return (at - i) % 2 == 1;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn expectMatch(text: []const u8, caret: usize, open: usize, close: usize) !void {
    const m = find(text, caret) orelse {
        std.debug.print("no match in \"{s}\" at {d}\n", .{ text, caret });
        return error.TestUnexpectedResult;
    };
    try testing.expectEqual(open, m.open);
    try testing.expectEqual(close, m.close);
}

test "each kind of bracket finds its partner from the opener and from the closer" {
    for ([_][]const u8{ "(abc)", "[abc]", "{abc}", "<abc>" }) |t| {
        try expectMatch(t, 0, 0, 4); // the caret before the opener
        try expectMatch(t, 1, 0, 4); // after the opener: the byte before it
        try expectMatch(t, 4, 0, 4); // before the closer
        try expectMatch(t, 5, 0, 4); // after the closer
    }
}

test "the byte at the caret comes first, then the one before it" {
    try expectMatch("(a)(b)", 3, 3, 5); // between `)` and `(`: the `(` after the caret
    try expectMatch("f(x)", 4, 1, 3); // after the last `)`
    try expectMatch("f(x) ", 2, 1, 3); // `x` is not a delimiter: the `(` before the caret
    try testing.expect(find("f(x) g", 5) == null); // `g` and the space: no delimiter near
}

test "nesting counts only brackets of the same kind" {
    try expectMatch("((a)(b))", 0, 0, 7);
    try expectMatch("((a)(b))", 1, 1, 3);
    try expectMatch("((a)(b))", 7, 0, 7);
    try expectMatch("( [ ) ]", 0, 0, 4); // the other kind is ignored
    try expectMatch("{ ( } )", 0, 0, 4);
}

test "an unmatched bracket has no partner, and a caret next to nothing has none" {
    try testing.expect(find("(abc", 0) == null);
    try testing.expect(find("abc)", 3) == null);
    try testing.expect(find("abc", 1) == null);
    try testing.expect(find("", 0) == null);
    try testing.expect(find("(a)", 99) == null); // past the end
    // `)` at the caret with nothing to close: the byte before the caret is tried, and that `)` has its partner
    try expectMatch("(a))", 3, 0, 2);
    try testing.expect(find("(a))", 4) == null); // after the unmatched one: it is the only byte next to the caret
}

test "angle brackets pair only on one line" {
    try expectMatch("a <b> c", 2, 2, 4);
    try testing.expect(find("if a <\nb> c", 5) == null);
    try expectMatch("List<List<u8>>", 4, 4, 13);
    try expectMatch("List<List<u8>>", 9, 9, 12);
}

test "quotes pair within their line, and the first is the opener" {
    try expectMatch("x = \"ab\";", 4, 4, 7);
    try expectMatch("x = \"ab\";", 7, 4, 7); // from the closer
    try expectMatch("x = \"ab\";", 8, 4, 7); // after it
    try expectMatch("a 'b' 'c'", 2, 2, 4);
    try expectMatch("a 'b' 'c'", 6, 6, 8); // the third and fourth alternate: the second pair
    try expectMatch("`code`", 0, 0, 5);
    try testing.expect(find("x = \"ab\n\";", 4) == null); // the string does not end on the line
}

test "an escaped quote does not count, and a run of backslashes escapes only when odd" {
    try expectMatch("\"a\\\"b\"", 0, 0, 5); // "a\"b": the escaped one is skipped
    try expectMatch("\"a\\\\\" x", 0, 0, 4); // "a\\": two backslashes, so the quote after them closes
    try expectMatch("'it\\'s'", 0, 0, 6);
}

test "a different quote inside a string is just text" {
    try expectMatch("\"it's\"", 0, 0, 5);
    try expectMatch("'say \"hi\"'", 0, 0, 9);
}

test "the search stops at the limit" {
    var buf: [scan_limit + 16]u8 = undefined;
    @memset(&buf, 'x');
    buf[0] = '(';
    buf[buf.len - 1] = ')';
    try testing.expect(find(&buf, 0) == null); // farther than the limit
    var near: [scan_limit - 2]u8 = undefined;
    @memset(&near, 'x');
    near[0] = '(';
    near[near.len - 1] = ')';
    try expectMatch(&near, 0, 0, near.len - 1);
}

test "any bytes in, no panic out, and a match is always a pair of delimiters" {
    var bytes: [128]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(0xb4ac);
    const alphabet = "()[]{}<>\"'`\\ \na\xc3\xa9";
    for (0..400) |_| {
        const n = prng.random().uintAtMost(usize, bytes.len);
        for (bytes[0..n]) |*b| b.* = alphabet[prng.random().uintLessThan(usize, alphabet.len)];
        const text = bytes[0..n];
        for (0..n + 2) |caret| {
            const m = find(text, caret) orelse continue;
            try testing.expect(m.open < m.close and m.close < n);
            try testing.expect(std.mem.indexOfScalar(u8, "()[]{}<>\"'`", text[m.open]) != null);
            try testing.expect(std.mem.indexOfScalar(u8, "()[]{}<>\"'`", text[m.close]) != null);
        }
    }
}

test "openerBefore finds the opener of the same kind, skipping balanced pairs and other kinds" {
    try testing.expectEqual(@as(?usize, 0), openerBefore("{ a", 3, '}'));
    try testing.expectEqual(@as(?usize, 0), openerBefore("{ { } b", 7, '}'));
    try testing.expectEqual(@as(?usize, 2), openerBefore("{ { b", 5, '}'));
    try testing.expectEqual(@as(?usize, 0), openerBefore("( [ ", 4, ')'));
    try testing.expectEqual(@as(?usize, 2), openerBefore("( [ ", 4, ']'));
    try testing.expectEqual(@as(?usize, 0), openerBefore("[ ( ) ( ", 8, ']'));
}

test "openerBefore does not look at the byte at the caret or after, and finds nothing when nothing is open" {
    try testing.expectEqual(@as(?usize, null), openerBefore("a }", 2, '}'));
    try testing.expectEqual(@as(?usize, null), openerBefore("{ }", 3, '}'));
    try testing.expectEqual(@as(?usize, null), openerBefore("", 0, ')'));
    try testing.expectEqual(@as(?usize, 0), openerBefore("{ {", 2, '}'));
    try testing.expectEqual(@as(?usize, null), openerBefore("{ a", 3, 'x'));
    try testing.expectEqual(@as(?usize, null), openerBefore("{ a", 3, '>'));
    try testing.expectEqual(@as(?usize, null), openerBefore("{ a", 99, '}') orelse null);
}

test "openerBefore stops at the scan limit" {
    var buf: [scan_limit + 100]u8 = undefined;
    @memset(&buf, ' ');
    buf[0] = '{';
    try testing.expectEqual(@as(?usize, null), openerBefore(&buf, buf.len, '}'));
    buf[buf.len - 10] = '{';
    try testing.expectEqual(@as(?usize, buf.len - 10), openerBefore(&buf, buf.len, '}'));
}
