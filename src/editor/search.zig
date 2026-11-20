//! Search: finding a query in text, as ranges: a literal string, or a regular expression (`Spec.regex`, the engine in
//! `regex.zig`). This is the matcher only, and pure: it takes the text as one slice and says where the matches are. What a
//! search *is* in the editor (the active query, which match is current, the decorations that show them, replacing) is in the
//! buffer, and the commands that drive it are `Command.search`, `search_next`, `search_previous`, `search_clear`,
//! `replace_current` and `replace_all`.
//!
//! Placeholders behind the seam: case folding is ASCII only (a non-ASCII character matches only itself), and the text is
//! handed over whole, so each search copies it. A real implementation searches the storage in place and incrementally; the
//! commands and the decorations it produces stay as they are.
const std = @import("std");
const regex = @import("regex.zig");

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
    /// The query is a regular expression (`regex.zig`), not a literal. `case` and `whole_word` still apply (smart case ignores a capital that is only an escape: `\D`).
    /// A pattern's own flags win over `case` from where they are written: `(?i)` folds case, `(?-i)` stops it (the case mode is only the starting value of
    /// `i`), and `(?s)`/`(?m)` reach the dot and the anchors.
    /// A pattern that is not valid matches nothing (`isValid` says so). An empty match is never listed (`a*` finds the runs of `a`, not the gaps).
    regex: bool = false,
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
    /// The query is a regular expression that is not valid: there are no matches because of that, and a host says so.
    invalid: bool = false,
};

/// The most matches kept for one search, so a one-letter query in a big file cannot fill memory with decorations.
pub const max_matches = 50_000;

pub const Match = struct { start: usize, end: usize };

/// Whether the spec's query can be searched: always for a literal, and for a regex when `regex.Regex.compile` accepts it (an empty query is valid and matches nothing).
/// Only memory can fail.
pub fn isValid(gpa: std.mem.Allocator, spec: Spec) error{OutOfMemory}!bool {
    if (!spec.regex) return true;
    var re = regex.Regex.compile(gpa, spec.query, .{ .ignore_case = ignoresCase(spec) }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid, error.TooBig => return false,
    };
    re.deinit(gpa);
    return true;
}

/// Puts the text a replacement stands for in `out`, for the match `m` of a regex spec found in `hay`: `with` where `$0` is the whole match, `$1` to `$9` the groups
/// (nothing for a group that did not take part or does not exist), `$$` a dollar sign and any other `$` itself. For a spec that is not a regex, `with` as it is.
/// Compile once, replace many: this is the compiled pattern for a replace all.
pub const Replacer = struct {
    re: ?regex.Regex,

    /// An invalid pattern is `error.InvalidPattern`: there is nothing to replace.
    pub fn init(gpa: std.mem.Allocator, spec: Spec) error{ OutOfMemory, InvalidPattern }!Replacer {
        if (!spec.regex) return .{ .re = null };
        const re = regex.Regex.compile(gpa, spec.query, .{ .ignore_case = ignoresCase(spec) }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Invalid, error.TooBig => return error.InvalidPattern,
        };
        return .{ .re = re };
    }

    pub fn deinit(r: *Replacer, gpa: std.mem.Allocator) void {
        if (r.re) |*re| re.deinit(gpa);
        r.* = .{ .re = null };
    }

    /// Appends the replacement for `m` (a match `findAll` listed in `hay`) to `out`.
    pub fn expand(r: *const Replacer, gpa: std.mem.Allocator, hay: []const u8, m: Match, with: []const u8, out: *std.ArrayList(u8)) error{OutOfMemory}!void {
        if (r.re == null) return out.appendSlice(gpa, with);
        // The groups of this match: `find` from the match's start is deterministic on the same text, so it is this match.
        var spans: [regex.max_groups + 1]?regex.Span = @splat(null);
        if (!try r.re.?.find(gpa, hay, m.start, &spans)) return out.appendSlice(gpa, with);
        const whole = spans[0] orelse return out.appendSlice(gpa, with);
        if (whole.start != m.start or whole.end != m.end) return out.appendSlice(gpa, with);
        var i: usize = 0;
        while (i < with.len) {
            if (with[i] != '$') {
                try out.append(gpa, with[i]);
                i += 1;
                continue;
            }
            if (i + 1 >= with.len) {
                try out.append(gpa, '$'); // a dollar at the end stands for itself
                i += 1;
                continue;
            }
            const next = with[i + 1];
            if (next == '$') {
                try out.append(gpa, '$');
                i += 2;
            } else if (std.ascii.isDigit(next)) {
                // one digit only: `$10` is group 1 then a zero; a group that did not take part (or does not exist) is nothing
                const k: usize = next - '0';
                if (spans[k]) |s| try out.appendSlice(gpa, hay[s.start..s.end]);
                i += 2;
            } else {
                try out.append(gpa, '$'); // any other `$` is itself
                i += 1;
            }
        }
    }
};

fn isWordByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}

/// Whether the query is matched ignoring case: `smart` does it unless the query has an ASCII upper case letter. In a regex a
/// character an escape names is not a capital of the query (`\D`, `\W`, `\S`, `\B` ignore case like the rest), and neither is a
/// flag letter (the flags are lower case: `(?i)` has no capital). For a regex this is only the starting value of the `i` flag;
/// `(?i)` and `(?-i)` in the pattern override it from where they are written.
pub fn ignoresCase(spec: Spec) bool {
    return switch (spec.case) {
        .insensitive => true,
        .sensitive => false,
        .smart => {
            var i: usize = 0;
            while (i < spec.query.len) : (i += 1) {
                if (spec.regex and spec.query[i] == '\\') {
                    i += 1; // skip the escaped character
                    continue;
                }
                if (std.ascii.isUpper(spec.query[i])) return false;
            }
            return true;
        },
    };
}

/// What a search found: whether the list was cut at `max_matches`, and whether the query was searched at all (`valid` is false
/// for a regex that does not compile: there are no matches because of that, and the buffer shows it as invalid).
pub const Found = struct { truncated: bool = false, valid: bool = true };

/// All the non-overlapping matches of `spec` in `hay`, in order, appended to `out`. Fails only when memory runs out. A
/// query that is empty or not valid UTF-8 matches nothing. Returns whether the list was cut at `max_matches`.
pub fn findAll(gpa: std.mem.Allocator, hay: []const u8, spec: Spec, out: *std.ArrayList(Match)) !bool {
    return (try findAllChecked(gpa, hay, spec, out)).truncated;
}

/// `findAll`, with the validity of the query as well: a caller that shows an invalid pattern needs one compile, not two.
pub fn findAllChecked(gpa: std.mem.Allocator, hay: []const u8, spec: Spec, out: *std.ArrayList(Match)) error{OutOfMemory}!Found {
    if (spec.regex) return findAllRegex(gpa, hay, spec, out);
    const q = spec.query;
    if (q.len == 0 or q.len > hay.len or !std.unicode.utf8ValidateSlice(q)) return .{};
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
        if (out.items.len >= max_matches) return .{ .truncated = true };
        try out.append(gpa, .{ .start = at, .end = end });
        i = end; // matches do not overlap
    }
    return .{};
}

/// The matches of the compiled query. An empty match is not listed: the search steps on by one character instead (so `a*`
/// finds the runs of `a`, not the empty text between them).
fn findAllRegex(gpa: std.mem.Allocator, hay: []const u8, spec: Spec, out: *std.ArrayList(Match)) error{OutOfMemory}!Found {
    if (spec.query.len == 0) return .{};
    var re = regex.Regex.compile(gpa, spec.query, .{ .ignore_case = ignoresCase(spec) }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid, error.TooBig => return .{ .valid = false },
    };
    defer re.deinit(gpa);
    var spans: [1]?regex.Span = .{null};
    var i: usize = 0;
    while (i <= hay.len) {
        if (!try re.find(gpa, hay, i, &spans)) break;
        const m = spans[0].?;
        if (m.start == m.end) {
            i = if (m.start < hay.len) m.start + charLen(hay, m.start) else hay.len + 1;
            continue;
        }
        i = m.end; // matches do not overlap
        if (spec.whole_word) {
            if (m.start > 0 and isWordByte(hay[m.start - 1]) and isWordByte(hay[m.start])) continue;
            if (m.end < hay.len and isWordByte(hay[m.end]) and isWordByte(hay[m.end - 1])) continue;
        }
        if (out.items.len >= max_matches) return .{ .truncated = true };
        try out.append(gpa, .{ .start = m.start, .end = m.end });
    }
    return .{};
}

/// The length of the character at `pos`: its whole UTF-8 sequence, or one byte for a byte that is not part of one.
fn charLen(hay: []const u8, pos: usize) usize {
    const b = hay[pos];
    if (b < 0x80) return 1;
    const n = std.unicode.utf8ByteSequenceLength(b) catch return 1;
    if (pos + n > hay.len) return 1;
    _ = std.unicode.utf8Decode(hay[pos..][0..n]) catch return 1;
    return n;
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

test "regex: the matches of a pattern, in order; an empty match is never listed" {
    try expectMatches("a12 b345", .{ .query = "\\d+", .regex = true }, &.{ .{ 1, 3 }, .{ 5, 8 } });
    try expectMatches("baab", .{ .query = "a*", .regex = true }, &.{.{ 1, 3 }});
    try expectMatches("abc", .{ .query = "", .regex = true }, &.{});
    try expectMatches("a\nb\nb", .{ .query = "^b$", .regex = true }, &.{ .{ 2, 3 }, .{ 4, 5 } });
    try expectMatches("x.y xzy", .{ .query = "x.y", .regex = false }, &.{.{ 0, 3 }}); // not a regex: the dot is a dot
    try expectMatches("x.y xzy", .{ .query = "x.y", .regex = true }, &.{ .{ 0, 3 }, .{ 4, 7 } });
    try expectMatches("日本語 日本", .{ .query = "日.", .regex = true }, &.{ .{ 0, 6 }, .{ 10, 16 } });
}

test "regex: an invalid pattern matches nothing and says so" {
    try expectMatches("a(b", .{ .query = "(", .regex = true }, &.{});
    try expectMatches("abc", .{ .query = "a{2,1}", .regex = true }, &.{});
    try std.testing.expect(!try isValid(std.testing.allocator, .{ .query = "(", .regex = true }));
    try std.testing.expect(!try isValid(std.testing.allocator, .{ .query = "\xff", .regex = true }));
    try std.testing.expect(try isValid(std.testing.allocator, .{ .query = "(", .regex = false })); // a literal is always valid
    try std.testing.expect(try isValid(std.testing.allocator, .{ .query = "", .regex = true }));
    try std.testing.expect(try isValid(std.testing.allocator, .{ .query = "a+", .regex = true }));
}

test "regex: case. Smart case does not take an escape such as \\D for a capital" {
    try expectMatches("Foo foo", .{ .query = "f.o", .regex = true }, &.{ .{ 0, 3 }, .{ 4, 7 } });
    try expectMatches("Foo foo", .{ .query = "F.o", .regex = true }, &.{.{ 0, 3 }});
    try expectMatches("XA", .{ .query = "\\Da", .regex = true }, &.{.{ 0, 2 }}); // no real capital: case is ignored
    try expectMatches("XA", .{ .query = "\\Da", .regex = true, .case = .sensitive }, &.{});
    try expectMatches("Xa", .{ .query = "\\Da", .regex = true, .case = .sensitive }, &.{.{ 0, 2 }});
    try expectMatches("Xa xA", .{ .query = "x\\W*A", .regex = true }, &.{.{ 3, 5 }}); // a real capital: sensitive
}

test "regex: inline flags override the case mode and reach the dot and the anchors" {
    try expectMatches("Foo foo", .{ .query = "(?i)Foo", .regex = true }, &.{ .{ 0, 3 }, .{ 4, 7 } }); // a capital would make smart case sensitive
    try expectMatches("Foo foo", .{ .query = "(?-i)foo", .regex = true, .case = .insensitive }, &.{.{ 4, 7 }});
    try expectMatches("a\nb", .{ .query = "a.b", .regex = true }, &.{});
    try expectMatches("a\nb", .{ .query = "(?s)a.b", .regex = true }, &.{.{ 0, 3 }});
    try expectMatches("a\nb", .{ .query = "(?-m)^b", .regex = true }, &.{});
    try std.testing.expect(try isValid(std.testing.allocator, .{ .query = "(?i)a", .regex = true }));
    try std.testing.expect(!try isValid(std.testing.allocator, .{ .query = "(?i", .regex = true }));
}

test "regex: whole words, and a match cut at the cap says so" {
    try expectMatches("cat concat cats", .{ .query = "ca.", .regex = true, .whole_word = true }, &.{.{ 0, 3 }});
    const hay = try std.testing.allocator.alloc(u8, max_matches + 10);
    defer std.testing.allocator.free(hay);
    @memset(hay, 'a');
    var out: std.ArrayList(Match) = .empty;
    defer out.deinit(std.testing.allocator);
    try std.testing.expect(try findAll(std.testing.allocator, hay, .{ .query = "a", .regex = true }, &out));
    try std.testing.expectEqual(@as(usize, max_matches), out.items.len);
}

fn expectExpand(spec: Spec, hay: []const u8, with: []const u8, want: []const u8) !void {
    var ms: std.ArrayList(Match) = .empty;
    defer ms.deinit(std.testing.allocator);
    _ = try findAll(std.testing.allocator, hay, spec, &ms);
    try std.testing.expect(ms.items.len > 0);
    var rep = try Replacer.init(std.testing.allocator, spec);
    defer rep.deinit(std.testing.allocator);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    try rep.expand(std.testing.allocator, hay, ms.items[0], with, &out);
    try std.testing.expectEqualStrings(want, out.items);
}

test "the replacement of a regex match: $0, $1 to $9, $$, a group that did not take part, a stray $" {
    const spec: Spec = .{ .query = "(\\w+)@(\\w+)(x)?", .regex = true };
    try expectExpand(spec, "mail ada@host now", "$2 at $1", "host at ada");
    try expectExpand(spec, "mail ada@host now", "[$0]", "[ada@host]");
    try expectExpand(spec, "mail ada@host now", "$$1", "$1"); // $$ is a dollar sign, so "1" is just a one
    try expectExpand(spec, "mail ada@host now", "<$3>", "<>"); // the group did not take part
    try expectExpand(spec, "mail ada@host now", "<$9>", "<>"); // there is no such group
    try expectExpand(spec, "mail ada@host now", "cost $ and $x and $", "cost $ and $x and $");
    try expectExpand(spec, "mail ada@host now", "$1$2", "adahost");
    try expectExpand(spec, "mail ada@host now", "$10", "ada0"); // one digit: $1 and a zero
    // not a regex: the replacement is verbatim, a $1 stays what it is
    try expectExpand(.{ .query = "ada" }, "ada", "$1 $0 $$", "$1 $0 $$");
    // a pattern with no groups still has $0
    try expectExpand(.{ .query = "\\d+", .regex = true }, "n=42;", "($0)", "(42)");
}

test "an invalid pattern has no replacer" {
    try std.testing.expectError(error.InvalidPattern, Replacer.init(std.testing.allocator, .{ .query = "(", .regex = true }));
    var ok = try Replacer.init(std.testing.allocator, .{ .query = "(", .regex = false }); // a literal paren is fine
    ok.deinit(std.testing.allocator);
}
