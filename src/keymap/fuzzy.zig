//! Fuzzy matching for the palette and the quick-open list: the typed letters must appear in the text in order, not next to each other, and
//! the better the match the higher the score. Host code (pure), shared by both hosts.
const std = @import("std");
const fold = @import("fold.zig");

/// Whether `query` matches `text`, and how well: null when its letters (ignoring case) are not all in `text` in order; otherwise a score where
/// larger is better. The empty query matches everything with score 0. What makes a match better: its letters next to each other, starting a word
/// (the start of the text, or after `/`, `\`, `_`, `-`, `.` or a blank, or a capital after a lower case letter), starting the text, and a shorter text.
/// The first such score of the best placement of the letters is what counts (a simple greedy or a small DP: not a search for the global best).
pub fn score(query: []const u8, text: []const u8) ?i32 {
    if (query.len == 0) return 0;
    var total: i32 = 0;
    var qi: usize = 0; // a byte of the query
    var want = fold.next(query, &qi);
    var previous: ?usize = null; // the character matched last, counted in characters
    var at: usize = 0;
    var n: usize = 0;
    while (at < text.len and want != null) : (n += 1) {
        const i = at;
        const c = fold.next(text, &at).?;
        if (c != want.?) continue;

        total += 1; // one per letter that matches
        if (startsWord(text, i)) total += 8;
        if (previous) |p| {
            if (p + 1 == n) total += 16; // letters next to each other
        }
        if (i == 0) total += 8; // the match starts the text
        previous = n;
        want = fold.next(query, &qi);
    }
    if (want != null) return null;
    total -= @intCast(text.len); // a shorter text with the same match wins
    return total;
}

/// Whether `text[i]` starts a word: the start of the text, a letter after a separator, or a capital after a lower case letter.
fn startsWord(text: []const u8, i: usize) bool {
    if (i == 0) return true;
    const previous = text[i - 1];
    if (previous == '/' or previous == '\\' or previous == '_' or previous == '-' or previous == '.' or std.ascii.isWhitespace(previous)) return true;
    return std.ascii.isLower(previous) and std.ascii.isUpper(text[i]);
}

/// Whether `query` matches `text` *tightly*: the letters are in order (ignoring case) and every letter after the first is next to
/// the letter before it in the text or starts a word (`startsWord`). `sa` is tight in `Save` and `Select all` (the `a` starts `all`)
/// but not in `Start of line` or `Insert tab` (the `a` is inside a word, away from the `s`). It looks for the best placement of the
/// letters, not the first one: `sa` is tight in `Start all`. The first letter may be anywhere. The empty query is tight. A query of
/// more than `max_tight_query` bytes is never tight (so it can be checked without allocating). Used by `rank` to keep scattered matches out
/// of the way of good ones.
pub fn tight(query: []const u8, text: []const u8) bool {
    if (query.len == 0) return true;
    if (query.len > max_tight_query) return false;

    var letters: [max_tight_query]u21 = undefined;
    var len: usize = 0;
    var q: usize = 0;
    while (fold.next(query, &q)) |c| : (len += 1) letters[len] = c;

    const none = std.math.maxInt(usize);
    // Per query letter, scanning the text once left to right: `earliest[qi]` is the first text position where `query[0..qi]` can end
    // validly, and `previous[qi]` says whether the text position just before the current one was such an end. A letter at `i` continues a
    // placement when the letter before it sat at `i - 1` (next to it) or at any earlier position if `i` starts a word; the earliest
    // earlier position is enough to answer that, so the state stays O(query) and nothing is allocated.
    var earliest: [max_tight_query]usize = @splat(none);
    var previous: [max_tight_query]bool = @splat(false);
    var at: usize = 0;
    var i: usize = 0; // characters, not bytes
    while (at < text.len) : (i += 1) {
        const byte = at;
        const c = fold.next(text, &at).?;
        // Descending, so `previous[qi - 1]` and `earliest[qi - 1]` are still the values from the position before `i`.
        var qi: usize = @min(i, len - 1);
        while (true) : (qi -= 1) {
            const valid = c == letters[qi] and
                (qi == 0 or previous[qi - 1] or (earliest[qi - 1] < i and startsWord(text, byte)));
            if (valid and earliest[qi] == none) earliest[qi] = i;
            previous[qi] = valid;
            if (qi == 0) break;
        }
    }
    return earliest[len - 1] != none;
}

/// The longest query `tight` looks at.
pub const max_tight_query = 64;

/// The indices into `texts` of those `query` matches, best first; equal scores keep their order in `texts`. The empty query gives all of them
/// in order. When some of the matches are `tight` only those are given (the scattered ones are noise next to them); when none is, all the
/// matches are (so an abbreviation such as `ud` for `Undo` still finds it). The caller frees the slice.
pub fn rank(gpa: std.mem.Allocator, query: []const u8, texts: []const []const u8) ![]usize {
    const Scored = struct { index: usize, score: i32, tight: bool };
    const bestFirst = struct {
        fn lessThan(_: void, a: Scored, b: Scored) bool {
            return a.score > b.score;
        }
    }.lessThan;

    var scored: std.ArrayList(Scored) = .empty;
    defer scored.deinit(gpa);
    var any_tight = false;
    for (texts, 0..) |text, i| {
        if (score(query, text)) |s| {
            const is_tight = tight(query, text);
            any_tight = any_tight or is_tight;
            try scored.append(gpa, .{ .index = i, .score = s, .tight = is_tight });
        }
    }
    std.sort.block(Scored, scored.items, {}, bestFirst); // stable: equal scores keep their order

    var count: usize = 0;
    for (scored.items) |s| {
        if (!any_tight or s.tight) count += 1;
    }
    const out = try gpa.alloc(usize, count);
    errdefer gpa.free(out);
    var next: usize = 0;
    for (scored.items) |s| {
        if (any_tight and !s.tight) continue;
        out[next] = s.index;
        next += 1;
    }
    return out;
}

const testing = std.testing;

fn order(query: []const u8, texts: []const []const u8, want: []const usize) !void {
    const got = try rank(testing.allocator, query, texts);
    defer testing.allocator.free(got);
    try testing.expectEqualSlices(usize, want, got);
}

test "a query matches when its letters are in the text in order, in any case" {
    try testing.expect(score("main", "main.zig") != null);
    try testing.expect(score("MAIN", "main.zig") != null);
    try testing.expect(score("mz", "main.zig") != null); // m ... z
    try testing.expect(score("mnz", "main.zig") != null);
    try testing.expect(score("zm", "main.zig") == null); // wrong order
    try testing.expect(score("mainx", "main.zig") == null); // a letter that is not there
    try testing.expect(score("mm", "main.zig") == null); // one m only
    try testing.expect(score("", "anything").? == 0);
    try testing.expect(score("", "") != null);
    try testing.expect(score("a", "") == null);
}

test "case is ignored beyond ASCII, and half a character never matches" {
    try testing.expect(score("año", "AÑO.txt") != null);
    try testing.expect(score("AÑO", "año.txt") != null);
    try testing.expect(tight("ño", "AÑO.txt"));
    try testing.expect(tight("éa", "Évora/Año")); // the second starts a word
    try testing.expect(score("ñ", "n.txt") == null);
    try testing.expect(score("ñ", "ó\xb1") == null); // the bytes of ñ, from two different characters
    try testing.expect(!tight("ñ", "ó\xb1"));
    try order("ñu", &.{ "nu", "ÑU" }, &.{1});
}

test "better matches score higher" {
    // the letters together beat the letters apart
    try testing.expect(score("abc", "abc").? > score("abc", "a_b_c_").?);
    try testing.expect(score("abc", "xabcx").? > score("abc", "xaxbxcx").?);
    // starting the text beats being inside a word
    try testing.expect(score("main", "main.zig").? > score("main", "unmaintained").?);
    // the start of a word beats the middle of one
    try testing.expect(score("main", "src/main.zig").? > score("main", "unmaintained").?);
    try testing.expect(score("fb", "foo_bar").? > score("fb", "afoobar").?);
    try testing.expect(score("fb", "fooBar").? > score("fb", "afoobar").?); // a capital starts a word
    // a shorter text beats a longer one with the same match
    try testing.expect(score("main", "main").? > score("main", "main.zig").?);
}

test "rank puts the best first, leaves out the misses, and keeps the order of equal ones" {
    const names = [_][]const u8{ "src/main.zig", "main.zig", "unmaintained", "format.zig", "build.zig" };
    try order("main", &names, &.{ 1, 0, 2 });
    try order("", &names, &.{ 0, 1, 2, 3, 4 });
    try order("zzz", &names, &.{});
    try order("bld", &names, &.{4});
    const same = [_][]const u8{ "ab", "ab", "ab" };
    try order("ab", &same, &.{ 0, 1, 2 });
}

test "tight: every letter after the first is next to the one before it or starts a word" {
    try testing.expect(tight("sa", "Save"));
    try testing.expect(tight("sa", "Select all")); // the a starts `all`
    try testing.expect(!tight("sa", "Start of line")); // the a is inside `Start`
    try testing.expect(!tight("sa", "Insert tab"));
    try testing.expect(tight("sa", "Start all")); // the best placement, not the first: s of Start, a of all
    try testing.expect(tight("mz", "main.zig")); // z starts `zig`
    try testing.expect(tight("ave", "Save")); // the first letter may be anywhere
    try testing.expect(tight("SA", "save as")); // any case
    try testing.expect(tight("fb", "fooBar")); // a capital starts a word
    try testing.expect(!tight("ud", "Undo"));
    try testing.expect(tight("", "anything"));
    try testing.expect(!tight("zz", "x")); // not even a match
    try testing.expect(!tight("a", ""));
    var long: [max_tight_query + 1]u8 = undefined;
    @memset(&long, 'a');
    try testing.expect(!tight(&long, &long));
}

test "rank gives only the tight matches when there are some, and all the matches when there are none" {
    const names = [_][]const u8{ "Start of line", "Save", "Insert tab", "Select all", "Undo" };
    try order("sa", &names, &.{ 1, 3 }); // `Save` (together) before `Select all`
    try order("ud", &names, &.{4}); // no tight match: the loose one stays
    try order("un", &names, &.{4});
}

test "tight: the best placement can need a later first letter than the first one" {
    try testing.expect(tight("ab", "aab")); // the first `a` would leave no valid `b`
    try testing.expect(!tight("ab", "axxb"));
    try testing.expect(tight("ab", "ax b")); // the `b` starts a word
}

test "tight: arbitrary bytes, a huge text and the size limit do not panic" {
    try testing.expect(tight("\xff", "\xff"));
    try testing.expect(tight("a", "\xffa"));
    try testing.expect(!tight("\xff\xfe", "x"));
    try testing.expect(!tight("a", ""));
    try testing.expect(tight("", ""));
    const big = try testing.allocator.alloc(u8, 1 << 16);
    defer testing.allocator.free(big);
    @memset(big, 0x80);
    try testing.expect(!tight("a", big));
    try testing.expect(tight("", big));
}

test "rank keeps the match of a query longer than tight looks at" {
    var text: [max_tight_query + 1]u8 = @splat('a');
    const got = try rank(testing.allocator, &text, &.{text[0..]});
    defer testing.allocator.free(got);
    try testing.expectEqualSlices(usize, &.{0}, got);
}
