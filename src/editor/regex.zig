//! Regular expressions for search: a small engine, pure (text and pattern in, spans out), with no backtracking: the time is proportional to the text
//! times the size of the pattern whatever the pattern is (a Pike VM: all the ways to match advance together), so `(a*)*b` on a long line of `a` is not a hang.
//! `search.zig` uses it for a search that is a pattern (`Spec.regex`, a later unit); this file knows nothing about buffers.
//!
//! The syntax (what most editors and Rust's `regex` crate agree on; anything else is `error.Invalid`, never a silent literal):
//! - `.` any one character except a line break (`\n`); `[abc]`, `[a-z]`, `[^...]` a set; inside a set `\d \w \s` and escapes work, `-` is a literal first or last,
//!   `]` is a literal when escaped (`\]`); an empty or unterminated set is `Invalid`.
//! - `\d` `\D` (ASCII digit), `\w` `\W` (ASCII letter, digit, `_`), `\s` `\S` (space, tab, `\n`, `\r`, form feed, vertical tab), `\b` `\B` (word boundary and its
//!   opposite, by the same word bytes: a byte >= 0x80 is NOT a word byte here), `\n` `\t` `\r`, and `\` before any ASCII punctuation is that character (`\.`, `\\`, `\(`).
//!   `\` before a letter or digit that is not listed, or at the end of the pattern, is `Invalid`.
//! - `^` and `$` match at the start and the end of a LINE (after / before a `\n`, and at the start / end of the text): an editor searches lines.
//! - `*` `+` `?` and `{n}` `{n,}` `{n,m}` repeat the previous item, greedy; a `?` after one makes it lazy (`*?`, `+?`, `??`, `{n,m}?`). Repeating nothing (`*a`, `(*a)`, `a**`)
//!   is `Invalid`; so is `{` that does not start a valid repeat, and `{n,m}` with m < n. A repeat count over `max_repeat` is `error.TooBig`.
//! - `|` alternation (lowest precedence; an empty side matches the empty text), `(...)` a capturing group (numbered by its opening parenthesis, from 1), `(?:...)` a
//!   group that does not capture. Unbalanced parentheses are `Invalid`. More than `max_groups` capturing groups is `error.TooBig`.
//! - Matching is leftmost, and among the matches starting there the first the pattern prefers (greedy before lazy, left alternative before right): `a|ab` on "ab" is "a".
//! - Text is bytes. A character is one UTF-8 sequence; a byte that is not part of a valid sequence is one character of its own that `.`, a negated set, `\D`, `\W`, `\S`
//!   match and nothing else does (so no input panics and none loops). A pattern that is not valid UTF-8 is `Invalid`.
//! - `Options.ignore_case` folds ASCII letters only (as `search.zig` does: `É` does not match `é`), in literals and in sets.
//! - A match can be empty (`a*` on "b"): `find` reports it, and `search.findAll` is the one that decides empty matches are not worth showing.
//!
//! Limits, each with its reason: a pattern is at most `max_pattern` bytes (it is typed by a person), a repeat count at most `max_repeat`, the compiled program at most
//! `max_program` instructions (so `(a{1000}){1000}` is refused instead of eating memory), at most `max_groups` capturing groups (a replacement names them `$1`..`$9`).
const std = @import("std");

pub const Error = error{
    OutOfMemory,
    /// Not a pattern this syntax has: the message of what is wrong is not carried, the editor says "invalid pattern".
    Invalid,
    /// A limit below was passed.
    TooBig,
};

pub const max_pattern = 1024;
pub const max_repeat = 1000;
pub const max_program = 8192;
pub const max_groups = 9;

pub const Options = struct {
    ignore_case: bool = false,
};

/// A range of bytes of the text, `end` exclusive.
pub const Span = struct { start: usize, end: usize };

pub const Regex = struct {
    /// The compiled program, owned (the representation is the implementation's).
    prog: []const u8 = &.{},
    groups: usize = 0,

    /// Compiles `pattern`. `error.Invalid` for anything outside the syntax above, `error.TooBig` for a limit.
    pub fn compile(gpa: std.mem.Allocator, pattern: []const u8, opts: Options) Error!Regex {
        _ = .{ gpa, pattern, opts };
        @panic("TODO");
    }

    pub fn deinit(re: *Regex, gpa: std.mem.Allocator) void {
        _ = .{ re, gpa };
        @panic("TODO");
    }

    /// How many capturing groups the pattern has (0 to `max_groups`).
    pub fn groupCount(re: *const Regex) usize {
        return re.groups;
    }

    /// The first match that starts at `from` or later, as the rules above choose it. `spans[0]` is the whole match and `spans[k]` the text of group k (null when the group
    /// did not take part, or when k >= `spans.len`: a caller that wants no groups passes one slot). `from` past the end of the text is no match. `^`, `$` and `\b` look
    /// at the whole `hay`, so text before `from` counts. The only failure is memory.
    pub fn find(re: *const Regex, gpa: std.mem.Allocator, hay: []const u8, from: usize, spans: []?Span) error{OutOfMemory}!bool {
        _ = .{ re, gpa, hay, from, spans };
        @panic("TODO");
    }
};

// ---- tests: the specification ----

const testing = std.testing;

/// Compiles `pattern`, finds in `hay` from `from`, and expects the whole match to be `want` (null: no match).
fn expectSpan(pattern: []const u8, opts: Options, hay: []const u8, from: usize, want: ?[2]usize) !void {
    var re = try Regex.compile(testing.allocator, pattern, opts);
    defer re.deinit(testing.allocator);
    var spans: [1]?Span = .{null};
    const got = try re.find(testing.allocator, hay, from, &spans);
    if (want) |w| {
        try testing.expect(got);
        try testing.expectEqual(w[0], spans[0].?.start);
        try testing.expectEqual(w[1], spans[0].?.end);
    } else try testing.expect(!got);
}

fn expectFind(pattern: []const u8, hay: []const u8, want: ?[2]usize) !void {
    try expectSpan(pattern, .{}, hay, 0, want);
}

fn expectErr(pattern: []const u8, want: Error) !void {
    try testing.expectError(want, Regex.compile(testing.allocator, pattern, .{}));
}

test "literals, and the dot: one character, not a line break, bytes that are not UTF-8 included" {
    try expectFind("abc", "xxabcx", .{ 2, 5 });
    try expectFind("abc", "xxabx", null);
    try expectFind("a.c", "a\xc3\xa9c", .{ 0, 4 }); // é is one character of two bytes
    try expectFind("a.c", "a\ncb", null);
    try expectFind("a.c", "a\xffc", .{ 0, 3 }); // an invalid byte is one character
    try expectFind("a.c", "a\xc3c", .{ 0, 3 }); // so is a cut sequence
    try expectFind("\xc3\xa9", "caf\xc3\xa9", .{ 3, 5 }); // a literal non-ASCII character
}

test "sets" {
    try expectFind("[a-c]+", "xxabcabd", .{ 2, 7 });
    try expectFind("[^a-c]+", "abxyc", .{ 2, 4 });
    try expectFind("[-a]+", "x-a-y", .{ 1, 4 }); // a dash first is a literal
    try expectFind("[a-]+", "x-a-y", .{ 1, 4 }); // and last
    try expectFind("[a\\]]+", "x]a]y", .{ 1, 4 });
    try expectFind("[\\d_]+", "ab_12c", .{ 2, 5 });
    try expectFind("[\\w.]+", "-- a.b --", .{ 3, 6 });
    try expectFind("[\xce\xb1-\xcf\x89]+", "xx\xce\xb1\xce\xb2\xcf\x89y", .{ 2, 8 }); // [α-ω] ranges over characters
    try expectFind("[^a]", "a\xffa", .{ 1, 2 }); // a negated set matches an invalid byte
    try expectFind("[^a]", "a\na", .{ 1, 2 }); // and a line break (unlike the dot)
    try expectErr("[]", error.Invalid);
    try expectErr("[a", error.Invalid);
    try expectErr("[z-a]", error.Invalid);
}

test "escapes and the classes \\d \\w \\s" {
    try expectFind("\\d+", "ab 123 c", .{ 3, 6 });
    try expectFind("\\D+", "12ab34", .{ 2, 4 });
    try expectFind("\\w+", "-- ab_1 --", .{ 3, 7 });
    try expectFind("\\W+", "ab, cd", .{ 2, 4 });
    try expectFind("\\s+", "a \t\nb", .{ 1, 4 });
    try expectFind("\\S+", "  ab  ", .{ 2, 4 });
    try expectFind("a\\.b", "axb a.b", .{ 4, 7 });
    try expectFind("\\(x\\)", "f(x)", .{ 1, 4 });
    try expectFind("a\\\\b", "a\\b", .{ 0, 3 });
    try expectFind("a\\tb", "a\tb", .{ 0, 3 });
    try expectFind("a\\nb", "a\nb", .{ 0, 3 });
    try expectFind("\\w", "\xc3\xa9", null); // \w is ASCII
    try expectErr("\\q", error.Invalid);
    try expectErr("a\\", error.Invalid);
    try expectErr("\\1", error.Invalid); // no backreferences
}

test "anchors are per line; word boundaries" {
    try expectFind("^b", "a\nb", .{ 2, 3 });
    try expectFind("^a", "ba", null);
    try expectFind("a$", "a\nb", .{ 0, 1 });
    try expectFind("b$", "a\nb", .{ 2, 3 });
    try expectFind("a$", "ab", null);
    try expectFind("^$", "a\n\nb", .{ 2, 2 }); // an empty line
    try expectFind("\\bcat\\b", "concat cat", .{ 7, 10 });
    try expectFind("\\bcat\\b", "concat", null);
    try expectFind("\\Bcat", "concat", .{ 3, 6 });
    try expectFind("\\b", "  ab", .{ 2, 2 });
}

test "repeats: greedy, lazy and counted" {
    try expectFind("a*", "aaab", .{ 0, 3 });
    try expectFind("a*", "b", .{ 0, 0 }); // empty matches are found; search.findAll drops them
    try expectFind("a+", "baaab", .{ 1, 4 });
    try expectFind("a*?", "aaa", .{ 0, 0 });
    try expectFind("a+?", "aaa", .{ 0, 1 });
    try expectFind("<.*>", "<a><b>", .{ 0, 6 });
    try expectFind("<.*?>", "<a><b>", .{ 0, 3 });
    try expectFind("ab?c", "ac abc", .{ 0, 2 });
    try expectFind("a??", "a", .{ 0, 0 });
    try expectFind("a{2}", "aaaa", .{ 0, 2 });
    try expectFind("a{2,}", "baaaa", .{ 1, 5 });
    try expectFind("a{2,3}", "aaaaa", .{ 0, 3 });
    try expectFind("a{2,3}?", "aaaaa", .{ 0, 2 });
    try expectFind("a{0}b", "ab", .{ 1, 2 });
    try expectFind("(ab){2}", "ababab", .{ 0, 4 });
    try expectErr("*a", error.Invalid);
    try expectErr("(*a)", error.Invalid);
    try expectErr("a**", error.Invalid);
    try expectErr("a{", error.Invalid);
    try expectErr("a{x}", error.Invalid);
    try expectErr("a{2,1}", error.Invalid);
    try expectErr("a{1001}", error.TooBig);
    try expectErr("(a{1000}){1000}", error.TooBig); // the program would be a million instructions
}

test "alternation: leftmost, then the preferred side" {
    try expectFind("cat|dog", "hotdog", .{ 3, 6 });
    try expectFind("a|ab", "ab", .{ 0, 1 });
    try expectFind("ab|a", "ab", .{ 0, 2 });
    try expectFind("x|", "a", .{ 0, 0 }); // an empty side matches the empty text
    try expectFind("(?:ab|cd)+", "xabcdab", .{ 1, 7 });
    try expectFind("gr(a|e)y", "the grey", .{ 4, 8 });
}

test "groups: numbered by their opening parenthesis, the last iteration wins, an untaken group is null" {
    var re = try Regex.compile(testing.allocator, "(a)(b)?(c)", .{});
    defer re.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 3), re.groupCount());
    var spans: [4]?Span = @splat(null);
    try testing.expect(try re.find(testing.allocator, "xac", 0, &spans));
    try testing.expectEqual(@as(usize, 1), spans[0].?.start);
    try testing.expectEqual(@as(usize, 3), spans[0].?.end);
    try testing.expectEqual(Span{ .start = 1, .end = 2 }, spans[1].?);
    try testing.expect(spans[2] == null);
    try testing.expectEqual(Span{ .start = 2, .end = 3 }, spans[3].?);

    var re2 = try Regex.compile(testing.allocator, "((a)|(b))+", .{});
    defer re2.deinit(testing.allocator);
    var s2: [4]?Span = @splat(null);
    try testing.expect(try re2.find(testing.allocator, "abab", 0, &s2));
    try testing.expectEqual(Span{ .start = 0, .end = 4 }, s2[0].?);
    try testing.expectEqual(Span{ .start = 3, .end = 4 }, s2[1].?); // the last iteration
    try testing.expectEqual(Span{ .start = 3, .end = 4 }, s2[3].?);

    var re3 = try Regex.compile(testing.allocator, "(?:a)(b)", .{});
    defer re3.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), re3.groupCount()); // (?:) does not count
    // fewer slots than groups: the extra groups are not written, nothing breaks
    var one: [1]?Span = .{null};
    try testing.expect(try re.find(testing.allocator, "ac", 0, &one));
    try testing.expectEqual(Span{ .start = 0, .end = 2 }, one[0].?);

    try expectErr("(a", error.Invalid);
    try expectErr("a)", error.Invalid);
    try expectErr("(?x)", error.Invalid); // no flags, no lookaround
    try expectErr("()()()()()()()()()()", error.TooBig); // ten groups
}

test "ignore_case folds ASCII only" {
    try expectSpan("AbC", .{ .ignore_case = true }, "xabcx", 0, .{ 1, 4 });
    try expectSpan("AbC", .{}, "xabcx", 0, null);
    try expectSpan("[a-c]+", .{ .ignore_case = true }, "xABCx", 0, .{ 1, 4 });
    try expectSpan("[^a]", .{ .ignore_case = true }, "Ab", 0, .{ 1, 2 });
    try expectSpan("\xc3\x89", .{ .ignore_case = true }, "\xc3\xa9", 0, null); // É is not é
}

test "from: the search starts there, but anchors and boundaries see the text before it" {
    try expectSpan("a", .{}, "aXa", 1, .{ 2, 3 });
    try expectSpan("a", .{}, "aXa", 3, null);
    try expectSpan("a", .{}, "aXa", 100, null);
    try expectSpan("^a", .{}, "aa", 1, null);
    try expectSpan("^a", .{}, "a\na", 1, .{ 2, 3 });
    try expectSpan("\\bb", .{}, "ab b", 1, .{ 3, 4 });
    try expectSpan("\\Bb", .{}, "ab", 1, .{ 1, 2 });
}

test "the empty pattern, and a pattern that is not text" {
    try expectFind("", "abc", .{ 0, 0 });
    try expectErr("\xff", error.Invalid);
    try expectErr("a\xc3", error.Invalid);
    const long: [max_pattern + 1]u8 = @splat('a');
    try expectErr(&long, error.TooBig);
    const exact: [max_pattern]u8 = @splat('a');
    var re = try Regex.compile(testing.allocator, &exact, .{});
    re.deinit(testing.allocator);
}

test "no pattern makes the time explode: nested repeats on long text" {
    const hay: [20000]u8 = @splat('a');
    try expectFind("(a*)*b", &hay, null);
    try expectFind("(a|aa)+$b", &hay, null);
    const xs: [5000]u8 = @splat('x');
    try expectFind("(x+x+)+y", &xs, null);
    const thirty: [30]u8 = @splat('a');
    try expectFind("(a?){30}a{30}", &thirty, .{ 0, 30 });
    const ys: [5000]u8 = @splat('y');
    try expectFind("(.*)(.*)(.*)(.*)(.*)x", &ys, null);
}

test "random patterns and texts: never a panic, an invalid pattern is an error" {
    var prng: std.Random.DefaultPrng = .init(0x5eed);
    const r = prng.random();
    const alphabet = "ab()[]{}*+?|\\^$.-,0129^dwsbB:\xc3\xa9";
    var compiled: usize = 0;
    for (0..2000) |_| {
        var pat: [14]u8 = undefined;
        const n = r.intRangeAtMost(usize, 0, pat.len);
        for (pat[0..n]) |*c| c.* = alphabet[r.uintLessThan(usize, alphabet.len)];
        var re = Regex.compile(testing.allocator, pat[0..n], .{ .ignore_case = r.boolean() }) catch |err| switch (err) {
            error.Invalid, error.TooBig => continue,
            error.OutOfMemory => return err,
        };
        defer re.deinit(testing.allocator);
        compiled += 1;
        var hay: [24]u8 = undefined;
        const m = r.intRangeAtMost(usize, 0, hay.len);
        for (hay[0..m]) |*c| c.* = if (r.uintLessThan(u8, 8) == 0) r.int(u8) else "ab \n\xc3\xa9"[r.uintLessThan(usize, 6)];
        var spans: [10]?Span = @splat(null);
        if (try re.find(testing.allocator, hay[0..m], r.uintAtMost(usize, m + 2), &spans)) {
            const s = spans[0].?;
            try testing.expect(s.start <= s.end and s.end <= m);
            for (spans[1..]) |g| if (g) |gs| try testing.expect(gs.start <= gs.end and gs.end <= m);
        }
    }
    try testing.expect(compiled > 200); // the generator must reach the engine, not only the error paths
}

test "out of memory at every allocation: an error and no leak" {
    const Case = struct {
        fn run(gpa: std.mem.Allocator) !void {
            var re = Regex.compile(gpa, "(a|b+)c{2,3}[^x]\\bd", .{ .ignore_case = true }) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => unreachable,
            };
            defer re.deinit(gpa);
            var spans: [3]?Span = @splat(null);
            _ = try re.find(gpa, "xx bccy d", 0, &spans);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Case.run, .{});
}
