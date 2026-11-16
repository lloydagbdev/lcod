//! Search: finding a literal string in text, as ranges. This is the matcher only, and pure: it takes the text as one slice
//! and says where the matches are. What a search *is* in the editor (the active query, which match is current, the
//! decorations that show them, replacing) is in the buffer, and the commands that drive it are `Command.search`,
//! `search_next`, `search_previous`, `search_clear`, `replace_current` and `replace_all`.
//!
//! Placeholders behind the seam: the query is a literal, not a pattern (no regular expressions); case folding is ASCII only
//! (a non-ASCII character matches only itself); and the text is handed over whole, so each search copies it. A real
//! implementation searches the storage in place and incrementally, and may add patterns; the commands and the decorations
//! it produces stay as they are.
const std = @import("std");

/// How the case of the query is treated.
pub const CaseMode = enum {
    /// Ignore case unless the query has an upper case letter in it: typing `foo` finds `Foo`, typing `Foo` does not find `foo`.
    smart,
    sensitive,
    insensitive,
};

/// What to look for.
pub const Spec = struct {
    query: []const u8,
    case: CaseMode = .smart,
    /// Only matches that are whole words: not next to a letter, digit or underscore (or a non-ASCII character).
    whole_word: bool = false,
};

/// Where the search stands in the current buffer, for a status line or a find bar.
pub const Status = struct {
    /// There is an active search (a query was set and not cleared).
    active: bool = false,
    /// How many matches there are in the text (at most `max_matches`).
    count: usize = 0,
    /// Which one is current, from 1; 0 when there is none.
    index: usize = 0,
    /// There were more matches than `max_matches` and the rest are not counted or shown.
    truncated: bool = false,
};

/// The most matches kept for one search, so a one-letter query in a big file cannot fill memory with decorations.
pub const max_matches = 50_000;

pub const Match = struct { start: usize, end: usize };

fn isWordByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}

/// Whether the query is matched ignoring case: `smart` does it unless the query has an ASCII upper case letter.
pub fn ignoresCase(spec: Spec) bool {
    return switch (spec.case) {
        .insensitive => true,
        .sensitive => false,
        .smart => for (spec.query) |c| {
            if (std.ascii.isUpper(c)) break false;
        } else true,
    };
}

/// All the non-overlapping matches of `spec` in `hay`, in order, appended to `out`. Fails only when memory runs out. A
/// query that is empty or not valid UTF-8 matches nothing. Returns whether the list was cut at `max_matches`.
pub fn findAll(gpa: std.mem.Allocator, hay: []const u8, spec: Spec, out: *std.ArrayList(Match)) !bool {
    const q = spec.query;
    if (q.len == 0 or q.len > hay.len or !std.unicode.utf8ValidateSlice(q)) return false;
    const fold = ignoresCase(spec);
    var i: usize = 0;
    while (i + q.len <= hay.len) {
        const at = (if (fold) indexFold(hay, i, q) else std.mem.indexOfPos(u8, hay, i, q)) orelse break;
        const end = at + q.len;
        i = at + 1;
        if (spec.whole_word) {
            if (at > 0 and isWordByte(hay[at - 1]) and isWordByte(q[0])) continue;
            if (end < hay.len and isWordByte(hay[end]) and isWordByte(q[q.len - 1])) continue;
        }
        if (out.items.len >= max_matches) return true;
        try out.append(gpa, .{ .start = at, .end = end });
        i = end; // matches do not overlap
    }
    return false;
}

fn indexFold(hay: []const u8, from: usize, q: []const u8) ?usize {
    const first = std.ascii.toLower(q[0]);
    var i = from;
    while (i + q.len <= hay.len) : (i += 1) {
        if (std.ascii.toLower(hay[i]) != first) continue;
        if (std.ascii.eqlIgnoreCase(hay[i..][0..q.len], q)) return i;
    }
    return null;
}

fn expectMatches(hay: []const u8, spec: Spec, want: []const [2]usize) !void {
    var out: std.ArrayList(Match) = .empty;
    defer out.deinit(std.testing.allocator);
    _ = try findAll(std.testing.allocator, hay, spec, &out);
    try std.testing.expectEqual(want.len, out.items.len);
    for (want, out.items) |w, m| {
        try std.testing.expectEqual(w[0], m.start);
        try std.testing.expectEqual(w[1], m.end);
    }
}

test "literal matches, in order, without overlapping" {
    try expectMatches("abcabcabc", .{ .query = "bc" }, &.{ .{ 1, 3 }, .{ 4, 6 }, .{ 7, 9 } });
    try expectMatches("aaaa", .{ .query = "aa" }, &.{ .{ 0, 2 }, .{ 2, 4 } });
    try expectMatches("abc", .{ .query = "x" }, &.{});
    try expectMatches("abc", .{ .query = "" }, &.{});
    try expectMatches("ab", .{ .query = "abc" }, &.{});
}

test "smart case ignores case until the query has a capital" {
    try expectMatches("Foo foo FOO", .{ .query = "foo" }, &.{ .{ 0, 3 }, .{ 4, 7 }, .{ 8, 11 } });
    try expectMatches("Foo foo FOO", .{ .query = "Foo" }, &.{.{ 0, 3 }});
    try expectMatches("Foo foo FOO", .{ .query = "foo", .case = .sensitive }, &.{.{ 4, 7 }});
    try expectMatches("Foo foo", .{ .query = "FOO", .case = .insensitive }, &.{ .{ 0, 3 }, .{ 4, 7 } });
}

test "whole words are not next to a letter, digit, underscore or non-ASCII character" {
    try expectMatches("cat concat cat_x cat", .{ .query = "cat", .whole_word = true }, &.{ .{ 0, 3 }, .{ 17, 20 } });
    try expectMatches("a.b", .{ .query = ".", .whole_word = true }, &.{.{ 1, 2 }}); // a symbol is its own word
    try expectMatches("écat cat", .{ .query = "cat", .whole_word = true }, &.{.{ 6, 9 }});
}

test "multi-byte text matches itself, and an invalid query matches nothing" {
    try expectMatches("héllo wörld héllo", .{ .query = "héllo" }, &.{ .{ 0, 6 }, .{ 14, 20 } });
    try expectMatches("日本語", .{ .query = "本" }, &.{.{ 3, 6 }});
    try expectMatches("abc\xff", .{ .query = "\xff" }, &.{});
}

test "a query that matches too often is cut, and says so" {
    const hay = try std.testing.allocator.alloc(u8, max_matches + 10);
    defer std.testing.allocator.free(hay);
    @memset(hay, 'a');
    var out: std.ArrayList(Match) = .empty;
    defer out.deinit(std.testing.allocator);
    try std.testing.expect(try findAll(std.testing.allocator, hay, .{ .query = "a" }, &out));
    try std.testing.expectEqual(@as(usize, max_matches), out.items.len);
}
