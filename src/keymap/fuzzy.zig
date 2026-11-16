//! Fuzzy matching for the palette and the quick-open list: the typed letters must appear in the text in order, not next to each other, and
//! the better the match the higher the score. Host code (pure), shared by both hosts.
const std = @import("std");

/// Whether `query` matches `text`, and how well: null when its letters (ignoring case) are not all in `text` in order; otherwise a score where
/// larger is better. The empty query matches everything with score 0. What makes a match better: its letters next to each other, starting a word
/// (the start of the text, or after `/`, `\`, `_`, `-`, `.` or a blank, or a capital after a lower case letter), starting the text, and a shorter text.
/// The first such score of the best placement of the letters is what counts (a simple greedy or a small DP: not a search for the global best).
pub fn score(query: []const u8, text: []const u8) ?i32 {
    _ = .{ query, text };
    return null; // TODO
}

/// The indices into `texts` of those `query` matches, best first; equal scores keep their order in `texts`. The empty query gives all of them
/// in order. The caller frees the slice.
pub fn rank(gpa: std.mem.Allocator, query: []const u8, texts: []const []const u8) ![]usize {
    _ = .{ gpa, query, texts };
    return error.OutOfMemory; // TODO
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
